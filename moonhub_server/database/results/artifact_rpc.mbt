///|
pub struct ArtifactRecord {
  attempt_id : @ids.AttemptId
  id : Int64
  name : String
  size : Int64
  digest : String
  created_iso : String
}

///|
// Bind the consuming run and timestamp first in both Results and REST queries.
let visible_run_artifacts_sql : String =
  // language = SQL
  #|WITH visible_artifacts AS (
  #|  SELECT a.*
  #|  FROM pipeline_artifact a
  #|  WHERE a.run_id = $1
  #|    AND a.kind = 'artifact'
  #|    AND a.state = 'ready'
  #|    AND a.expires_ms > $2
  #|  UNION ALL
  #|  SELECT a.*
  #|  FROM pipeline_job consumer
  #|  JOIN pipeline_current_run r ON r.id = consumer.run_id
  #|  JOIN pipeline_job_reuse reuse ON reuse.job_id = consumer.id
  #|  JOIN pipeline_job source ON source.id = reuse.source_job_id
  #|  JOIN pipeline_job_attempt producer ON producer.job_id = source.id
  #|  JOIN pipeline_artifact a ON a.run_id = source.run_id
  #|    AND a.attempt_id = producer.id
  #|  WHERE consumer.run_id = $1
  #|    AND a.run_id <> $1
  #|    AND a.repository_id = r.repository_id
  #|    AND a.kind = 'artifact'
  #|    AND a.state = 'ready'
  #|    AND a.expires_ms > $2
  #|)

///|
pub async fn parse_expiry(
  tx : @database.DbTransaction,
  text : String,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT
    #|  CASE
    #|    WHEN value ~ '^[0-9]{4}-' AND pg_input_is_valid(value, 'timestamptz') THEN floor(extract(epoch FROM value::timestamptz))::bigint * 1000
    #|  END AS expiry
    #|FROM (VALUES ($1::text)) AS input(value)
  tx.query_one(sql, params=[text]).get_name("expiry")
}

///|
pub async fn expire_run_artifacts(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'deleted'
    #|WHERE run_id = $1
    #|  AND expires_ms <= $2
  ignore(tx.execute(sql, params=[run.0, now]))
}

///|
pub async fn artifact_exists(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  name : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_artifact
    #|WHERE kind = 'artifact'
    #|  AND run_id = $1
    #|  AND name = $2
    #|  AND state <> 'deleted'
  tx.query_opt(sql, params=[run.0, name]) is Some(_)
}

///|
pub async fn artifact_count(
  tx : @database.DbTransaction,
  run : @ids.RunId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_artifact
    #|WHERE kind = 'artifact'
    #|  AND run_id = $1
  tx.query_one(sql, params=[run.0]).get_name("count")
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
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact (
    #|  repository_id,
    #|  run_id,
    #|  attempt_id,
    #|  name,
    #|  storage_key,
    #|  state,
    #|  created_ms,
    #|  expires_ms
    #|)
    #|VALUES ($1, $2, $3, $4, $5, 'pending', $6, $7)
    #|RETURNING id
  tx
  .query_one(sql, params=[repo.0, run.0, attempt.0, name, key, now, expires])
  .get_name("id")
}

///|
pub async fn list_ready(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  now : Int64,
) -> Array[ArtifactRecord] {
  let sql =
    // language = SQL
    $|\{visible_run_artifacts_sql}
    #|SELECT
    #|  a.*,
    #|  to_char(
    #|    to_timestamp(a.created_ms / 1000.0) AT TIME ZONE 'UTC',
    #|    'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'
    #|  ) AS created_iso
    #|FROM visible_artifacts a
    #|ORDER BY a.id
  tx
  .query_all(sql, params=[run.0, now])
  .map(row => {
    attempt_id: @ids.Id::new(row.get_name("attempt_id")),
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
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_artifact
    #|WHERE kind = 'artifact'
    #|  AND run_id = $1
    #|  AND attempt_id = $2
    #|  AND name = $3
    #|  AND state IN ('uploaded', 'ready')
    #|  AND expires_ms > $4
    #|FOR UPDATE
  tx
  .query_opt(sql, params=[run.0, attempt.0, name, now])
  .map(row => {
    size: row.get_name("size"),
    digest: row.get_name("digest"),
    id: row.get_name("id"),
  })
}

///|
pub async fn finalize_upload(tx : @database.DbTransaction, id : Int64) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'ready'
    #|WHERE id = $1
    #|  AND state = 'uploaded'
  ignore(tx.execute(sql, params=[id]))
}

///|
pub struct Producer {
  run_id : @ids.RunId
  id : Int64
}

///|
pub async fn find_producer(
  tx : @database.DbTransaction,
  run : @ids.RunId,
  attempt : @ids.AttemptId,
  name : String,
  now : Int64,
) -> Producer? {
  let sql =
    // language = SQL
    $|\{visible_run_artifacts_sql}
    #|SELECT id, run_id
    #|FROM visible_artifacts
    #|WHERE attempt_id = $3
    #|  AND name = $4
  tx
  .query_opt(sql, params=[run.0, now, attempt.0, name])
  .map(row => {
    run_id: @ids.Id::new(row.get_name("run_id")),
    id: row.get_name("id"),
  })
}

///|
pub async fn delete_artifact(tx : @database.DbTransaction, id : Int64) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'deleted'
    #|WHERE id = $1
  ignore(tx.execute(sql, params=[id]))
}
