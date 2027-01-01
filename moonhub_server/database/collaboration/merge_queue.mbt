///|
pub async fn queue_rule(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Rule? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM branch_rule
    #|WHERE repository_id = $1
    #|  AND branch = $2
    #|  AND merge_queue = TRUE
  client.query_opt(sql, params=[repository_id.0, branch]).map(decode_rule)
}

///|
pub async fn obsolete_groups(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  from_entry : Int64,
) -> Int32 {
  let entries =
    // language = SQL
    #|SELECT q.id
    $|\{active_queue_entries}
    #|  AND (
    #|    CAST($3 AS BIGINT) = 0
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM merge_queue_entry a
    #|      WHERE a.id = $3
    #|        AND (q.priority > a.priority OR (q.priority = a.priority AND q.id >= a.id))
    #|    )
    #|  )
  let update_merge_queue_group_sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET state = 'obsolete'
    #|WHERE state IN ('pending', 'checking')
    #|  AND entry_id IN (
    $|    \{entries}
    #|  )
  tx.lock(Branch(repository_id.0, branch))
  tx.execute(update_merge_queue_group_sql, params=[
    repository_id.0,
    branch,
    from_entry,
  ])
}

///|
let wake_merge_queue_sql : String =
  // language = SQL
  #|UPDATE merge_queue_entry
  #|SET poll_after = 0
  #|WHERE id IN (
  #|  SELECT q.id
  $|  \{active_queue_entries}
  #|)

///|
pub async fn poll_queue(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  tx.execute(wake_merge_queue_sql, params=[repository_id.0, branch])
}

///|
pub async fn poll_queue_db(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  client.execute(wake_merge_queue_sql, params=[repository_id.0, branch])
}

///|
priv struct Entry {
  id : Int64
  number : Int64
  title : String
}

///|
fn decode_entry(row : @pgclient.Row) -> Entry raise {
  {
    id: row.get_name("id"),
    number: row.get_name("number"),
    title: row.get_name("title"),
  }
}

