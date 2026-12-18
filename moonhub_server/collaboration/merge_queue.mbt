///|
#derive(Eq)
pub(all) struct MergeQueuePolicy {
  merge_method : String
  build_concurrency : Int64
  timeout_minutes : Int64
  minimum_batch : Int64
  maximum_batch : Int64
  batch_wait_minutes : Int64
  only_passing : Bool
}

///|
pub fn default_merge_queue_policy() -> MergeQueuePolicy {
  {
    merge_method: "merge",
    build_concurrency: 5L,
    timeout_minutes: 60L,
    minimum_batch: 1L,
    maximum_batch: 1L,
    batch_wait_minutes: 5L,
    only_passing: true,
  }
}

///|
fn MergeQueuePolicy::from_row(row : @database.DbRow) -> MergeQueuePolicy raise {
  {
    merge_method: row.get_name("queue_merge_method"),
    build_concurrency: row.get_name("queue_build_concurrency"),
    timeout_minutes: row.get_name("queue_timeout_minutes"),
    minimum_batch: row.get_name("queue_minimum_batch"),
    maximum_batch: row.get_name("queue_maximum_batch"),
    batch_wait_minutes: row.get_name("queue_batch_wait_minutes"),
    only_passing: row.get_name("queue_only_passing"),
  }
}

///|
pub async fn merge_queue_policy(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> MergeQueuePolicy? {
  pool.with_client(client => {
    client
    .query_opt(
      "SELECT * FROM branch_rule WHERE repository_id = ? AND branch = ? AND merge_queue = 1",
      params=[repository_id, branch],
    )
    .map(MergeQueuePolicy::from_row)
  })
}

///|
let active_queue_entries : String =
  #|FROM merge_queue_entry q JOIN merge_request m ON m.id = q.merge_request_id
  #|WHERE m.repository_id = ? AND m.target_branch = ? AND q.active = 1

///|
async fn invalidate_queue_groups(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  from_entry~ : Int64 = 0L,
) -> Unit {
  let entries = "SELECT q.id \{active_queue_entries} AND (CAST(? AS BIGINT) = 0 OR EXISTS (SELECT 1 FROM merge_queue_entry a WHERE a.id = ? AND (q.priority > a.priority OR (q.priority = a.priority AND q.id >= a.id))))"
  ignore(
    tx.execute(
      "UPDATE merge_queue_group SET state = 'obsolete' WHERE state IN ('pending', 'checking') AND entry_id IN (\{entries})",
      params=[repository_id, branch, from_entry, from_entry],
    ),
  )
  ignore(
    tx.execute(
      "UPDATE merge_queue_entry SET poll_after = 0 WHERE id IN (SELECT q.id \{active_queue_entries})",
      params=[repository_id, branch],
    ),
  )
}

///|
pub struct MergeQueueItem {
  id : Int64
  number : Int64
  title : String
  state : String
  candidate_sha : String
  run_numbers : Array[Int64]
}

///|
pub async fn merge_queue_items(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser?,
  branch : String,
) -> Array[MergeQueueItem] {
  @repository.require_repository_read(pool, actor, scope)
  guard !branch.is_empty() &&
    !branch.contains_char('\u{0}') &&
    branch.length() <= 200 else {
    raise @domain.BadRequest(message="invalid merge queue branch")
  }
  let items = pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let rows = tx.query_all(
        "SELECT q.id, m.number, m.title \{active_queue_entries} ORDER BY q.priority, q.id",
        params=[scope.id, branch],
      )
      [
        for row in rows => {
          let entry_id : Int64 = row.get_name("id")
          let group = tx.query_opt(
            "SELECT id, state, head_sha FROM merge_queue_group WHERE entry_id = ? AND state IN ('pending', 'checking')",
            params=[entry_id],
          )
          let (state, candidate_sha, run_numbers) = match group {
            Some(group) => {
              let runs = tx.query_all(
                "SELECT number FROM pipeline_current_run WHERE merge_group_id = ? ORDER BY number",
                params=[(group.get_name("id") : Int64)],
              )
              (
                group.get_name("state"),
                group.get_name("head_sha"),
                runs.map(run => run.get_name("number")),
              )
            }
            None => ("queued", "", [])
          }
          {
            id: entry_id,
            number: row.get_name("number"),
            title: row.get_name("title"),
            state,
            candidate_sha,
            run_numbers,
          }
        }
      ]
    })
  })
  @repository.require_repository_read(pool, actor, scope)
  items
}

