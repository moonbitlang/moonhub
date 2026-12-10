///|
async fn report_text(
  tx : @database.DbTransaction,
  attempt : Int64,
  text : String,
  extra~ : Array[String] = [],
) -> String {
  let masks : Array[String] = extra.copy()
  for
    row in tx.query_all(
      "SELECT value FROM pipeline_secret_delivery WHERE attempt_id=?",
      params=[attempt],
    ) {
    masks.push_iter(secret_masks(row.get_name("value")).iter())
  }
  mask_log(text, masks, complete=true).0
}

///|
#derive(Debug, Eq)
pub(all) struct CheckOutput {
  title : String
  summary : String
  text : String?
}

///|
#derive(Debug, Eq)
pub(all) struct CheckRunWrite {
  name : String?
  head_sha : String?
  status : String?
  conclusion : String?
  output : CheckOutput?
}

///|
pub fn CheckRunWrite::new(
  name? : String,
  head_sha? : String,
  status? : String,
  conclusion? : String,
  output? : CheckOutput,
) -> CheckRunWrite {
  { name, head_sha, status, conclusion, output, }
}

///|
#derive(Debug, Eq)
pub struct CheckRun {
  id : Int64
  name : String
  head_sha : String
  status : String
  conclusion : String?
  output : CheckOutput?
  writer_id : Int64
  attempt_id : Int64
  run_id : Int64
  created_at : String
  updated_at : String
}

///|
#derive(Debug, Eq)
pub struct CheckRunPage {
  total_count : Int64
  check_runs : Array[CheckRun]
}

