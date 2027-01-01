///|
pub async fn grant_version(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  kind : String,
  target : String,
  reference : String,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT version
    #|FROM pipeline_dependency_grant
    #|WHERE repository_id = $1
    #|  AND kind = $2
    #|  AND target = $3
    #|  AND reference = $4
  tx
  .query_opt(sql, params=[repository_id.0, kind, target, reference])
  .map(row => row.get_name("version"))
}

///|
pub async fn grant_count(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM pipeline_dependency_grant
    #|WHERE repository_id = $1
  let row = tx.query_one(sql, params=[repository_id.0])
  row.get_name("n")
}

///|
pub async fn delete_grant(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  kind : String,
  target : String,
  reference : String,
  version : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_dependency_grant
    #|WHERE repository_id = $1
    #|  AND kind = $2
    #|  AND target = $3
    #|  AND reference = $4 AND version = $5
  tx.execute(sql, params=[repository_id.0, kind, target, reference, version])
}

///|
pub async fn insert_grant(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  kind : String,
  target : String,
  reference : String,
  source : @domain.RepositoryId?,
  credential : String?,
) -> Int64? {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_dependency_grant (
    #|  repository_id,
    #|  kind,
    #|  target,
    #|  reference,
    #|  source_repository_id,
    #|  credential,
    #|  version
    #|)
    #|VALUES ($1, $2, $3, $4, NULLIF(CAST($5 AS BIGINT), 0), NULLIF($6, ''), 1)
    #|ON CONFLICT DO NOTHING
    #|RETURNING id
  let row = tx.query_opt(sql, params=[
    repository_id.0,
    kind,
    target,
    reference,
    source.map(id => id.0).unwrap_or(0L),
    credential.unwrap_or(""),
  ])
  row.map(row => row.get_name("id"))
}

///|
pub async fn set_grant_revision(
  tx : @database.DbTransaction,
  revision : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_dependency_grant
    #|SET version = id
    #|WHERE id = $1
  tx.execute(sql, params=[revision])
}

///|
pub async fn grants(
  c : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[@v1.DependencyGrant] {
  let sql =
    // language = SQL
    #|SELECT kind, target, reference,
    #|  version
    #|FROM pipeline_dependency_grant
    #|WHERE repository_id = $1
    #|ORDER BY kind, target, reference
  c
  .query_all(sql, params=[repository_id.0])
  .map(row => {
    kind: row.get_name("kind"),
    target: row.get_name("target"),
    reference: row.get_name("reference"),
    version: @v1.Version::new(row.get_name("version")),
  })
}

///|
pub async fn dependency_runtime_count(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM pipeline_dependency_runtime
    #|WHERE attempt_id = $1
  let row = tx.query_one(sql, params=[attempt_id.0])
  row.get_name("n")
}

///|
pub async fn insert_dependency_runtime(
  tx : @database.DbTransaction,
  token_hash : String,
  attempt_id : AttemptId,
  execution_id : String,
  deadline : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_dependency_runtime (token_hash, attempt_id, execution_id, expires_ms)
    #|VALUES ($1, $2, $3, $4)
  tx.execute(sql, params=[token_hash, attempt_id.0, execution_id, deadline])
}

///|
pub async fn mask_dependency(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
  step_id : String,
  key : String,
  value : String,
) -> Int32 {
  tx.execute(insert_pipeline_secret_delivery_sql, params=[
    attempt_id.0,
    step_id,
    key,
    value,
  ])
}

///|
pub struct DependencyCredential {
  attempt_id : AttemptId
  execution_id : String
}

///|
pub async fn active_dependency(
  tx : @database.DbTransaction,
  token_hash : String,
  now : Int64,
) -> DependencyCredential? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_dependency_runtime
    #|WHERE token_hash = $1
    #|  AND expires_ms > $2
  tx
  .query_opt(sql, params=[token_hash, now])
  .map(row => {
    attempt_id: @ids.Id::new(row.get_name("attempt_id")),
    execution_id: row.get_name("execution_id"),
  })
}

///|
pub async fn dependency_requests(
  tx : @database.DbTransaction,
  attempt_id : AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(SUM(requests)::bigint, 0) n
    #|FROM pipeline_dependency_runtime
    #|WHERE attempt_id = $1
  let row = tx.query_one(sql, params=[attempt_id.0])
  row.get_name("n")
}

///|
pub async fn count_dependency_request(
  tx : @database.DbTransaction,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_dependency_runtime
    #|SET requests = requests + 1
    #|WHERE token_hash = $1
  tx.execute(sql, params=[token_hash])
}

///|
pub async fn dependency_run(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> @ids.PublicRunId {
  let sql =
    // language = SQL
    #|SELECT COALESCE(public_run_id, id) id
    #|FROM pipeline_current_run
    #|WHERE id = $1
  let row = tx.query_one(sql, params=[run_id.0])
  @ids.Id::new(row.get_name("id"))
}

///|
pub async fn dependency_context(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> DependencyContext {
  let row = tx.query_one(select_run_context_sql, params=[run_id.0])
  {
    context: @workflow.parse_run_context(
      (row.get_name("context_json") : String?).unwrap_or("{}"),
    ),
    merge_check_id: row.get_name("merge_check_id"),
  }
}

///|
pub struct DependencyContext {
  context : @workflow.RunContext
  merge_check_id : Int64?
}

///|
pub struct DependencyGrant {
  id : Int64
  source_repository_id : @domain.RepositoryId?
  credential : String?
}

///|
pub async fn find_dependency_grant(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  kind : String,
  target : String,
  reference : String,
) -> DependencyGrant? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_dependency_grant
    #|WHERE repository_id = $1
    #|  AND kind = $2
    #|  AND target = $3
    #|  AND reference = $4
  tx
  .query_opt(sql, params=[repository_id.0, kind, target, reference])
  .map(row => {
    id: row.get_name("id"),
    source_repository_id: match
      (row.get_name("source_repository_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    credential: row.get_name("credential"),
  })
}

///|
pub async fn source_repo_matches(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  owner : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT r.id
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.id = $1
    #|  AND r.ready = TRUE
    #|  AND r.name = $2
    #|  AND n.name_key = $3
  tx.query_opt(sql, params=[repository_id.0, name, owner]) is Some(_)
}

///|
let select_pipeline_dependency_snapshot_sql : String =
  // language = SQL
  #|SELECT sha
  #|FROM pipeline_dependency_snapshot
  #|WHERE public_run_id = $1
  #|  AND kind = $2
  #|  AND target = $3
  #|  AND reference = $4

///|
pub async fn pinned_dependency(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
  kind : String,
  target : String,
  reference : String,
) -> String? {
  tx
  .query_opt(select_pipeline_dependency_snapshot_sql, params=[
    public_id.0,
    kind,
    target,
    reference,
  ])
  .map(row => row.get_name("sha"))
}

///|
pub async fn dependency_snapshot_count(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM pipeline_dependency_snapshot
    #|WHERE public_run_id = $1
  let row = tx.query_one(sql, params=[public_id.0])
  row.get_name("n")
}

///|
pub async fn pin_dependency(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
  kind : String,
  target : String,
  reference : String,
  sha : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_dependency_snapshot
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[public_id.0, kind, target, reference, sha])
}

///|
pub async fn dependency_sha(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
  kind : String,
  target : String,
  reference : String,
) -> String {
  let row = tx.query_one(select_pipeline_dependency_snapshot_sql, params=[
    public_id.0,
    kind,
    target,
    reference,
  ])
  row.get_name("sha")
}
