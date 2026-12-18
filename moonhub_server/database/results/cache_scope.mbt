///|
pub async fn copy_cache_scope(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
  source : @ids.RunId,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO pipeline_cache_scope(run_id,scope,base_scope,default_scope) SELECT ?,scope,base_scope,default_scope FROM pipeline_cache_scope WHERE run_id=?",
      params=[run_id, source],
    ),
  )
}

///|
pub async fn default_branch(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> String {
  tx
  .query_one("SELECT default_branch FROM repository WHERE id=?", params=[repo])
  .get_name("default_branch")
}

///|
pub async fn merge_request(
  tx : @database.DbTransaction,
  check : Int64,
) -> Int64 {
  let mr = tx.query_one("SELECT merge_request_id FROM merge_check WHERE id=?", params=[
    check,
  ])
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
  ignore(
    tx.execute(
      "INSERT INTO pipeline_cache_scope(run_id,scope,base_scope,default_scope) VALUES(?,?,?,?)",
      params=[
        run_id,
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
      ],
    ),
  )
}

///|
pub async fn cache_scopes(
  tx : @database.DbReadSnapshot,
  run_id : @ids.RunId,
) -> Array[String] {
  let row = tx.query_opt("SELECT * FROM pipeline_cache_scope WHERE run_id=?", params=[
    run_id,
  ])
  guard row is Some(row) else {
    raise @domain.Forbidden(message="cache requires a captured run scope")
  }
  [
    row.get_name("scope"),
    row.get_name("base_scope"),
    row.get_name("default_scope"),
  ]
}

///|
pub async fn cache_victims(
  tx : @database.DbTransaction,
  repository : @domain.RepositoryId,
  id : Int64,
) -> Array[(Int64, Int64)] {
  tx
  .query_all(
    "SELECT c.artifact_id,COALESCE(SUM(b.size),0) AS size FROM pipeline_cache c JOIN pipeline_artifact a ON a.id=c.artifact_id LEFT JOIN pipeline_artifact_block b ON b.artifact_id=a.id WHERE c.repository_id=? AND c.state='ready' AND c.artifact_id <> ? GROUP BY c.artifact_id ORDER BY c.last_access_ms,c.artifact_id LIMIT 100",
    params=[repository, id],
  )
  .map(row => (row.get_name("artifact_id"), row.get_name("size")))
}
