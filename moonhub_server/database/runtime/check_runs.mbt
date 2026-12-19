///|
pub async fn check_masks(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
) -> Array[String] {
  tx
  .query_all("SELECT value FROM pipeline_secret_delivery WHERE attempt_id=?", params=[
    attempt_id,
  ])
  .map(row => row.get_name("value"))
}

///|
#derive(Debug, Eq, ToJson, FromJson)
pub(all) struct CheckOutput {
  title : String
  summary : String
  text : String?
}

///|
#derive(Debug, Eq)
pub(all) struct CheckRun {
  id : Int64
  name : String
  head_sha : String
  status : String
  conclusion : String?
  output : CheckOutput?
  writer_id : Int64
  attempt_id : AttemptId
  run_id : RunId
  created_at : String
  updated_at : String
}

///|
#derive(Debug, Eq)
pub(all) struct CheckRunPage {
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
    output: Some(@json.from_json(output)) catch {
      _ => None
    },
    writer_id: row.get_name("writer_id"),
    attempt_id: row.get_name("attempt_id"),
    run_id: row.get_name("run_id"),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}

///|
pub async fn owned_check(
  tx : @database.DbTransaction,
  id : Int64,
  repository_id : @domain.RepositoryId,
  attempt_id : AttemptId,
) -> CheckRun? {
  tx
  .query_opt(
    "SELECT * FROM pipeline_check_run WHERE id=? AND repository_id=? AND attempt_id=?",
    params=[id, repository_id, attempt_id],
  )
  .map(row => check_run(row))
}

///|
fn encode_output(output : CheckOutput?) -> String {
  output.map(o => ToJson::to_json(o).stringify()).unwrap_or("{}")
}

///|
pub async fn update_check(
  tx : @database.DbTransaction,
  status : String,
  conclusion : String,
  output : CheckOutput?,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_check_run SET status=?,conclusion=?,output_json=?,updated_at=datetime('now') WHERE id=?",
    params=[status, conclusion, encode_output(output), id],
  )
}

///|
pub async fn check_count(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
) -> Int64 {
  let row = tx.query_one(
    "SELECT count(*) n FROM pipeline_check_run WHERE attempt_id=?",
    params=[attempt_id],
  )
  row.get_name("n")
}

///|
pub async fn insert_check(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  run_id : RunId,
  attempt_id : AttemptId,
  actor_id : @domain.UserId,
  sha : String,
  name : String,
  status : String,
  conclusion : String,
  output : CheckOutput?,
) -> Int64 {
  let row = tx.query_one(
    "INSERT INTO pipeline_check_run(repository_id,run_id,attempt_id,writer_id,head_sha,name,status,conclusion,output_json) VALUES(?,?,?,?,?,?,?,?,?) RETURNING id",
    params=[
      repository_id,
      run_id,
      attempt_id,
      actor_id,
      sha,
      name,
      status,
      conclusion,
      encode_output(output),
    ],
  )
  row.get_name("id")
}

///|
pub async fn find_check(tx : @database.DbTransaction, id : Int64) -> CheckRun {
  let row = tx.query_one("SELECT * FROM pipeline_check_run WHERE id=?", params=[
    id,
  ])
  check_run(row)
}

///|
pub async fn check_runs(
  c : @database.DbClient,
  repository_id : @domain.RepositoryId,
  sha : String,
  page : Int64,
  per_page : Int64,
) -> CheckRunPage {
  let count : Int64 = c
    .query_one(
      "SELECT count(*) n FROM pipeline_check_run WHERE repository_id=? AND head_sha=?",
      params=[repository_id, sha],
    )
    .get_name("n")
  {
    total_count: count,
    check_runs: c
    .query_all(
      "SELECT * FROM pipeline_check_run WHERE repository_id=? AND head_sha=? ORDER BY id DESC LIMIT ? OFFSET ?",
      params=[repository_id, sha, per_page, (page - 1L) * per_page],
    )
    .map(check_run),
  }
}
