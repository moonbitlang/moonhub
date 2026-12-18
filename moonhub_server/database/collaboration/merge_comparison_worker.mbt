///|
pub async fn finish_comparison(
  tx : @database.DbTransaction,
  comparison_requested : Int64,
  state : String,
  merge_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE merge_request SET comparison_processed = ?, comparison_state = ?, comparison_poll_after = CAST(strftime('%s', 'now') AS BIGINT) + 60, workflow_event_pending = CASE WHEN ? = 'current' THEN 0 ELSE workflow_event_pending END, checks_poll_after = CASE WHEN comparison_state <> ? OR comparison_requested <> comparison_processed THEN 0 ELSE checks_poll_after END WHERE id = ?",
    params=[comparison_requested, state, state, state, merge_id],
  )
}

///|
pub async fn retry_comparison(
  tx : @database.DbTransaction,
  merge_id : Int64,
  comparison_requested : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE merge_request SET comparison_poll_after = 0 WHERE id = ? AND comparison_requested = ? AND status = 'open'",
    params=[merge_id, comparison_requested],
  )
}

///|
pub async fn delete_work(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute("DELETE FROM merge_comparison_work WHERE merge_request_id = ?", params=[
    id,
  ])
}

///|
pub struct Work {
  merge_request_id : Int64
}

///|
fn decode_work(row : @database.DbRow) -> Work raise {
  { merge_request_id: row.get_name("merge_request_id"), }
}

///|
pub async fn comparison_work(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
) -> Array[Work] {
  client
  .query_all(
    "SELECT merge_request_id FROM merge_comparison_work WHERE repository_id = ?",
    params=[repository_id],
  )
  .map(decode_work)
}

///|
pub async fn due_comparisons(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
) -> Array[MergeRequest] {
  client
  .query_all(
    "\{merge_request_select} WHERE m.repository_id = ? AND m.status = 'open' AND m.comparison_poll_after <= CAST(strftime('%s', 'now') AS BIGINT) AND COALESCE(j.status, '') NOT IN ('pending', 'running') ORDER BY (m.comparison_requested > m.comparison_processed) DESC, m.comparison_poll_after, m.id LIMIT 8",
    params=[repository_id],
  )
  .map(MergeRequest::from_row)
}

///|
pub async fn delay_comparison(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE merge_request SET comparison_poll_after = CAST(strftime('%s', 'now') AS BIGINT) + 5 WHERE id = ?",
    params=[merge_id],
  )
}

///|
pub async fn insert_work(
  tx : @database.DbTransaction,
  id : Int64,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  tx.execute("INSERT INTO merge_comparison_work VALUES (?, ?)", params=[
    id, repository_id,
  ])
}

///|
pub async fn fail_checks(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE merge_check SET state = 'error', last_error = 'Branch comparison unavailable. Approve checks again after it is restored.' WHERE merge_request_id = ? AND state IN ('pending', 'awaiting_approval')",
    params=[merge_id],
  )
}

///|
pub struct Scope {
  id : @domain.RepositoryId
  team_id : Int64
  owner : String
  name : String
}

///|
fn decode_scope(row : @database.DbRow) -> Scope raise {
  {
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  }
}

///|
pub async fn comparison_scopes(
  client : @database.DbClient,
  after : Int64,
) -> Array[Scope] {
  client
  .query_all(
    (
      #|WITH due AS (
      #|  SELECT m.repository_id FROM merge_request m
      #|  LEFT JOIN merge_job j ON j.merge_request_id = m.id
      #|  WHERE m.repository_id > ? AND m.status = 'open' AND m.comparison_poll_after <= CAST(strftime('%s', 'now') AS BIGINT)
      #|    AND COALESCE(j.status, '') NOT IN ('pending', 'running')
      #|  UNION SELECT repository_id FROM merge_comparison_ref_intent WHERE repository_id > ?
      #|  UNION SELECT repository_id FROM merge_comparison_work WHERE repository_id > ?
      #|)
      #|SELECT r.id, r.team_id, r.name, t.name_key AS owner FROM due
      #|JOIN repository r ON r.id = due.repository_id JOIN team t ON t.id = r.team_id
      #|WHERE r.ready = 1 ORDER BY r.id LIMIT 16
    ),
    params=[after, after, after],
  )
  .map(decode_scope)
}
