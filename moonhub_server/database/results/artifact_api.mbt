///|
#derive(Debug, Eq)
pub struct ArtifactSummary {
  id : Int64
  name : String
  size : Int64
  digest : String
  created_at : String
  expires_at : String
  public_run_id : @ids.PublicRunId
  head_sha : String
}

///|
#derive(Debug, Eq)
pub struct ArtifactPage {
  total_count : Int64
  artifacts : Array[ArtifactSummary]
}

///|
pub async fn latest_run(
  c : @database.Database,
  repo : @domain.RepositoryId,
  public_run : @ids.PublicRunId,
) -> @ids.RunId? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_current_run
    #|WHERE repository_id = $1
    #|  AND COALESCE(public_run_id, id) = $2
    #|ORDER BY run_attempt DESC
    #|LIMIT 1
  let run = c.query_opt(sql, params=[repo.0, public_run.0])
  guard run is Some(run) else { return None }
  Some(@ids.Id::new(run.get_name("id")))
}

///|
pub async fn list_run_artifacts(
  c : @database.Database,
  run_id : @ids.RunId,
  now : Int64,
  name : String,
  page : Int64,
  per_page : Int64,
) -> ArtifactPage {
  let count_visible_artifacts_sql =
    // language = SQL
    $|\{visible_run_artifacts_sql}
    #|SELECT count(*) n
    #|FROM visible_artifacts
    #|WHERE ($3 = '' OR name = $3)
  let select_visible_artifacts_sql =
    // language = SQL
    $|\{visible_run_artifacts_sql}
    #|SELECT
    #|  a.*,
    #|  COALESCE(r.public_run_id, r.id) public_id,
    #|  r.commit_sha,
    #|  to_char(
    #|    to_timestamp(a.created_ms / 1000.0) AT TIME ZONE 'UTC',
    #|    'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'
    #|  ) created_iso,
    #|  to_char(
    #|    to_timestamp(a.expires_ms / 1000.0) AT TIME ZONE 'UTC',
    #|    'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'
    #|  ) expires_iso
    #|FROM visible_artifacts a
    #|JOIN pipeline_current_run r ON r.id = $1
    #|WHERE ($3 = '' OR a.name = $3)
    #|ORDER BY a.id DESC
    #|LIMIT $4
    #|OFFSET $5
  let count : Int64 = c
    .query_one(count_visible_artifacts_sql, params=[run_id.0, now, name])
    .get_name("n")
  let items = c.query_all(select_visible_artifacts_sql, params=[
    run_id.0,
    now,
    name,
    per_page,
    (page - 1L) * per_page,
  ])
  {
    total_count: count,
    artifacts: items.map(row => {
      id: row.get_name("id"),
      name: row.get_name("name"),
      size: row.get_name("size"),
      digest: row.get_name("digest"),
      created_at: row.get_name("created_iso"),
      expires_at: row.get_name("expires_iso"),
      public_run_id: @ids.Id::new(row.get_name("public_id")),
      head_sha: row.get_name("commit_sha"),
    }),
  }
}

///|
pub async fn api_artifact_exists(
  tx : @database.DbTransaction,
  id : Int64,
  repo : @domain.RepositoryId,
  now : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT a.id
    #|FROM pipeline_artifact a
    #|JOIN pipeline_current_run r ON r.id = a.run_id
    #|WHERE a.id = $1
    #|  AND a.repository_id = $2
    #|  AND kind = 'artifact'
    #|  AND state = 'ready'
    #|  AND expires_ms > $3
  tx.query_opt(sql, params=[id, repo.0, now]) is Some(_)
}

///|
pub async fn delete_expired_api_downloads(
  tx : @database.DbTransaction,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_artifact_api_capability
    #|WHERE expires_ms <= $1
  ignore(tx.execute(sql, params=[now]))
}

///|
pub async fn api_download_count(
  tx : @database.DbTransaction,
  attempt : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM pipeline_artifact_api_capability c
    #|JOIN pipeline_api_runtime g ON g.token_hash = c.api_hash
    #|WHERE g.attempt_id = $1
  tx.query_one(sql, params=[attempt.0]).get_name("n")
}

///|
pub async fn grant_api_download(
  tx : @database.DbTransaction,
  hash : String,
  digest : String,
  id : Int64,
  expires : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact_api_capability (token_hash, api_hash, artifact_id, expires_ms)
    #|VALUES ($1, $2, $3, $4)
  ignore(tx.execute(sql, params=[hash, digest, id, expires]))
}

///|
pub async fn api_download_grant(
  c : @database.Database,
  hash : String,
  id : Int64,
  now : Int64,
) -> (String, @ids.RunId)? {
  let sql =
    // language = SQL
    #|SELECT c.api_hash, a.run_id
    #|FROM pipeline_artifact_api_capability c
    #|JOIN pipeline_artifact a ON a.id = c.artifact_id
    #|JOIN pipeline_current_run r ON r.id = a.run_id
    #|WHERE c.token_hash = $1
    #|  AND c.artifact_id = $2
    #|  AND c.expires_ms > $3
  let row = c.query_opt(sql, params=[hash, id, now])
  guard row is Some(row) else { return None }
  Some(
    (
      (row.get_name("api_hash") : String),
      (@ids.Id::new(row.get_name("run_id")) : @ids.RunId),
    ),
  )
}
