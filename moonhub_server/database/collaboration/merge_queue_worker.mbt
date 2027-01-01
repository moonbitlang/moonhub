///|
pub async fn insert_group(
  client : @database.Database,
  entry : Int64,
  base : String,
  parent : String,
  sha : String,
  name : String,
  timeout : Int64,
  batch_members~ : String? = None,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_queue_group (entry_id, base_sha, parent_sha, head_sha, head_ref, deadline, batch_members)
    #|VALUES (
    #|  $1,
    #|  $2,
    #|  $3,
    #|  $4,
    #|  $5,
    #|  floor(extract(epoch FROM clock_timestamp()))::bigint + $6,
    #|  $7
    #|)
  client.execute(sql, params=[
    entry, base, parent, sha, name, timeout, batch_members,
  ])
}

///|
fn decode_requirement(row : @pgclient.Row) -> @v1.RequiredCheck raise {
  let path : String = row.get_name("workflow_path")
  match (row.get_name("kind") : String) {
    "" => Workflow(path)
    "job" => Job(path, row.get_name("name"))
    "check" => Check(path, row.get_name("name"))
    "status" => Status(path, row.get_name("name"))
    _ => raise Failure::Failure("invalid required result")
  }
}

///|
let select_branch_required_check_sql : String =
  // language = SQL
  #|SELECT workflow_path, '' AS kind, '' AS name
  #|FROM branch_required_check
  #|WHERE repository_id = $1
  #|  AND branch = $2
  #|  AND whole_workflow = TRUE
  #|UNION ALL
  #|SELECT workflow_path, kind, name
  #|FROM branch_required_result
  #|WHERE repository_id = $1
  #|  AND branch = $2
  #|UNION ALL
  #|SELECT a.slug AS workflow_path, 'status' AS kind, s.context AS name
  #|FROM branch_required_status s
  #|JOIN repository_status_app a ON a.id = s.app_id
  #|WHERE s.repository_id = $1
  #|  AND s.branch = $2
  #|ORDER BY workflow_path, kind, name

