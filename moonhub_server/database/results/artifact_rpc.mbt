///|
pub struct ArtifactRecord {
  run_id : @ids.RunId
  attempt_id : @ids.AttemptId
  id : Int64
  name : String
  size : Int64
  digest : String
  created_iso : String
}

///|
pub async fn parse_expiry(
  tx : @database.DbTransaction,
  text : String,
) -> Int64? {
  tx
  .query_one(
    (
      #|SELECT CASE WHEN value ~ '^[0-9]{4}-' AND pg_input_is_valid(value, 'timestamptz')
      #|  THEN floor(extract(epoch FROM value::timestamptz))::bigint*1000
      #|END AS expiry FROM (VALUES (?::text)) AS input(value)
    ),
    params=[text],
  )
  .get_name("expiry")
}

///|
pub async fn expire_run_artifacts(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  now : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE pipeline_artifact SET state='deleted' WHERE run_id=? AND expires_ms<=?",
      params=[run, now],
    ),
  )
}

///|
pub async fn artifact_exists(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  name : String,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM pipeline_artifact WHERE kind='artifact' AND run_id=? AND name=? AND state <> 'deleted'",
    params=[run, name],
  )
  is Some(_)
}

///|
pub async fn artifact_count(
  tx : @database.DbTransaction,
  run : @ids.RunId,
) -> Int64 {
  tx
  .query_one(
    "SELECT COUNT(*) AS count FROM pipeline_artifact WHERE kind='artifact' AND run_id=?",
    params=[run],
  )
  .get_name("count")
}

///|
pub async fn insert_artifact(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  run : @ids.RunId,
  attempt : @ids.AttemptId,
  name : String,
  key : String,
  now : Int64,
  expires : Int64,
) -> Int64 {
  tx
  .query_one(
    "INSERT INTO pipeline_artifact(repository_id,run_id,attempt_id,name,storage_key,state,created_ms,expires_ms) VALUES(?,?,?,?,?,'pending',?,?) RETURNING id",
    params=[repo, run, attempt, name, key, now, expires],
  )
  .get_name("id")
}

///|
pub async fn list_ready(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  now : Int64,
) -> Array[ArtifactRecord] {
  tx
  .query_all(
    "SELECT *,strftime('%Y-%m-%dT%H:%M:%fZ',created_ms/1000.0,'unixepoch') AS created_iso FROM pipeline_artifact WHERE kind='artifact' AND run_id=? AND state='ready' AND expires_ms>? ORDER BY id",
    params=[run, now],
  )
  .map(row => {
    run_id: row.get_name("run_id"),
    attempt_id: row.get_name("attempt_id"),
    id: row.get_name("id"),
    name: row.get_name("name"),
    size: row.get_name("size"),
    digest: row.get_name("digest"),
    created_iso: row.get_name("created_iso"),
  })
}

///|
pub struct Upload {
  size : Int64
  digest : String
  id : Int64
}

///|
pub async fn find_upload(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  attempt : @ids.AttemptId,
  name : String,
  now : Int64,
) -> Upload? {
  tx
  .query_opt(
    "SELECT * FROM pipeline_artifact WHERE kind='artifact' AND run_id=? AND attempt_id=? AND name=? AND state IN ('uploaded','ready') AND expires_ms>?",
    params=[run, attempt, name, now],
  )
  .map(row => {
    size: row.get_name("size"),
    digest: row.get_name("digest"),
    id: row.get_name("id"),
  })
}

///|
pub async fn finalize_upload(tx : @database.DbTransaction, id : Int64) -> Unit {
  ignore(
    tx.execute(
      "UPDATE pipeline_artifact SET state='ready' WHERE id=? AND state='uploaded'",
      params=[id],
    ),
  )
}

///|
pub struct Producer {
  attempt_id : @ids.AttemptId
  id : Int64
}

///|
pub async fn find_producer(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  name : String,
  now : Int64,
) -> Producer? {
  tx
  .query_opt(
    "SELECT * FROM pipeline_artifact WHERE kind='artifact' AND run_id=? AND name=? AND state='ready' AND expires_ms>?",
    params=[run, name, now],
  )
  .map(row => {
    attempt_id: row.get_name("attempt_id"),
    id: row.get_name("id"),
  })
}

///|
pub async fn delete_artifact(tx : @database.DbTransaction, id : Int64) -> Unit {
  ignore(
    tx.execute("UPDATE pipeline_artifact SET state='deleted' WHERE id=?", params=[
      id,
    ]),
  )
}
