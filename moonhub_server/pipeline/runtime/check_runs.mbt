///|
async fn report_text(
  tx : @database.DbTransaction,
  attempt : AttemptId,
  text : String,
  extra~ : Array[String] = [],
) -> String {
  let masks : Array[String] = extra.copy()
  for row in @queries.check_masks(tx, attempt) {
    masks.push_iter(secret_masks(row).iter())
  }
  mask_log(text, masks, complete=true).0
}

///|
pub using @queries {type CheckOutput}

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
pub using @queries {type CheckRun}

///|
pub using @queries {type CheckRunPage}

///|
pub async fn Coordinator::write_check_run(
  self : Coordinator,
  token : String,
  repo : @domain.RepoId,
  fields : CheckRunWrite,
  id? : Int64,
) -> CheckRun {
  check_token(token)
  let digest = @identity.hash_token(token)
  let (_, initial) = self.job_api_access_hash(digest, repo, ChecksWrite)
  self.pool.with_transaction(tx => {
    @queries.lock_attempt(tx, initial.id)
    let attempt = self.authorize_job_api(tx.reader(), digest, repo, ChecksWrite)
    guard attempt.id == initial.id &&
      attempt.repository_id == initial.repository_id else {
      raise @domain.Unauthorized(message="job API credential changed")
    }
    let existing = match id {
      Some(id) =>
        @queries.owned_check(tx, id, attempt.repository_id, attempt.id)
      None => None
    }
    if id is Some(_) && existing is None {
      raise @domain.Forbidden(message="check belongs to another job attempt")
    }
    let name = fields.name.unwrap_or_else(() => {
      existing.map(r => r.name).unwrap_or("")
    })
    guard report_text(tx, attempt.id, name) == name else {
      raise @domain.BadRequest(message="check name cannot contain a secret")
    }
    let sha = fields.head_sha.unwrap_or_else(() => {
      existing.map(r => r.head_sha).unwrap_or("")
    })
    guard !name.trim().is_empty() &&
      name.length() <= 200 &&
      !name.iter().any(c => c.to_int() < 32) &&
      sha == attempt.commit_sha else {
      raise @domain.BadRequest(
        message="check requires a name and the current job commit",
      )
    }
    if existing is Some(row) && name != (row.name : String) {
      raise @domain.BadRequest(message="check name is immutable")
    }
    let conclusion = fields.conclusion.unwrap_or_else(() => {
      existing.bind(r => r.conclusion).unwrap_or("")
    })
    let status = if fields.conclusion is Some(_) && !conclusion.is_empty() {
      "completed"
    } else {
      fields.status.unwrap_or_else(() => {
        existing.map(r => r.status).unwrap_or("queued")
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
      None => existing.bind(r => r.output)
      Some(output) => {
        guard output.title.length() <= 200 &&
          output.summary.length() <= 65535 &&
          output.text.map(t => t.length() <= 65535).unwrap_or(true) else {
          raise @domain.BadRequest(
            message="check output requires bounded title and summary",
          )
        }
        Some(CheckOutput::{
          title: report_text(tx, attempt.id, output.title),
          summary: report_text(tx, attempt.id, output.summary),
          text: match output.text {
            Some(t) => Some(report_text(tx, attempt.id, t))
            None => None
          },
        })
      }
    }
    let check_id = match id {
      Some(id) => {
        ignore(@queries.update_check(tx, status, conclusion, output, id))
        id
      }
      None => {
        let count : Int64 = @queries.check_count(tx, attempt.id)

        guard count < 100L else {
          raise @domain.BadRequest(message="job check limit exceeded")
        }
        @queries.insert_check(
          tx,
          attempt.repository_id,
          attempt.run_id,
          attempt.id,
          attempt.requested_by_user_id,
          sha,
          name,
          status,
          conclusion,
          output,
        )
      }
    }

    @queries.find_check(tx, check_id)
  })
}

///|
pub async fn check_runs(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  sha : String,
  page~ : Int64 = 1L,
  per_page~ : Int64 = @domain.default_per_page,
) -> CheckRunPage {
  let scope = @repository.repository_scope(pool, actor, repo)
  @repository.authorize_repository(pool, actor, repo, Read)
  let valid_sha = (Some(@moonhub_shared_types.GitObjectId::parse(sha)) catch {
      _ => None
    })
    is Some(_)
  guard valid_sha &&
    page >= 1L &&
    page <= @domain.max_page &&
    per_page >= 1L &&
    per_page <= @domain.max_per_page else {
    raise @domain.BadRequest(message="invalid check query")
  }
  @queries.check_runs(pool, scope.id, sha, page, per_page)
}
