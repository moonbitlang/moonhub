///|
pub async fn finish_comparison(
  tx : @database.DbTransaction,
  comparison_requested : Int64,
  state : String,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  comparison_processed = $1,
    #|  comparison_state = $2,
    #|  comparison_poll_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 60,
    #|  workflow_event_pending = CASE
    #|    WHEN $3 = 'current' THEN FALSE
    #|    ELSE workflow_event_pending
    #|  END,
    #|  checks_poll_after = CASE
    #|    WHEN comparison_state <> $4 OR comparison_requested <> comparison_processed THEN 0
    #|    ELSE checks_poll_after
    #|  END
    #|WHERE id = $5
  tx.execute(sql, params=[comparison_requested, state, state, state, merge_id])
}

///|
pub async fn retry_comparison(
  tx : @database.DbTransaction,
  merge_id : Int64,
  comparison_requested : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET comparison_poll_after = 0
    #|WHERE id = $1
    #|  AND comparison_requested = $2
    #|  AND status = 'open'
  tx.execute(sql, params=[merge_id, comparison_requested])
}

///|
pub async fn delete_work(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_comparison_work
    #|WHERE merge_request_id = $1
  tx.execute(sql, params=[id])
}

///|
pub struct Work {
  merge_request_id : Int64
}

///|
fn decode_work(row : @pgclient.Row) -> Work raise {
  { merge_request_id: row.get_name("merge_request_id"), }
}

///|
pub async fn comparison_work(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[Work] {
  let sql =
    // language = SQL
    #|SELECT merge_request_id
    #|FROM merge_comparison_work
    #|WHERE repository_id = $1
  client.query_all(sql, params=[repository_id.0]).map(decode_work)
}

///|
pub async fn due_comparisons(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[MergeRequest] {
  let sql =
    // language = SQL
    $|\{merge_request_select}
    #|WHERE m.repository_id = $1
    #|  AND m.status = 'open'
    #|  AND m.comparison_poll_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|  AND COALESCE(j.status, '') NOT IN ('pending', 'running')
    #|ORDER BY (m.comparison_requested - m.comparison_processed) DESC,
    #|  m.comparison_poll_after, m.id
    #|LIMIT 16
  client.query_all(sql, params=[repository_id.0]).map(MergeRequest::from_row)
}

///|
pub async fn delay_comparison(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET comparison_poll_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 5
    #|WHERE id = $1
  tx.execute(sql, params=[merge_id])
}

///|
pub async fn insert_work(
  tx : @database.DbTransaction,
  id : Int64,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_comparison_work
    #|VALUES ($1, $2)
  tx.execute(sql, params=[id, repository_id.0])
}

///|
pub async fn fail_checks(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET
    #|  state = 'error',
    #|  last_error = 'Branch comparison unavailable. Approve checks again after it is restored.'
    #|WHERE merge_request_id = $1
    #|  AND NOT requires_explicit_approval
    #|  AND state IN ('pending', 'awaiting_approval')
  tx.execute(sql, params=[merge_id])
}

///|
pub struct Scope {
  id : @domain.RepositoryId
  team_id : Int64
  owner : String
  name : String
}

///|
fn decode_scope(row : @pgclient.Row) -> Scope raise {
  {
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  }
}

///|
pub async fn comparison_scopes(
  client : @database.Database,
  after : Int64,
) -> Array[Scope] {
  let sql =
    // language = SQL
    #|WITH due AS (
    #|  SELECT m.repository_id
    #|  FROM merge_request m
    #|  LEFT JOIN merge_job j ON j.merge_request_id = m.id
    #|  WHERE m.repository_id > $1
    #|    AND m.status = 'open'
    #|    AND m.comparison_poll_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|    AND COALESCE(j.status, '') NOT IN ('pending', 'running')
    #|  UNION
    #|  SELECT repository_id
    #|  FROM merge_comparison_ref_intent
    #|  WHERE repository_id > $2
    #|  UNION
    #|  SELECT repository_id
    #|  FROM merge_comparison_work
    #|  WHERE repository_id > $3
    #|  UNION
    #|  SELECT repository_id FROM merge_ref_publication WHERE repository_id > $1
    #|)
    #|SELECT r.id, r.namespace_id AS team_id, r.name, n.name_key AS owner
    #|FROM due
    #|JOIN repository r ON r.id = due.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.ready = TRUE
    #|ORDER BY r.id
    #|LIMIT 16
  client.query_all(sql, params=[after, after, after]).map(decode_scope)
}