///|
async fn remove_queue_entry(
  pool : @database.Database,
  mr : MergeRequest,
  entry : Int64,
  actor : @domain.UserId,
  reason : String,
  dequeued~ : Bool = false,
) -> Unit {
  pool.with_client(client => {
    client.with_transaction(tx => {
      withdraw_queue_entry(tx, mr, entry, actor, reason, dequeued~)
    })
  })
}

///|
async fn withdraw_queue_entry(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  entry : Int64,
  actor : @domain.UserId,
  reason : String,
  dequeued~ : Bool,
) -> Unit {
  if !dequeued {
    ignore(
      tx.execute(
        "UPDATE merge_queue_group SET state = 'failed', last_error = ? WHERE entry_id = ? AND state IN ('pending', 'checking')",
        params=[reason, entry],
      ),
    )
  }
  ignore(
    tx.execute(
      "UPDATE merge_queue_entry SET batch_base_sha = NULL, batch_group_id = NULL, batch_position = NULL, batch_last = 0 WHERE id = ?",
      params=[entry],
    ),
  )
  invalidate_queue_groups(tx, mr.repository_id, mr.target, from_entry=entry)
  let changed = tx.execute(
    "UPDATE merge_queue_entry SET active = 0 WHERE id = ? AND active = 1",
    params=[entry],
  )
  if changed == 1 {
    ignore(
      tx.execute(
        "UPDATE merge_job SET status = 'failed', result_sha = NULL, last_error = ?, updated_at = datetime('now') WHERE merge_request_id = ?",
        params=[reason, mr.id],
      ),
    )
    ignore(
      tx.execute(
        "UPDATE merge_request SET comparison_poll_after = 0, checks_poll_after = 0 WHERE id = ?",
        params=[mr.id],
      ),
    )
    merge_activity(
      tx,
      mr,
      Some(actor),
      if dequeued {
        "merge_dequeued"
      } else {
        "merge_failed"
      },
      body=reason,
    )
  }
}

///|
// Called with the repository write lock, as with enqueue and direct merge.
pub async fn dequeue_merge(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  number : Int64,
  entry : Int64,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  let mr = require_merge_request(pool, scope, number)
  guard actor.id == mr.author_id ||
    @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="only the author or a repository manager may remove this request",
    )
  }
  // Resolve an interrupted batch before acting on a stale browser/API entry.
  ignore(recover_queue_batch(pool, scope, git_dir, mr.target))
  let live = pool.with_client(client => {
    client.query_opt(
      "SELECT id FROM merge_queue_entry WHERE merge_request_id = ? AND id = ? AND active = 1",
      params=[mr.id, entry],
    )
    is Some(_)
  })
  guard live else {
    raise @domain.StaleVersion(
      message="the merge queue entry changed; reload the request",
    )
  }
  remove_queue_entry(
    pool,
    mr,
    entry,
    actor.id,
    "Removed from the merge queue.",
    dequeued=true,
  )
}

///|
async fn queue_execution_approved(
  reader : @database.DbReadSnapshot,
  team : Int64,
  mr : MergeRequest,
  source : String,
) -> Bool {
  reader.query_opt(
    "SELECT a.user_id FROM merge_execution_approval a JOIN \"user\" u ON u.id = a.user_id LEFT JOIN team_member tm ON tm.user_id = u.id AND tm.team_id = ? WHERE a.merge_request_id = ? AND a.generation = ? AND a.source_sha = ? AND u.status = 'active' AND (u.is_site_admin = 1 OR tm.role IN ('owner', 'admin')) LIMIT 1",
    params=[team, mr.id, mr.check_generation, source],
  )
  is Some(_)
}
