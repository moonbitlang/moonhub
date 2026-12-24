///|
pub async fn copy_cache_scope(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
  source : @ids.RunId,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_cache_scope (run_id, scope, base_scope, default_scope)
    #|SELECT $1, scope, base_scope, default_scope
    #|FROM pipeline_cache_scope
    #|WHERE run_id = $2
  ignore(tx.execute(sql, params=[run_id.0, source.0]))
}

///|
pub async fn default_branch(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT default_branch
    #|FROM repository
    #|WHERE id = $1
  tx.query_one(sql, params=[repo.0]).get_name("default_branch")
}

///|
pub async fn merge_request(
  tx : @database.DbTransaction,
  check : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT merge_request_id
    #|FROM merge_check
    #|WHERE id = $1
  let mr = tx.query_one(sql, params=[check])
  mr.get_name("merge_request_id")
}

///|
pub async fn insert_cache_scope(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
  scope : String,
  base : String,
  default_scope : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_cache_scope (run_id, scope, base_scope, default_scope)
    #|VALUES ($1, $2, $3, $4)
  ignore(
    tx.execute(sql, params=[
      run_id.0,
      "v10:" + scope,
      if base.is_empty() {
        ""
      } else {
        "v10:" + base
      },
      if default_scope.is_empty() {
        ""
      } else {
        "v10:" + default_scope
      },
    ]),
  )
}

///|
pub async fn cache_scopes(
  tx : @database.DbReadSnapshot,
  run_id : @ids.RunId,
) -> Array[String]? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_cache_scope
    #|WHERE run_id = $1
  let row = tx.query_opt(sql, params=[run_id.0])
  guard row is Some(row) else { return None }
  Some([
    row.get_name("scope"),
    row.get_name("base_scope"),
    row.get_name("default_scope"),
  ])
}

///|
pub async fn cache_victims(
  tx : @database.DbTransaction,
  repository : @domain.RepositoryId,
  id : Int64,
) -> Array[(Int64, Int64)] {
  let sql =
    // language = SQL
    #|SELECT c.artifact_id, COALESCE(SUM(b.size)::bigint, 0) AS size
    #|FROM pipeline_cache c
    #|JOIN pipeline_artifact a ON a.id = c.artifact_id
    #|LEFT JOIN pipeline_artifact_block b ON b.artifact_id = a.id
    #|WHERE c.repository_id = $1
    #|  AND c.state = 'ready'
    #|  AND c.artifact_id <> $2
    #|GROUP BY c.artifact_id
    #|ORDER BY c.last_access_ms, c.artifact_id
    #|LIMIT 100
  tx
  .query_all(sql, params=[repository.0, id])
  .map(row => (row.get_name("artifact_id"), row.get_name("size")))
}