///|
fn check_run(row : @database.DbRow) -> CheckRun raise {
  let output = @json.parse((row.get_name("output_json") : String))
  let conclusion : String = row.get_name("conclusion")
  {
    id: row.get_name("id"),
    name: row.get_name("name"),
    head_sha: row.get_name("head_sha"),
    status: row.get_name("status"),
    conclusion: if conclusion.is_empty() {
      None
    } else {
      Some(conclusion)
    },
    output: if output
      is { "title": String(title), "summary": String(summary), .. } {
      Some({
        title,
        summary,
        text: if output is { "text": String(text), .. } {
          Some(text)
        } else {
          None
        },
      })
    } else {
      None
    },
    writer_id: row.get_name("writer_id"),
    attempt_id: row.get_name("attempt_id"),
    run_id: row.get_name("run_id"),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}

///|
pub async fn Coordinator::write_check_run(
  self : Coordinator,
  token : String,
  repo : @domain.RepoId,
  fields : CheckRunWrite,
  id? : Int64,
) -> CheckRun {
  let (actor, attempt) = self.job_api_access(token, repo, "checks:write")
  self.pool.with_client(c => {
    c.with_transaction(
      tx => {
        let existing = match id {
          Some(id) =>
            tx.query_opt(
              "SELECT * FROM pipeline_check_run WHERE id=? AND repository_id=? AND attempt_id=?",
              params=[id, attempt.repository_id, attempt.id],
            )
          None => None
        }
        if id is Some(_) && existing is None {
          raise @domain.Forbidden(
            message="check belongs to another job attempt",
          )
        }
        let name = fields.name.unwrap_or_else(() => {
          existing.map(r => r.get_name("name")).unwrap_or("")
        })
        guard report_text(tx, attempt.id, name) == name else {
          raise @domain.BadRequest(message="check name cannot contain a secret")
        }
        let sha = fields.head_sha.unwrap_or_else(() => {
          existing.map(r => r.get_name("head_sha")).unwrap_or("")
        })
        guard !name.trim().is_empty() &&
          name.length() <= 200 &&
          !name.iter().any(c => c.to_int() < 32) &&
          sha == attempt.commit_sha else {
          raise @domain.BadRequest(
            message="check requires a name and the current job commit",
          )
        }
        if existing is Some(row) && name != (row.get_name("name") : String) {
          raise @domain.BadRequest(message="check name is immutable")
        }
        let conclusion = fields.conclusion.unwrap_or_else(() => {
          existing.map(r => r.get_name("conclusion")).unwrap_or("")
        })
        let status = if fields.conclusion is Some(_) && !conclusion.is_empty() {
          "completed"
        } else {
          fields.status.unwrap_or_else(() => {
            existing.map(r => r.get_name("status")).unwrap_or("queued")
          })
        }
        guard ["queued", "in_progress", "completed"].contains(status) &&
          (
            (
              status == "completed" &&
              [
                "success", "failure", "neutral", "cancelled", "skipped", "timed_out",
                "action_required",
              ].contains(conclusion)
            ) ||
            (status != "completed" && conclusion.is_empty())
          ) else {
          raise @domain.BadRequest(message="invalid check status or conclusion")
        }
        let output = match fields.output {
          None => existing.map(r => r.get_name("output_json")).unwrap_or("{}")
          Some(output) => {
            guard output.title.length() <= 200 &&
              output.summary.length() <= 65535 &&
              output.text.map(t => t.length() <= 65535).unwrap_or(true) else {
              raise @domain.BadRequest(
                message="check output requires bounded title and summary",
              )
            }
            let safe : Map[String, Json] = {
              "title": Json::string(report_text(tx, attempt.id, output.title)),
              "summary": Json::string(
                report_text(tx, attempt.id, output.summary),
              ),
            }
            if output.text is Some(text) {
              safe["text"] = Json::string(report_text(tx, attempt.id, text))
            }
            Json::object(safe).stringify()
          }
        }
        let check_id = match id {
          Some(id) => {
            ignore(
              tx.execute(
                "UPDATE pipeline_check_run SET status=?,conclusion=?,output_json=?,updated_at=datetime('now') WHERE id=?",
                params=[status, conclusion, output, id],
              ),
            )
            id
          }
          None => {
            let count : Int64 = tx
              .query_one(
                "SELECT count(*) n FROM pipeline_check_run WHERE attempt_id=?",
                params=[attempt.id],
              )
              .get_name("n")
            guard count < 100L else {
              raise @domain.BadRequest(message="job check limit exceeded")
            }
            tx
            .query_one(
              "INSERT INTO pipeline_check_run(repository_id,run_id,attempt_id,writer_id,head_sha,name,status,conclusion,output_json) VALUES(?,?,?,?,?,?,?,?,?) RETURNING id",
              params=[
                attempt.repository_id,
                attempt.run_id,
                attempt.id,
                actor.id,
                sha,
                name,
                status,
                conclusion,
                output,
              ],
            )
            .get_name("id")
          }
        }
        check_run(
          tx.query_one("SELECT * FROM pipeline_check_run WHERE id=?", params=[
            check_id,
          ]),
        )
      },
      immediate=true,
    )
  })
}

///|
pub async fn check_runs(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  sha : String,
  page~ : Int64 = 1L,
  per_page~ : Int64 = 30L,
) -> CheckRunPage {
  let scope = @repository.repository_scope(pool, actor, repo)
  @repository.authorize_repository(pool, actor, repo, Read)
  guard sha.length() == 40 &&
    sha.iter().all(c => c.is_ascii_hexdigit()) &&
    page >= 1L &&
    page <= 10000L &&
    per_page >= 1L &&
    per_page <= 100L else {
    raise @domain.BadRequest(message="invalid check query")
  }
  pool.with_client(c => {
    let count : Int64 = c
      .query_one(
        "SELECT count(*) n FROM pipeline_check_run WHERE repository_id=? AND head_sha=?",
        params=[scope.id, sha],
      )
      .get_name("n")
    {
      total_count: count,
      check_runs: c
      .query_all(
        "SELECT * FROM pipeline_check_run WHERE repository_id=? AND head_sha=? ORDER BY id DESC LIMIT ? OFFSET ?",
        params=[scope.id, sha, per_page, (page - 1L) * per_page],
      )
      .map(check_run),
    }
  })
}
