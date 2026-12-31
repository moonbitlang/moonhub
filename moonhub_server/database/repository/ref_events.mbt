///|
pub async fn push_enabled(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT pipeline_push_enabled
    #|FROM repository
    #|WHERE id = $1
  client
  .query_one(sql, params=[repository_id.0])
  .get_name("pipeline_push_enabled")
}

///|
pub async fn set_push(
  tx : @database.DbTransaction,
  enabled : Bool,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET pipeline_push_enabled = $1
    #|WHERE id = $2
  tx.execute(sql, params=[enabled, repository_id.0])
}

///|
pub async fn requires_push(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT
    #|  (
    #|    pipeline_push_enabled = TRUE
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM branch_required_check b
    #|      WHERE b.repository_id = repository.id
    #|    )
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM merge_request m
    #|      WHERE m.repository_id = repository.id
    #|        AND m.status = 'open'
    #|    )
    #|  ) AS pipeline_push_enabled
    #|FROM repository
    #|WHERE id = $1
  tx.query_one(sql, params=[repository_id.0]).get_name("pipeline_push_enabled")
}

///|
pub async fn prepare_ref(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  source_key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_ref_event (repository_id, actor_id, source_key, reference, old_sha, new_sha, state)
    #|VALUES ($1, $2, $3, $4, $5, $6, 'prepared')
  tx.execute(sql, params=[
    repository_id.0,
    actor_id.0,
    source_key,
    reference,
    old_sha,
    new_sha,
  ])
}

///|
pub async fn finish_ref(
  tx : @database.DbTransaction,
  status : String,
  repository_id : @domain.RepositoryId,
  source_key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_ref_event
    #|SET state = $1
    #|WHERE repository_id = $2
    #|  AND source_key = $3
    #|  AND reference = $4
    #|  AND old_sha = $5
    #|  AND new_sha = $6
    #|  AND state = 'prepared'
  tx.execute(sql, params=[
    status,
    repository_id.0,
    source_key,
    reference,
    old_sha,
    new_sha,
  ])
}

///|
pub async fn merged_ref(
  tx : @database.DbTransaction,
  actor_id : @domain.UserId,
  source_key : String,
  reference : String,
  previous : String,
  sha : String,
  pin : String,
  repository_id : @domain.RepositoryId,
  publication_order : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_ref_event (
    #|  id, repository_id,
    #|  actor_id,
    #|  source_key,
    #|  reference,
    #|  old_sha,
    #|  new_sha,
    #|  pin_ref,
    #|  state
    #|)
    #|SELECT $8, id, $1, $2, $3, $4, $5, $6, 'ready'
    #|FROM repository
    #|WHERE id = $7
    #|  AND (
    #|    pipeline_push_enabled = TRUE
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM branch_required_check b
    #|      WHERE b.repository_id = repository.id
    #|    )
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM merge_request m
    #|      WHERE m.repository_id = repository.id
    #|        AND m.status = 'open'
    #|    )
    #|  )
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[
    actor_id.0,
    source_key,
    reference,
    previous,
    sha,
    pin,
    repository_id.0,
    publication_order,
  ])
}

///|
pub struct RefEvent {
  id : Int64
  new_sha : String
  old_sha : String
  reference : String
  state : String
}

///|
pub async fn ref_events(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[RefEvent] {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_ref_event
    #|WHERE repository_id = $1
    #|  AND state IN ('prepared', 'committed')
    #|ORDER BY id
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => RefEvent::{
    id: row.get_name("id"),
    new_sha: row.get_name("new_sha"),
    old_sha: row.get_name("old_sha"),
    reference: row.get_name("reference"),
    state: row.get_name("state"),
  })
}

///|
pub async fn abort_ref(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_ref_event
    #|SET state = 'aborted'
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn pin_ref(
  client : @database.Database,
  pin : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_ref_event
    #|SET state = 'ready',
    #|  pin_ref = $1
    #|WHERE id = $2
  client.execute(sql, params=[pin, id])
}