///|
async fn queue_entries(
  tx : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Array[Entry] {
  let sql =
    // language = SQL
    #|SELECT q.id, m.number, m.title
    $|\{active_queue_entries}
    #|ORDER BY q.priority, q.id
  tx.query_all(sql, params=[repository_id.0, branch]).map(decode_entry)
}

///|
priv struct Candidate {
  id : Int64
  state : String
  head_sha : String
}

///|
fn decode_candidate(row : @pgclient.Row) -> Candidate raise {
  {
    id: row.get_name("id"),
    state: row.get_name("state"),
    head_sha: row.get_name("head_sha"),
  }
}

///|
async fn active_group(
  tx : @database.DbReadSnapshot,
  entry_id : Int64,
) -> Candidate? {
  let sql =
    // language = SQL
    #|SELECT id, state, head_sha
    #|FROM merge_queue_group
    #|WHERE entry_id = $1
    #|  AND state IN ('pending', 'checking')
  tx.query_opt(sql, params=[entry_id]).map(decode_candidate)
}

///|
priv struct RunNumber {
  number : Int64
}

///|
fn decode_runnumber(row : @pgclient.Row) -> RunNumber raise {
  { number: row.get_name("number"), }
}

///|
async fn group_runs(
  tx : @database.DbReadSnapshot,
  group_id : Int64,
) -> Array[RunNumber] {
  let sql =
    // language = SQL
    #|SELECT number
    #|FROM pipeline_current_run
    #|WHERE merge_group_id = $1
    #|ORDER BY number
  tx.query_all(sql, params=[group_id]).map(decode_runnumber)
}

///|
pub async fn fail_group_by_id(
  tx : @database.DbTransaction,
  reason : String,
  group_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET state = 'failed',
    #|  last_error = $1
    #|WHERE id = $2
    #|  AND state IN ('pending', 'checking')
  tx.execute(sql, params=[reason, group_id])
}

///|
pub async fn obsolete_group_by_id(
  tx : @database.DbTransaction,
  group_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET state = 'obsolete'
    #|WHERE id = $1
    #|  AND state IN ('pending', 'checking')
  tx.execute(sql, params=[group_id])
}

///|
pub async fn obsolete_entry_groups(
  tx : @database.DbTransaction,
  entry_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET state = 'obsolete'
    #|WHERE entry_id = $1
    #|  AND state IN ('pending', 'checking')
  tx.execute(sql, params=[entry_id])
}

///|
pub async fn obsolete_merge_request_groups(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET state = 'obsolete'
    #|WHERE state IN ('pending', 'checking')
    #|  AND entry_id IN (
    #|    SELECT id
    #|    FROM merge_queue_entry
    #|    WHERE merge_request_id = $1
    #|  )
  tx.execute(sql, params=[merge_id])
}

///|
pub struct StackPeerEntry {
  entry_id : Int64
  merge_request_id : Int64
  number : Int64
  queue_target : String
}

///|
fn decode_stack_peer_entry(row : @pgclient.Row) -> StackPeerEntry raise {
  {
    entry_id: row.get_name("entry_id"),
    merge_request_id: row.get_name("merge_request_id"),
    number: row.get_name("number"),
    queue_target: row.get_name("queue_target"),
  }
}

///|
pub async fn stack_dependent_entries(
  tx : @database.DbTransaction,
  entry_id : Int64,
) -> Array[StackPeerEntry] {
  let sql =
    // language = SQL
    #|SELECT
    #|  q.id AS entry_id,
    #|  q.merge_request_id,
    #|  m.number,
    #|  COALESCE(q.queue_target_branch, m.target_branch) AS queue_target
    #|FROM merge_queue_entry src
    #|JOIN merge_queue_entry q
    #|  ON q.stack_root_entry_id = src.stack_root_entry_id
    #| AND q.active = TRUE
    #| AND q.id > src.id
    #|JOIN merge_request m ON m.id = q.merge_request_id
    #|WHERE src.id = $1
    #|  AND src.stack_root_entry_id IS NOT NULL
    #|ORDER BY q.id ASC
  tx.query_all(sql, params=[entry_id]).map(decode_stack_peer_entry)
}

///|
pub async fn entry_queue_target(
  tx : @database.DbTransaction,
  entry_id : Int64,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT COALESCE(q.queue_target_branch, m.target_branch) AS queue_target
    #|FROM merge_queue_entry q
    #|JOIN merge_request m ON m.id = q.merge_request_id
    #|WHERE q.id = $1
  tx.query_opt(sql, params=[entry_id]).map(row => row.get_name("queue_target"))
}

///|
pub async fn set_bisect_group(
  tx : @database.DbTransaction,
  entry_ids : Array[Int64],
  bisect_group_id : Int64?,
  bisect_round : Int32,
  sequential : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET bisect_group_id = $2,
    #|  bisect_round = $3,
    #|  bisect_sequential = $4,
    #|  poll_after = 0
    #|WHERE id = ANY($1::bigint[])
    #|  AND active = TRUE
  tx.execute(sql, params=[entry_ids, bisect_group_id, bisect_round, sequential])
}

///|
pub async fn clear_bisect_state(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET bisect_group_id = NULL,
    #|  poll_after = 0
    #|WHERE id IN (
    #|  SELECT q.id
    $|  \{active_queue_entries}
    #|)
  tx.execute(sql, params=[repository_id.0, branch])
}

///|
pub async fn fail_group(
  tx : @database.DbTransaction,
  reason : String,
  entry : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET state = 'failed',
    #|  last_error = $1
    #|WHERE entry_id = $2
    #|  AND state IN ('pending', 'checking')
  tx.execute(sql, params=[reason, entry])
}

///|
let clear_queue_batch_sql : String =
  // language = SQL
  #|UPDATE merge_queue_entry
  #|SET
  #|  batch_base_sha = NULL,
  #|  batch_group_id = NULL,
  #|  batch_position = NULL,
  #|  batch_last = FALSE
  #|WHERE id = $1

///|
pub async fn clear_batch(tx : @database.DbTransaction, entry : Int64) -> Int32 {
  tx.execute(clear_queue_batch_sql, params=[entry])
}

///|
pub async fn deactivate(tx : @database.DbTransaction, entry : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET active = FALSE
    #|WHERE id = $1
    #|  AND active = TRUE
  tx.execute(sql, params=[entry])
}

///|
pub async fn fail_queued_job(
  tx : @database.DbTransaction,
  reason : String,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_job
    #|SET
    #|  status = 'failed',
    #|  result_sha = NULL, publication_target_sha = NULL, publication_order = NULL,
    #|  last_error = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE merge_request_id = $2
  tx.execute(sql, params=[reason, merge_id])
}

///|
pub async fn poll_merge(
  tx : @database.DbTransaction,
  merge_id : Int64,
  refresh : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET comparison_requested = CASE WHEN $2 THEN GREATEST(comparison_requested, comparison_processed + 1)
    #|  ELSE comparison_requested END,
    #|  comparison_poll_after = 0,
    #|  checks_poll_after = 0
    #|WHERE id = $1
  tx.execute(sql, params=[merge_id, refresh])
}

///|
pub async fn active_entry(
  client : @database.Database,
  merge_id : Int64,
  entry : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_queue_entry
    #|WHERE merge_request_id = $1
    #|  AND id = $2
    #|  AND active = TRUE
  client.query_opt(sql, params=[merge_id, entry]).map(_ => ())
}

///|
pub async fn approved_source(
  reader : @database.DbReadSnapshot,
  team : Int64,
  merge_id : Int64,
  check_generation : Int64,
  source : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT a.user_id
    $|\{approved_execution_from_sql}
    #|LIMIT 1
  reader
  .query_opt(sql, params=[team, merge_id, check_generation, source])
  .map(_ => ())
}

///|
let active_queue_entries : String =
  // language = SQL
  #|FROM merge_queue_entry q
  #|JOIN merge_request m ON m.id = q.merge_request_id
  #|WHERE m.repository_id = $1
  #|  AND COALESCE(q.queue_target_branch, m.target_branch) = $2
  #|  AND q.active = TRUE

///|
pub async fn queue_items(
  tx : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Array[@v1.QueueItem] {
  let rows = queue_entries(tx, repository_id, branch)
  [
    for row in rows => {
      let entry_id : Int64 = row.id
      let group = active_group(tx, entry_id)
      let (state, candidate_sha, run_numbers) : (
        @v1.QueueState,
        String,
        Array[@v1.RunNumber],
      ) = match group {
        Some(group) => {
          let runs = group_runs(tx, (group.id : Int64))
          (
            @v1.QueueState::parse(group.state),
            group.head_sha,
            runs.map(run => @v1.RunNumber::new(run.number)),
          )
        }
        None => (Queued, "", [])
      }
      @v1.QueueItem::{
        id: @v1.ResourceId::new(entry_id),
        number: @v1.ResourceNumber::new(row.number),
        title: row.title,
        state,
        candidate_sha,
        run_numbers,
      }
    }
  ]
}
