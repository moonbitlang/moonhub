///|
pub async fn check_masks(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
) -> Array[String] {
  tx
  .query_all(select_pipeline_secret_delivery_sql, params=[attempt_id.0])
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
fn check_run(row : @pgclient.Row) -> CheckRun raise {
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
    attempt_id: @ids.Id::new(row.get_name("attempt_id")),
    run_id: @ids.Id::new(row.get_name("run_id")),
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
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_check_run
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND attempt_id = $3
  tx
  .query_opt(sql, params=[id, repository_id.0, attempt_id.0])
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
  let sql =
    // language = SQL
    #|UPDATE pipeline_check_run
    #|SET
    #|  status = $1,
    #|  conclusion = $2,
    #|  output_json = $3,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $4
  tx.execute(sql, params=[status, conclusion, encode_output(output), id])
}

///|
pub async fn check_count(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM pipeline_check_run
    #|WHERE attempt_id = $1
  let row = tx.query_one(sql, params=[attempt_id.0])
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
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_check_run (
    #|  repository_id,
    #|  run_id,
    #|  attempt_id,
    #|  writer_id,
    #|  head_sha,
    #|  name,
    #|  status,
    #|  conclusion,
    #|  output_json
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
    #|RETURNING id
  let row = tx.query_one(sql, params=[
    repository_id.0,
    run_id.0,
    attempt_id.0,
    actor_id.0,
    sha,
    name,
    status,
    conclusion,
    encode_output(output),
  ])
  row.get_name("id")
}

///|
pub async fn find_check(tx : @database.DbTransaction, id : Int64) -> CheckRun {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_check_run
    #|WHERE id = $1
  let row = tx.query_one(sql, params=[id])
  check_run(row)
}

///|
pub async fn check_runs(
  c : @database.Database,
  repository_id : @domain.RepositoryId,
  sha : String,
  page : Int64,
  per_page : Int64,
) -> CheckRunPage {
  let count_check_runs_sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM pipeline_check_run
    #|WHERE repository_id = $1
    #|  AND head_sha = $2
  let select_pipeline_check_run_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_check_run
    #|WHERE repository_id = $1
    #|  AND head_sha = $2
    #|ORDER BY id DESC
    #|LIMIT $3
    #|OFFSET $4
  let count : Int64 = c
    .query_one(count_check_runs_sql, params=[repository_id.0, sha])
    .get_name("n")
  {
    total_count: count,
    check_runs: c
    .query_all(select_pipeline_check_run_sql, params=[
      repository_id.0,
      sha,
      per_page,
      (page - 1L) * per_page,
    ])
    .map(check_run),
  }
}