///|
pub async fn queue_checks(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Array[@v1.RequiredCheck] {
  client
  .query_all(select_branch_required_check_sql, params=[repository_id.0, target])
  .map(decode_requirement)
}

///|
pub struct Run {
  id : @ids.RunId?
  commit_sha : String?
  state : String
  conclusion : String?
  finished_at_ms : Int64?
}

///|
fn decode_run(row : @pgclient.Row) -> Run raise {
  {
    id: match (row.get_name("id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    commit_sha: row.get_name("commit_sha"),
    state: row.get_name("state"),
    conclusion: row.get_name("conclusion"),
    finished_at_ms: row.get_name("finished_at_ms"),
  }
}

///|
pub async fn candidate_run(
  client : @database.Database,
  group_id : Int64,
  path : String,
  sha : String,
  repository_id : @domain.RepositoryId,
) -> Run? {
  let sql =
    // language = SQL
    #|SELECT id, commit_sha, status AS state,
    #|  conclusion, finished_at_ms
    #|FROM pipeline_current_run
    #|WHERE merge_group_id = $1
    #|  AND workflow_path = $2
    #|  AND commit_sha = $3
    #|  AND repository_id = $4
  client
  .query_opt(sql, params=[group_id, path, sha, repository_id.0])
  .map(decode_run)
}

///|
pub struct Recovery {
  id : Int64
  number : Int64
  actor_id : @domain.UserId
  result_sha : String
  batch_base_sha : String
}

///|
fn decode_recovery(row : @pgclient.Row) -> Recovery raise {
  {
    id: row.get_name("id"),
    number: row.get_name("number"),
    actor_id: @ids.Id::new(row.get_name("actor_id")),
    result_sha: row.get_name("result_sha"),
    batch_base_sha: row.get_name("batch_base_sha"),
  }
}

///|
pub async fn recovery_entries(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Array[Recovery] {
  let sql =
    // language = SQL
    #|SELECT q.id, m.number, j.actor_id, j.result_sha, q.batch_base_sha,
    #|  q.batch_position
    #|FROM merge_queue_entry q
    #|JOIN merge_request m ON m.id = q.merge_request_id
    #|JOIN merge_job j ON j.merge_request_id = m.id
    #|WHERE m.repository_id = $1
    #|  AND COALESCE(q.queue_target_branch, m.target_branch) = $2
    #|  AND q.active = TRUE
    #|  AND j.result_sha IS NOT NULL
    #|ORDER BY q.batch_position, q.id
  client.query_all(sql, params=[repository_id.0, branch]).map(decode_recovery)
}

///|
pub async fn reset_batch(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute(clear_queue_batch_sql, params=[id])
}

///|
pub async fn reset_job(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_job
    #|SET status = 'pending',
    #|  result_sha = NULL, publication_target_sha = NULL, publication_order = NULL
    #|WHERE merge_request_id = (
    #|  SELECT merge_request_id
    #|  FROM merge_queue_entry
    #|  WHERE id = $1
    #|)
  tx.execute(sql, params=[id])
}

///|
pub async fn start_batch(
  tx : @database.DbTransaction,
  base : String,
  group : Int64,
  position : Int64,
  last : Bool,
  entry : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET batch_base_sha = $1,
    #|  batch_group_id = $2,
    #|  batch_position = $3,
    #|  batch_last = $4
    #|WHERE id = $5 AND active AND batch_group_id IS NULL
  tx.execute(sql, params=[base, group, position, last, entry])
}

///|

///|
pub struct BatchEntry {
  id : Int64
  number : Int64
  actor_id : @domain.UserId
  job_id : Int64
  expected_head_sha : String
  expected_target_branch : String
  expected_edit_version : Int64
  push_current : Bool
  queue_target_branch : String
  stack_root_entry_id : Int64?
  bisect_group_id : Int64?
  bisect_round : Int32
  bisect_sequential : Bool
  queued_at : Int64
}

///|
fn decode_batchentry(row : @pgclient.Row) -> BatchEntry raise {
  {
    id: row.get_name("id"),
    number: row.get_name("number"),
    actor_id: @ids.Id::new(row.get_name("actor_id")),
    job_id: row.get_name("job_id"),
    expected_head_sha: row.get_name("expected_head_sha"),
    expected_target_branch: row.get_name("expected_target_branch"),
    expected_edit_version: row.get_name("expected_edit_version"),
    push_current: row.get_name("push_current"),
    queue_target_branch: row.get_name("queue_target_branch"),
    stack_root_entry_id: row.get_name("stack_root_entry_id"),
    bisect_group_id: row.get_name("bisect_group_id"),
    bisect_round: row.get_name("bisect_round"),
    bisect_sequential: row.get_name("bisect_sequential"),
    queued_at: row.get_name("queued_at"),
  }
}

///|
pub async fn batch_entries(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
  limit : Int64,
) -> Array[BatchEntry] {
  let sql =
    // language = SQL
    #|SELECT q.id, m.number, j.actor_id, j.job_id, j.expected_head_sha, j.expected_target_branch, j.expected_edit_version,
    #|  j.expected_push_key IS NOT DISTINCT FROM (SELECT p.source_key FROM repository_last_push p
    #|    WHERE p.repository_id=m.repository_id AND p.branch=m.source_branch) AS push_current,
    #|  COALESCE(q.queue_target_branch, m.target_branch) AS queue_target_branch,
    #|  q.stack_root_entry_id,
    #|  q.bisect_group_id,
    #|  q.bisect_round,
    #|  q.bisect_sequential,
    #|  q.queued_at
    #|FROM merge_queue_entry q
    #|JOIN merge_request m ON m.id = q.merge_request_id
    #|JOIN merge_job j ON j.merge_request_id = m.id
    #|WHERE m.repository_id = $1
    #|  AND COALESCE(q.queue_target_branch, m.target_branch) = $2
    #|  AND q.active = TRUE
    #|ORDER BY q.priority, q.id
    #|LIMIT $3
  client
  .query_all(sql, params=[repository_id.0, branch, limit])
  .map(decode_batchentry)
}

///|
pub struct QueueGroup {
  id : Int64
  state : String
  base_sha : String
  head_sha : String
  parent_sha : String
  expired : Bool
  deadline : Int64
  last_error : String
  batch_members : String?
}

///|
fn decode_queuegroup(row : @pgclient.Row) -> QueueGroup raise {
  {
    id: row.get_name("id"),
    state: row.get_name("state"),
    base_sha: row.get_name("base_sha"),
    head_sha: row.get_name("head_sha"),
    parent_sha: row.get_name("parent_sha"),
    expired: row.get_name("expired"),
    deadline: row.get_name("deadline"),
    last_error: row.get_name("last_error"),
    batch_members: row.get_name("batch_members"),
  }
}

///|
pub async fn queue_group(
  client : @database.Database,
  id : Int64,
) -> QueueGroup? {
  let sql =
    // language = SQL
    #|SELECT *, deadline <= floor(extract(epoch FROM clock_timestamp()))::bigint AS expired
    #|FROM merge_queue_group
    #|WHERE entry_id = $1
    #|  AND state IN ('pending', 'checking')
  client.query_opt(sql, params=[id]).map(decode_queuegroup)
}

///|
pub async fn entry_wait_done(
  client : @database.Database,
  entry_id : Int64,
  wait_seconds : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT queued_at + $2 <= floor(extract(epoch FROM clock_timestamp()))::bigint AS wait_done
    #|FROM merge_queue_entry
    #|WHERE id = $1
  client.query_one(sql, params=[entry_id, wait_seconds]).get_name("wait_done")
}

///|
pub async fn wait_done(
  client : @database.Database,
  group : Int64,
  wait_seconds : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET
    #|  ready_since = COALESCE(ready_since, floor(extract(epoch FROM clock_timestamp()))::bigint)
    #|WHERE id = $1
    #|RETURNING
    #|  ready_since + $2 <= floor(extract(epoch FROM clock_timestamp()))::bigint AS wait_done
  client.query_one(sql, params=[group, wait_seconds]).get_name("wait_done")
}

///|
pub struct NextQueue {
  repository_id : @domain.RepositoryId
  team_id : Int64
  owner : String
  name : String
  target_branch : String
}

///|
fn decode_nextqueue(row : @pgclient.Row) -> NextQueue raise {
  {
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    target_branch: row.get_name("target_branch"),
  }
}

///|
pub async fn next_queue(client : @database.Database) -> NextQueue? {
  let sql =
    // language = SQL
    #|SELECT r.id AS repository_id, r.namespace_id AS team_id, r.name, n.name_key AS owner,
    #|  COALESCE(q.queue_target_branch, m.target_branch) AS target_branch
    #|FROM merge_queue_entry q
    #|JOIN merge_request m ON m.id = q.merge_request_id
    #|JOIN repository r ON r.id = m.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.ready = TRUE
    #|  AND q.active = TRUE
    #|  AND q.poll_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|ORDER BY q.poll_after, q.id
    #|LIMIT 1
  client.query_opt(sql).map(decode_nextqueue)
}

///|
pub async fn defer_queue(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET poll_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 2
    #|WHERE id IN (
    #|  SELECT q.id
    $|  \{active_queue_entries}
    #|)
  client.execute(sql, params=[repository_id.0, branch])
}

///|
pub struct Cleanup {
  id : Int64
  repository_id : @domain.RepositoryId
  team_id : Int64
  owner : String
  name : String
  head_ref : String
  head_sha : String
}

///|
fn decode_cleanup(row : @pgclient.Row) -> Cleanup raise {
  {
    id: row.get_name("id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    head_ref: row.get_name("head_ref"),
    head_sha: row.get_name("head_sha"),
  }
}

///|
pub async fn cleanup_group(client : @database.Database) -> Cleanup? {
  let sql =
    // language = SQL
    #|SELECT
    #|  g.id,
    #|  g.head_ref,
    #|  g.head_sha,
    #|  r.id AS repository_id,
    #|  r.namespace_id AS team_id,
    #|  r.name,
    #|  n.name_key AS owner
    #|FROM merge_queue_group g
    #|JOIN merge_queue_entry q ON q.id = g.entry_id
    #|JOIN merge_request m ON m.id = q.merge_request_id
    #|JOIN repository r ON r.id = m.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE g.ref_cleaned = FALSE
    #|  AND g.state IN ('merged', 'failed', 'obsolete')
    #|  AND g.retry_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|  AND r.ready = TRUE
    #|ORDER BY g.retry_after, g.id
    #|LIMIT 1
  client.query_opt(sql).map(decode_cleanup)
}

///|
pub async fn delay_cleanup(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET retry_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 5
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn complete_cleanup(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET ref_cleaned = TRUE
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
/// Follow only the selected, published groups on this branch. A missing link
/// (including an ordinary target push) cannot establish a complete range.
pub async fn published_queue_sources(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
  tip : String,
  original : String,
) -> Array[String]? {
  let sql =
    // language = SQL
    #|WITH RECURSIVE published AS (
    #|  SELECT g.head_sha, g.parent_sha, j.expected_head_sha AS source_sha,
    #|         count(*) OVER (PARTITION BY g.head_sha) AS matches
    #|  FROM merge_request m
    #|  JOIN merge_job j ON j.merge_request_id = m.id AND j.status = 'succeeded'
    #|  JOIN merge_queue_entry q ON q.merge_request_id = m.id AND NOT q.active
    #|  JOIN merge_queue_group g ON g.id = q.batch_group_id AND g.entry_id = q.id
    #|  WHERE m.repository_id = $1 AND m.target_branch = $2
    #|    AND m.status = 'merged' AND g.state = 'merged'
    #|    AND g.head_sha = m.merged_sha AND g.head_sha = j.result_sha
    #|), chain(parent_sha, source_sha, depth) AS (
    #|  SELECT parent_sha, source_sha, 1 FROM published
    #|  WHERE head_sha = $3 AND matches = 1
    #|  UNION ALL
    #|  SELECT p.parent_sha, p.source_sha, c.depth + 1
    #|  FROM chain c JOIN published p ON p.head_sha = c.parent_sha
    #|  WHERE c.parent_sha <> $4 AND p.matches = 1 AND c.depth < 100
    #|)
    #|SELECT parent_sha, source_sha FROM chain ORDER BY depth
  let rows = client.query_all(sql, params=[
    repository_id.0,
    branch,
    tip,
    original,
  ])
  guard rows.last() is Some(row) &&
    (row.get_name("parent_sha") : String) == original else {
    return None
  }
  Some(rows.map(row => row.get_name("source_sha")))
}
