///|
pub async fn push_enabled(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
) -> Bool {
  client
  .query_one("SELECT pipeline_push_enabled FROM repository WHERE id = ?", params=[
    repository_id,
  ])
  .get_name("pipeline_push_enabled")
}

///|
pub async fn set_push(
  tx : @database.DbTransaction,
  enabled : Bool,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  tx.execute("UPDATE repository SET pipeline_push_enabled = ? WHERE id = ?", params=[
    enabled, repository_id,
  ])
}

///|
pub async fn requires_push(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Bool {
  tx
  .query_one(
    "SELECT (pipeline_push_enabled = 1 OR EXISTS (SELECT 1 FROM branch_required_check b WHERE b.repository_id = repository.id) OR EXISTS (SELECT 1 FROM merge_request m WHERE m.repository_id = repository.id AND m.status = 'open')) AS pipeline_push_enabled FROM repository WHERE id = ?",
    params=[repository_id],
  )
  .get_name("pipeline_push_enabled")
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
  tx.execute(
    "INSERT INTO repository_ref_event (repository_id, actor_id, source_key, reference, old_sha, new_sha, state) VALUES (?, ?, ?, ?, ?, ?, 'prepared')",
    params=[repository_id, actor_id, source_key, reference, old_sha, new_sha],
  )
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
  tx.execute(
    "UPDATE repository_ref_event SET state = ? WHERE repository_id = ? AND source_key = ? AND reference = ? AND old_sha = ? AND new_sha = ? AND state = 'prepared'",
    params=[status, repository_id, source_key, reference, old_sha, new_sha],
  )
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
) -> Int32 {
  tx.execute(
    "INSERT INTO repository_ref_event (repository_id, actor_id, source_key, reference, old_sha, new_sha, pin_ref, state) SELECT id, ?, ?, ?, ?, ?, ?, 'ready' FROM repository WHERE id = ? AND (pipeline_push_enabled = 1 OR EXISTS (SELECT 1 FROM branch_required_check b WHERE b.repository_id = repository.id) OR EXISTS (SELECT 1 FROM merge_request m WHERE m.repository_id = repository.id AND m.status = 'open')) ON CONFLICT DO NOTHING",
    params=[actor_id, source_key, reference, previous, sha, pin, repository_id],
  )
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
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
) -> Array[RefEvent] {
  client
  .query_all(
    "SELECT * FROM repository_ref_event WHERE repository_id = ? AND state IN ('prepared', 'committed') ORDER BY id",
    params=[repository_id],
  )
  .map(row => RefEvent::{
    id: row.get_name("id"),
    new_sha: row.get_name("new_sha"),
    old_sha: row.get_name("old_sha"),
    reference: row.get_name("reference"),
    state: row.get_name("state"),
  })
}

///|
pub async fn abort_ref(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "UPDATE repository_ref_event SET state = 'aborted' WHERE id = ?",
    params=[id],
  )
}

///|
pub async fn pin_ref(
  client : @database.DbClient,
  pin : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_ref_event SET state = 'ready', pin_ref = ? WHERE id = ?",
    params=[pin, id],
  )
}
