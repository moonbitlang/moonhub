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
  c : @database.DbClient,
  repo : @domain.RepositoryId,
  public_run : @ids.PublicRunId,
) -> @ids.RunId {
  let run = c.query_opt(
    "SELECT id FROM pipeline_current_run WHERE repository_id=? AND COALESCE(public_run_id,id)=? ORDER BY run_attempt DESC LIMIT 1",
    params=[repo, public_run],
  )
  guard run is Some(run) else {
    raise @domain.NotFound(message="workflow run not found")
  }
  run.get_name("id")
}

///|
pub async fn list_run_artifacts(
  c : @database.DbClient,
  run_id : @ids.RunId,
  now : Int64,
  name : String,
  page : Int64,
  per_page : Int64,
) -> ArtifactPage {
  let count : Int64 = c
    .query_one(
      "SELECT count(*) n FROM pipeline_artifact WHERE run_id=? AND kind='artifact' AND state='ready' AND expires_ms>? AND (?='' OR name=?)",
      params=[run_id, now, name, name],
    )
    .get_name("n")
  let items = c.query_all(
    "SELECT a.*,COALESCE(r.public_run_id,r.id) public_id,r.commit_sha,strftime('%Y-%m-%dT%H:%M:%fZ',a.created_ms/1000.0,'unixepoch') created_iso,strftime('%Y-%m-%dT%H:%M:%fZ',a.expires_ms/1000.0,'unixepoch') expires_iso FROM pipeline_artifact a JOIN pipeline_current_run r ON r.id=a.run_id WHERE a.run_id=? AND a.kind='artifact' AND a.state='ready' AND a.expires_ms>? AND (?='' OR a.name=?) ORDER BY a.id DESC LIMIT ? OFFSET ?",
    params=[run_id, now, name, name, per_page, (page - 1L) * per_page],
  )
  {
    total_count: count,
    artifacts: items.map(row => {
      id: row.get_name("id"),
      name: row.get_name("name"),
      size: row.get_name("size"),
      digest: row.get_name("digest"),
      created_at: row.get_name("created_iso"),
      expires_at: row.get_name("expires_iso"),
      public_run_id: row.get_name("public_id"),
      head_sha: row.get_name("commit_sha"),
    }),
  }
}

///|
pub async fn prepare_api_download(
  tx : @database.DbTransaction,
  id : Int64,
  repo : @domain.RepositoryId,
  now : Int64,
) -> Unit {
  guard tx.query_opt(
      "SELECT a.id FROM pipeline_artifact a JOIN pipeline_current_run r ON r.id=a.run_id WHERE a.id=? AND a.repository_id=? AND kind='artifact' AND state='ready' AND expires_ms>?",
      params=[id, repo, now],
    )
    is Some(_) else {
    raise @domain.NotFound(message="artifact not found")
  }
  ignore(
    tx.execute(
      "DELETE FROM pipeline_artifact_api_capability WHERE expires_ms<=?",
      params=[now],
    ),
  )
}

///|
pub async fn api_download_count(
  tx : @database.DbTransaction,
  attempt : @ids.AttemptId,
) -> Int64 {
  tx
  .query_one(
    "SELECT count(*) n FROM pipeline_artifact_api_capability c JOIN pipeline_api_runtime g ON g.token_hash=c.api_hash WHERE g.attempt_id=?",
    params=[attempt],
  )
  .get_name("n")
}

///|
pub async fn grant_api_download(
  tx : @database.DbTransaction,
  hash : String,
  digest : String,
  id : Int64,
  expires : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO pipeline_artifact_api_capability(token_hash,api_hash,artifact_id,expires_ms) VALUES(?,?,?,?)",
      params=[hash, digest, id, expires],
    ),
  )
}

///|
pub async fn api_download_grant(
  c : @database.DbClient,
  hash : String,
  id : Int64,
  now : Int64,
) -> (String, @ids.RunId) {
  let row = c.query_opt(
    "SELECT c.api_hash,a.run_id FROM pipeline_artifact_api_capability c JOIN pipeline_artifact a ON a.id=c.artifact_id JOIN pipeline_current_run r ON r.id=a.run_id WHERE c.token_hash=? AND c.artifact_id=? AND c.expires_ms>?",
    params=[hash, id, now],
  )
  guard row is Some(row) else {
    raise @domain.Unauthorized(message="expired artifact download grant")
  }
  ((row.get_name("api_hash") : String), (row.get_name("run_id") : @ids.RunId))
}
