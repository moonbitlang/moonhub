///|
pub async fn enqueue_busy_repository(
  client : @database.Database,
  id : Int64,
  name : String,
  resource_id : Int64,
  path : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_file_garbage (repository_id, owner, name, kind, resource_id, path, next_attempt_at)
    #|VALUES
    #|  (
    #|    $1,
    #|    'alice',
    #|    $2,
    #|    'git',
    #|    $3,
    #|    $4,
    #|    to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 minute',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    )
    #|  )
  client.execute(sql, params=[id, name, resource_id, path])
}

///|
pub async fn seed_repository_garbage(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_file_garbage (repository_id, owner, name, kind, resource_id, path, next_attempt_at)
    #|VALUES
    #|  (
    #|    998,
    #|    'alice',
    #|    'gone',
    #|    'git',
    #|    998,
    #|    'alice/gone.git',
    #|    to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 minute',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    )
    #|  ),
    #|  (
    #|    999,
    #|    'alice',
    #|    'mirror',
    #|    'mirror',
    #|    999,
    #|    '.mirrors/999',
    #|    to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 minute',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    )
    #|  );
  client.batch_execute(sql)
}

///|
pub async fn repository_garbage_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_file_garbage
  client.query_all(sql).length()
}

///|
pub async fn retry_repository_cleanup(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_file_garbage
    #|SET
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE next_attempt_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  client.execute(sql)
}

///|
pub async fn outstanding_repository_cleanup(
  client : @database.Database,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_file_garbage
    #|WHERE repository_id = 998
  client.query_opt(sql) is Some(_)
}

///|
pub async fn failed_cleanup_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_file_garbage
    #|WHERE attempts <> 0
    #|  OR last_error <> ''
  client.query_all(sql).length()
}

///|
pub async fn defer_repository_cleanup(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_file_garbage
    #|SET
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  client.execute(sql)
}

///|
pub struct RepositoryCleanupFailureRow {
  attempts : Int64
  last_error : String
}

///|
pub async fn repository_cleanup_failure(
  client : @database.Database,
) -> RepositoryCleanupFailureRow {
  let sql =
    // language = SQL
    #|SELECT attempts, last_error
    #|FROM repository_file_garbage
  let row = client.query_one(sql)
  {
    attempts: row.get_name("attempts"),
    last_error: row.get_name("last_error"),
  }
}

///|
pub async fn seed_invalid_cleanup(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_file_garbage (repository_id, owner, name, kind, resource_id, path)
    #|VALUES (1, 'alice', 'demo', 'git', 1, 'alice/demo.git')
  client.execute(sql)
}

///|
pub async fn seed_cleanup_queue(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_file_garbage (repository_id, owner, name, kind, resource_id, path)
    #|VALUES
    #|  (8, 'alice', 'demo', 'git', 8, 'alice/demo.git'),
    #|  (9, 'alice', 'missing', 'git', 9, 'alice/missing.git'),
    #|  (10, 'alice', 'escape', 'git', 10, '../outside');
  client.batch_execute(sql)
}

///|
pub struct RemainingCleanupRow {
  path : String
  attempts : Int64
}

///|
pub async fn remaining_cleanup(
  client : @database.Database,
) -> Array[RemainingCleanupRow] {
  let sql =
    // language = SQL
    #|SELECT path, attempts
    #|FROM repository_file_garbage
  client
  .query_all(sql)
  .map(row => {
    path: row.get_name("path"),
    attempts: row.get_name("attempts"),
  })
}

///|
pub async fn seed_mirror(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_mirror (id, repository_id, creator_id, url, active, force_push, prune, status)
    #|VALUES (45, 1, 1, 'git@example.test:repo', FALSE, FALSE, FALSE, 'disabled')
  client.execute(sql)
}

///|
pub async fn seed_rebuilt_mirror(
  client : @database.Database,
  rebuilt_scope_id : @ids.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_mirror (id, repository_id, creator_id, url, active, force_push, prune, status)
    #|VALUES (46, $1, 1, 'git@example.test:repo', FALSE, FALSE, FALSE, 'disabled')
  client.execute(sql, params=[rebuilt_scope_id.0])
}

///|
pub async fn seed_mirror_cleanup(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_file_garbage (repository_id, owner, name, kind, resource_id, path)
    #|VALUES (1, 'alice', 'demo', 'mirror', 46, '.mirrors/46')
  client.execute(sql)
}

///|
let delete_repository_sql : String =
  // language = SQL
  #|DELETE FROM repository
  #|WHERE id = $1

///|
pub async fn delete_repository_in_transaction(
  client : @database.DbTransaction,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  client.execute(delete_repository_sql, params=[scope_id.0])
}

///|
let insert_repository_sql : String =
  // language = SQL
  #|INSERT INTO repository (namespace_id, name)
  #|VALUES (1, 'demo')

///|
pub async fn recreate_demo(client : @database.DbTransaction) -> Int32 {
  client.execute(insert_repository_sql)
}

///|
pub async fn mirror_attempt_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM mirror_attempt
  client.query_all(sql).length()
}

///|
pub async fn fail_mirror(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET status = 'failed'
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn set_job_stage_token(
  client : @database.Database,
  replacement : String,
  job_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET stage_token = $1
    #|WHERE repository_id = $2
  client.execute(sql, params=[replacement, job_id])
}

///|
pub async fn delete_repository(
  client : @database.Database,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  client.execute(delete_repository_sql, params=[scope_id.0])
}

///|
pub async fn expire_host_check(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE mirror_host_check
    #|SET
    #|  created_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-11 minutes',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  client.execute(sql)
}

///|
pub async fn configure_mirror_host(
  client : @database.Database,
  host_keys : String,
  active : Bool,
  status : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET host_keys = $1,
    #|  active = $2,
    #|  status = $3
    #|WHERE id = $4
  client.execute(sql, params=[host_keys, active, status, id])
}

///|
pub async fn retry_mirror(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  next_attempt_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 minute',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn start_mirror_sync(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  status = 'syncing',
    #|  lease = 'lost',
    #|  locked_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-3 hours',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  ),
    #|  attempts = 1
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn seed_mirror_attempt(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO mirror_attempt (mirror_id, generation, status)
    #|VALUES ($1, 1, 'syncing')
  client.execute(sql, params=[id])
}

///|
pub async fn mirror_key_exists(
  client : @database.Database,
  first : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT mirror_id
    #|FROM mirror_ssh_key
    #|WHERE mirror_id = $1
  client.query_opt(sql, params=[first]) is Some(_)
}

///|
pub async fn database_time(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS started
  client.query_one(sql).get_name("started")
}

///|
pub struct DeferredCleanupRow {
  attempts : Int64
  last_error : String
  deferred : Bool
}

///|
pub async fn deferred_cleanup(
  client : @database.Database,
  started : String,
) -> DeferredCleanupRow {
  let sql =
    // language = SQL
    #|SELECT
    #|  attempts,
    #|  last_error,
    #|  next_attempt_at >= to_char($1::text::timestamp + interval '1 second', 'YYYY-MM-DD HH24:MI:SS') AS deferred
    #|FROM repository_file_garbage
  let row = client.query_one(sql, params=[started])
  {
    attempts: row.get_name("attempts"),
    last_error: row.get_name("last_error"),
    deferred: row.get_name("deferred"),
  }
}

///|
pub async fn enable_push_pipeline(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET pipeline_push_enabled = TRUE
    #|WHERE namespace_id = 1
    #|  AND name = 'demo'
  client.execute(sql)
}

///|
pub struct RefEventsForSourceRow {
  actor_id : Int64
  new_sha : String
  state : String
}

///|
pub async fn ref_events_for_source(
  client : @database.Database,
  key : String,
) -> Array[RefEventsForSourceRow] {
  let sql =
    // language = SQL
    #|SELECT actor_id, new_sha, state
    #|FROM repository_ref_event
    #|WHERE source_key = $1
  client
  .query_all(sql, params=[key])
  .map(row => {
    actor_id: row.get_name("actor_id"),
    new_sha: row.get_name("new_sha"),
    state: row.get_name("state"),
  })
}

///|
pub async fn seed_tag_release(
  client : @database.Database,
  sha : String,
  actor_id : @ids.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_release (repository_id, tag, commit_sha, source_ref, title, draft, author_id)
    #|VALUES (1, 'v1', $1, 'refs/moonhub/releases/test', 'Version', FALSE, $2)
  client.execute(sql, params=[sha, actor_id.0])
}

///|
pub async fn comparison_intent_exists(
  client : @database.Database,
  key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM merge_comparison_ref_intent
    #|WHERE source_key = $1
  client.query_opt(sql, params=[key]) is Some(_)
}

///|
pub async fn hide_public_repository(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET ready = FALSE
    #|WHERE name = 'public'
  client.execute(sql)
}

///|
pub async fn make_public_repo_private(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET ready = TRUE,
    #|  visibility = 'private'
    #|WHERE name = 'public'
  client.execute(sql)
}

///|
pub async fn restore_public_visibility(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET visibility = 'public'
    #|WHERE name = 'public'
  client.execute(sql)
}

///|
pub async fn start_repository_job(
  client : @database.Database,
  job_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET status = 'running'
    #|WHERE repository_id = $1
  client.execute(sql, params=[job_id])
}

///|
pub async fn claim_repository_job(
  client : @database.Database,
  token : String,
  job_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET status = 'running',
    #|  stage_token = $1
    #|WHERE repository_id = $2
  client.execute(sql, params=[token, job_id])
}

///|
pub async fn set_bob_role(client : @database.Database, role : String) -> Int32 {
  guard role == "member" else {
    fail(
      "set_bob_role(\{role}) is not valid on personal namespace 1; use add_team_member/set_team_role on an organization",
    )
  }
  let sql =
    // language = SQL
    #|INSERT INTO repository_collaborator (repository_id, user_id, role)
    #|VALUES (1, 2, 'write')
    #|ON CONFLICT (repository_id, user_id) DO UPDATE
    #|SET role = 'write'
  client.execute(sql)
}

///|
pub async fn replace_demo(
  client : @database.Database,
  namespace_id~ : Int64 = 1L,
) -> Unit {
  let delete_sql =
    // language = SQL
    #|DELETE FROM repository
    #|WHERE id = 1
  let insert_sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|VALUES ($1, 'demo', 'private')
  ignore(client.execute(delete_sql))
  ignore(client.execute(insert_sql, params=[namespace_id]))
}

///|
pub async fn seed_blocking_run(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_run (
    #|  repository_id,
    #|  number,
    #|  requested_by_user_id,
    #|  workflow_path,
    #|  workflow_name,
    #|  source_branch,
    #|  commit_sha,
    #|  source_ref,
    #|  definition_version,
    #|  workflow_source,
    #|  definition_json
    #|)
    #|VALUES
    #|  (
    #|    1,
    #|    1,
    #|    1,
    #|    'ci.yml',
    #|    'CI',
    #|    'master',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'refs/moonhub/test',
    #|    10,
    #|    '',
    #|    '{}'
    #|  );
  client.batch_execute(sql)
}

///|
pub async fn advance_deletion_blocker(
  client : @database.Database,
  label : String,
) -> Unit {
  let update_pipeline_run_sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET status = 'completed',
    #|  conclusion = 'cancelled';
    #|
    #|INSERT INTO repository_mirror (repository_id, creator_id, url, active, force_push, prune, status)
    #|VALUES (1, 1, 'git@example.test:demo', TRUE, FALSE, FALSE, 'syncing');
  let update_repository_mirror_sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET status = 'succeeded';
    #|
    #|INSERT INTO repository_webhook (repository_id, creator_id, url, secret, events)
    #|VALUES (1, 1, 'https://example.test/hook', 'secret', '[]');
    #|
    #|INSERT INTO webhook_event (repository_id, event_key, kind, payload)
    #|VALUES (1, 'test', 'ping', '{}');
    #|
    #|INSERT INTO webhook_delivery (webhook_id, event_id, status)
    #|VALUES (
    #|  1,
    #|  (
    #|    SELECT id
    #|    FROM webhook_event
    #|    WHERE event_key = 'test'
    #|  ),
    #|  'sending'
    #|);
  let update_webhook_delivery_sql =
    // language = SQL
    #|UPDATE webhook_delivery
    #|SET status = 'succeeded';
  client.batch_execute(
    match label {
      "Actions" => update_pipeline_run_sql
      "mirror" => update_repository_mirror_sql
      "webhook" => update_webhook_delivery_sql
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn seed_repository_resources(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job (id, run_id, job_key, ordinal, status, conclusion)
    #|VALUES (1, 1, 'build', 0, 'completed', 'cancelled');
    #|
    #|INSERT INTO pipeline_job_attempt (id, job_id, number, status, conclusion, finished_at)
    #|VALUES
    #|  (
    #|    1,
    #|    1,
    #|    1,
    #|    'completed',
    #|    'cancelled',
    #|    to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  );
    #|
    #|INSERT INTO pipeline_artifact (
    #|  id,
    #|  repository_id,
    #|  run_id,
    #|  attempt_id,
    #|  name,
    #|  storage_key,
    #|  state,
    #|  created_ms,
    #|  expires_ms,
    #|  kind
    #|)
    #|VALUES
    #|  (1, 1, 1, 1, 'artifact', 'artifact-key', 'ready', 1, 999999, 'artifact'),
    #|  (2, 1, 1, 1, 'cache', 'cache-key', 'ready', 1, 999999, 'cache');
    #|
    #|INSERT INTO pipeline_cache (
    #|  artifact_id,
    #|  repository_id,
    #|  scope,
    #|  key,
    #|  version,
    #|  state,
    #|  created_ms,
    #|  last_access_ms
    #|)
    #|VALUES (2, 1, 'refs/heads/master', 'cache', 'v1', 'ready', 1, 1);
    #|
    #|INSERT INTO repository_release (id, repository_id, tag, commit_sha, source_ref, title, author_id)
    #|VALUES
    #|  (
    #|    1,
    #|    1,
    #|    'v1',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'refs/moonhub/releases/1',
    #|    'Version 1',
    #|    1
    #|  );
    #|
    #|INSERT INTO release_asset (
    #|  release_id,
    #|  name,
    #|  media_type,
    #|  state,
    #|  commit_sha,
    #|  storage_key,
    #|  location,
    #|  expires_ms
    #|)
    #|VALUES
    #|  (
    #|    1,
    #|    'app.zip',
    #|    'application/zip',
    #|    'ready',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'release-key',
    #|    'legacy-fs',
    #|    999999
    #|  );
  client.batch_execute(sql)
}

///|
pub async fn repository_child_count(
  client : @database.Database,
  table : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    $|FROM \{table}
  guard [
    "pipeline_run", "pipeline_job", "pipeline_job_attempt", "pipeline_artifact",
    "pipeline_cache", "repository_release", "release_asset", "repository_mirror",
    "repository_webhook", "webhook_event", "webhook_delivery", "issue", "merge_request",
    "branch_rule", "attachment",
  ].contains(table) else {
    fail("unknown fixture table")
  }
  client.query_all(sql).length()
}

///|
pub async fn pipeline_garbage_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_blob_garbage
  client.query_all(sql).length()
}

///|
pub async fn seed_transfer_resources(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO issue (repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 'Moved issue');
    #|
    #|INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch)
    #|VALUES (1, 1, 1, 'Moved PR', 'feature', 'master');
    #|
    #|INSERT INTO repository_release (repository_id, tag, commit_sha, source_ref, title, author_id)
    #|VALUES (1, 'v1', 'test-sha', 'refs/tags/v1', 'Moved release', 1);
    #|
    #|INSERT INTO pipeline_run (
    #|  repository_id,
    #|  number,
    #|  requested_by_user_id,
    #|  workflow_path,
    #|  workflow_name,
    #|  source_branch,
    #|  commit_sha,
    #|  source_ref,
    #|  definition_version,
    #|  workflow_source,
    #|  definition_json,
    #|  status,
    #|  conclusion
    #|)
    #|VALUES
    #|  (
    #|    1,
    #|    1,
    #|    1,
    #|    'ci.yml',
    #|    'CI',
    #|    'master',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'refs/moonhub/test',
    #|    1,
    #|    '',
    #|    '{}',
    #|    'completed',
    #|    'success'
    #|  );
  client.batch_execute(sql)
}

///|
pub struct TransferredRepositoryRow {
  repository_id : Int64
}

///|
pub async fn transferred_repository(
  client : @database.Database,
  table : String,
) -> TransferredRepositoryRow {
  let sql =
    // language = SQL
    #|SELECT repository_id
    $|FROM \{table}
  guard ["issue", "merge_request", "repository_release", "pipeline_run"].contains(
    table,
  ) else {
    fail("unknown fixture table")
  }
  let row = client.query_one(sql)
  { repository_id: row.get_name("repository_id"), }
}

///|
pub struct TransferAuditRow {
  actor_id : Int64
  detail : String
}

///|
pub async fn transfer_audit(client : @database.Database) -> TransferAuditRow {
  let sql =
    // language = SQL
    #|SELECT actor_id, detail
    #|FROM repository_audit
    #|WHERE repository_id = 1
    #|  AND kind = 'repository_transferred'
  let row = client.query_one(sql)
  { actor_id: row.get_name("actor_id"), detail: row.get_name("detail"), }
}

///|
pub async fn transfer_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_transfer
  client.query_all(sql).length()
}

///|
pub async fn seed_active_merge(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch,
    #|                           head_sha, target_sha, merge_base_sha)
    #|VALUES (1, 1, 1, 'Queued PR', 'feature', 'master', repeat('a', 40), repeat('b', 40), repeat('b', 40));
    #|
    #|INSERT INTO merge_job (merge_request_id, actor_id)
    #|VALUES (1, 1);
  client.batch_execute(sql)
}

///|
pub async fn replace_merge_with_team(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM merge_job;
    #|
    #|INSERT INTO repository (namespace_id, name, ready)
    #|VALUES (3, 'demo', FALSE);
  client.batch_execute(sql)
}

///|
pub async fn replace_transfer_target(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM repository
    #|WHERE namespace_id = 3;
    #|
    #|INSERT INTO repository_file_garbage (repository_id, owner, name, kind, resource_id, path)
    #|VALUES (9, 'workshop', 'demo', 'git', 9, 'workshop/demo.git');
  client.batch_execute(sql)
}

///|
pub async fn clear_repository_garbage(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM repository_file_garbage
  client.batch_execute(sql)
}

///|
pub async fn reject_transfer(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE repository ADD CONSTRAINT "injected transfer failure" CHECK (false) NOT VALID
  client.batch_execute(sql)
}

///|
pub async fn repository_audit_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_audit
  client.query_all(sql).length()
}

///|
pub struct BranchRuleAuditRow {
  actor_id : @ids.UserId
  kind : String
}

///|
pub async fn branch_rule_audit(
  client : @database.Database,
  scope_id : @ids.RepositoryId,
) -> Array[BranchRuleAuditRow] {
  let sql =
    // language = SQL
    #|SELECT actor_id, kind
    #|FROM repository_audit
    #|WHERE repository_id = $1
    #|  AND kind IN ('branch_protected', 'branch_unprotected')
    #|ORDER BY id
  client
  .query_all(sql, params=[scope_id.0])
  .map(row => {
    actor_id: @ids.Id::new(row.get_name("actor_id")),
    kind: row.get_name("kind"),
  })
}

///|
pub async fn grant_token_membership(
  client : @database.Database,
  admin_id : @ids.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_collaborator (repository_id, user_id, role)
    #|VALUES (1, $1, 'write')
    #|ON CONFLICT (repository_id, user_id) DO UPDATE SET role = 'write'
  client.execute(sql, params=[admin_id.0])
}

///|
pub async fn ref_event_total(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM repository_ref_event
  client.query_one(sql).get_name("n")
}

///|
pub async fn seed_successful_mirror_attempt(
  client : @database.Database,
  mirror_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO mirror_attempt (mirror_id, generation, status, completed_at)
    #|VALUES
    #|  (
    #|    $1,
    #|    1,
    #|    'succeeded',
    #|    to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  )
  client.execute(sql, params=[mirror_id])
}

///|
pub async fn check_generation(
  client : @database.Database,
  initial_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT check_generation
    #|FROM merge_request
    #|WHERE id = $1
  client.query_one(sql, params=[initial_id]).get_name("check_generation")
}

///|
pub async fn start_repository_jobs(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET status = 'running'
  client.execute(sql)
}

///|
pub async fn fail_running_jobs(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET status = 'failed'
    #|WHERE status = 'pending'
  client.execute(sql)
}

///|
pub async fn seed_named_repository(
  client : @database.Database,
  name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name)
    #|VALUES (1, $1)
  client.execute(sql, params=[name])
}

///|
pub async fn repository_secret_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_secret
  client.query_all(sql).length()
}

///|
pub async fn secret_audit_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_audit
    #|WHERE kind = 'secret_saved'
  client.query_all(sql).length()
}

///|
pub async fn fail_import_job(
  client : @database.Database,
  error : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET status = 'failed',
    #|  last_error = $1
  client.execute(sql, params=[error])
}

///|
pub async fn make_repository_public(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET visibility = 'public'
    #|WHERE id = 1
  client.execute(sql)
}

///|
pub async fn make_repository_private(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET visibility = 'private'
    #|WHERE id = 1
  client.execute(sql)
}

///|
pub async fn reserved_team_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM namespace
    #|WHERE name_key IN ('api', 'twirp', 'assets', '-')
  client.query_one(sql).get_name("n")
}

///|
pub async fn repository_job_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM repository_job
  client.query_one(sql).get_name("n")
}

///|
pub async fn seed_browser_repository_entry(
  client : @database.Database,
  repo_owner : String,
  repo_name : String,
) -> Unit {
  let check_ns_sql =
    // language = SQL
    #|SELECT id FROM namespace WHERE name_key = $1
  let insert_org_sql =
    // language = SQL
    #|WITH org AS (
    #|  INSERT INTO organization (name_key, display_name)
    #|  VALUES ($1, $2)
    #|  RETURNING id
    #|)
    #|INSERT INTO namespace (name_key, kind, organization_id)
    #|SELECT $1, 'organization', id FROM org
  let insert_public_repository_sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|SELECT id, $1, 'public'
    #|FROM namespace
    #|WHERE name_key = $2
  if client.query_opt(check_ns_sql, params=[repo_owner]) is None {
    let _ = client.execute(insert_org_sql, params=[repo_owner, repo_owner])
  }
  let _ = client.execute(insert_public_repository_sql, params=[
    repo_name, repo_owner,
  ])
}

///|
pub struct BrowserInvitationMailRow {
  id : Int64
}

///|
pub async fn browser_invitation_mail(
  client : @database.Database,
) -> BrowserInvitationMailRow {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM email_outbox
    #|WHERE to_email = 'invited-admin@example.com'
    #|ORDER BY id DESC
    #|LIMIT 1
  let row = client.query_one(sql)
  { id: row.get_name("id"), }
}

///|
pub async fn set_bob_address(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET email = 'bob@example.com'
    #|WHERE id = 2
  client.execute(sql)
}

///|
pub async fn seed_repository_issues(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO issue (repository_id, number, author_id, title, status)
    #|SELECT 1, n, 1, 'Fixture issue ' || n, CASE WHEN n = 53 THEN 'closed' ELSE 'open' END
    #|FROM generate_series(1, 53) AS n;
    #|
    #|INSERT INTO merge_request (
    #|  repository_id,
    #|  number,
    #|  author_id,
    #|  title,
    #|  source_branch,
    #|  target_branch,
    #|  draft,
    #|  status
    #|)
    #|SELECT
    #|  1,
    #|  n,
    #|  1,
    #|  'Fixture PR ' || n,
    #|  'feature-' || n,
    #|  'master',
    #|  (n = 53), CASE n
    #|    WHEN 54 THEN 'closed'
    #|    WHEN 55 THEN 'merged'
    #|    ELSE 'open'
    #|  END
    #|FROM generate_series(1, 55) AS n;
    #|
    #|INSERT INTO issue (repository_id, number, author_id, title)
    #|VALUES (2, 1, 1, 'Other repository issue');
    #|
    #|INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch)
    #|VALUES (2, 1, 1, 'Other repository PR', 'feature', 'master');
  client.batch_execute(sql)
}

///|
pub async fn fail_run(
  client : @database.Database,
  first_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET status = 'completed',
    #|  conclusion = 'failure'
    #|WHERE id = $1
  client.execute(sql, params=[first_id.0])
}

///|
pub async fn seed_commit_run(
  client : @database.Database,
  number : Int64,
  latest_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_run (
    #|  repository_id,
    #|  number,
    #|  requested_by_user_id,
    #|  workflow_path,
    #|  workflow_name,
    #|  source_branch,
    #|  commit_sha,
    #|  source_ref,
    #|  definition_version,
    #|  workflow_source,
    #|  definition_json
    #|)
    #|SELECT
    #|  repository_id,
    #|  $1,
    #|  requested_by_user_id,
    #|  '.github/workflows/lint.yml',
    #|  'Lint <nightly>',
    #|  source_branch,
    #|  commit_sha,
    #|  source_ref || '-lint',
    #|  definition_version,
    #|  workflow_source,
    #|  definition_json
    #|FROM pipeline_run
    #|WHERE id = $2
  client.execute(sql, params=[number, latest_id.0])
}

///|
pub async fn publish_demo(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET visibility = 'public'
    #|WHERE name = 'demo'
  client.execute(sql)
}

///|
pub async fn seed_deleted_repository_data(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO issue (repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 'Deleted issue');
    #|
    #|INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch)
    #|VALUES (1, 1, 1, 'Deleted pull request', 'feature', 'master');
    #|
    #|INSERT INTO branch_rule (repository_id, branch)
    #|VALUES (1, 'master');
    #|
    #|INSERT INTO attachment (id, repository_id, uploader_id, filename, media_type, byte_size, sha256)
    #|VALUES
    #|  (
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    1,
    #|    1,
    #|    'test.txt',
    #|    'application/octet-stream',
    #|    3,
    #|    'digest'
    #|  );
  client.batch_execute(sql)
}

///|
pub async fn seed_busy_mirror(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_mirror (repository_id, creator_id, url, active, force_push, prune, status)
    #|VALUES (1, 1, 'git@example.test:repo', TRUE, FALSE, FALSE, 'syncing');
  client.batch_execute(sql)
}

///|
pub async fn grant_demo_access(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO organization_member (organization_id, user_id, role)
    #|VALUES (3, 2, 'member');
    #|
    #|INSERT INTO issue (repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 'Transferred issue');
  client.batch_execute(sql)
}

///|
pub async fn make_demo_private(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET visibility = 'private'
    #|WHERE name = 'demo'
  client.execute(sql)
}

///|
pub async fn trust_mirror_host(
  client : @database.Database,
  host_keys : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET host_keys = $1,
    #|  active = TRUE,
    #|  status = 'pending'
  client.execute(sql, params=[host_keys])
}

///|
pub async fn finish_mirror_sync(
  client : @database.Database,
  mirror_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  status = 'succeeded',
    #|  last_success_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
  client.execute(sql, params=[mirror_id])
}

///|
pub async fn mark_pending_unready(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET ready = FALSE
    #|WHERE name = 'pending'
  client.execute(sql)
}

///|
pub async fn delete_unregistered_repository(
  client : @database.Database,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository
    #|WHERE name = 'unregistered'
  client.execute(sql)
}

///|
pub async fn seed_org_repositories(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|VALUES (3, 'org-public', 'public'),
    #|  (3, 'org-private', 'private')
  client.execute(sql)
}

///|
pub async fn move_repository_to_workshop(
  client : @database.Database,
  repository_id~ : Int64 = 1L,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET namespace_id = 3
    #|WHERE id = $1
  ignore(client.execute(sql, params=[repository_id]))
}

///|
pub async fn seed_workshop_team_and_secret_bindings(
  client : @database.Database,
  repository_id : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|WITH t AS (
    #|  INSERT INTO team (organization_id, slug, display_name)
    #|  VALUES (3, 'core', 'Core')
    #|  RETURNING id
    #|)
    #|INSERT INTO team_repository (organization_id, team_id, repository_id, role)
    #|SELECT 3, id, $1, 'write' FROM t;
  let secret_sql =
    // language = SQL
    #|INSERT INTO organization_secret (organization_id, name, value, visibility)
    #|VALUES (3, 'SELECTED_SECRET', 'enc', 'selected');
  let allow_sql =
    // language = SQL
    #|INSERT INTO organization_secret_repository (organization_id, secret_name, repository_id)
    #|VALUES (3, 'SELECTED_SECRET', $1);
  let collab_sql =
    // language = SQL
    #|INSERT INTO repository_collaborator (repository_id, user_id, role)
    #|VALUES ($1, 2, 'write')
    #|ON CONFLICT (repository_id, user_id) DO NOTHING;
  ignore(client.execute(sql, params=[repository_id]))
  ignore(client.execute(secret_sql))
  ignore(client.execute(allow_sql, params=[repository_id]))
  ignore(client.execute(collab_sql, params=[repository_id]))
}

///|
pub async fn repository_org_binding_counts(
  client : @database.Database,
  repository_id : Int64,
) -> (Int64, Int64, Int64) {
  let sql =
    // language = SQL
    #|SELECT
    #|  (SELECT COUNT(*) FROM team_repository WHERE repository_id = $1) AS teams,
    #|  (SELECT COUNT(*) FROM organization_secret_repository WHERE repository_id = $1) AS secrets,
    #|  (SELECT COUNT(*) FROM repository_collaborator WHERE repository_id = $1) AS collabs
  let row = client.query_one(sql, params=[repository_id])
  (row.get_name("teams"), row.get_name("secrets"), row.get_name("collabs"))
}

///|
pub async fn make_second_repo_private(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET visibility = 'private'
    #|WHERE id = 2
  client.execute(sql)
}

///|
pub async fn mark_legacy_import(
  client : @database.Database,
  external_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET source_kind = 'legacy'
    #|WHERE repository_id = $1
  client.execute(sql, params=[external_id])
}

///|
pub async fn seed_browser_user(
  client : @database.Database,
  key : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO "user" (name_key, display_name, password_hash)
    #|VALUES ('ssh_browser', 'Browser', $1)
  client.execute(sql, params=[key])
}

///|
pub async fn seed_browser_team(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|WITH u AS (
    #|  INSERT INTO "user" (name_key, display_name, password_hash)
    #|  VALUES ('alice', 'Alice', 'test')
    #|  RETURNING id
    #|)
    #|INSERT INTO namespace (name_key, kind, user_id)
    #|SELECT 'alice', 'user', id FROM u
  client.execute(sql)
}

///|
pub async fn seed_browser_repository(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|SELECT id, 'demo', 'private'
    #|FROM namespace
    #|WHERE name_key = 'alice'
  client.execute(sql)
}

///|
pub async fn publish_repositories(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET visibility = 'public'
  client.execute(sql)
}

///|
pub async fn delete_repositories(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository
  client.execute(sql)
}

///|
// Give every class of consumer distinct SHAs, then detach the check so none
// of its inputs are also authorized by the live comparison.
pub async fn archive_read_matrix(
  client : @database.Database,
) -> Array[(String, Bool)] {
  let seed =
    // language = SQL
    #|INSERT INTO merge_request(repository_id,number,author_id,title,source_branch,target_branch,
    #| head_sha,target_sha,merge_base_sha,range_activity_id)
    #|VALUES(1,1,1,'Archive','topic','master',repeat('1',40),repeat('2',40),repeat('3',40),1);
    #|INSERT INTO merge_check(merge_request_id,generation,workflow_path) VALUES(1,1,'test');
    #|UPDATE merge_check SET candidate_sha=repeat('4',40);
    #|INSERT INTO pipeline_run(repository_id, number, requested_by_user_id, workflow_path, workflow_name,
    #| source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json,merge_check_id)
    #|VALUES (1,1,1,'test','test','topic',repeat('5',40),'refs/runs/1',10,'build','{}',1);
    #|UPDATE merge_request SET head_sha=repeat('6',40),target_sha=repeat('7',40),merge_base_sha=repeat('8',40);
    #|INSERT INTO merge_activity(merge_request_id,actor_id,kind,version,head_sha,merge_tree_sha)
    #|VALUES (1,1,'updated',1,repeat('9',40),repeat('a',40)),(1,1,'comment',1,repeat('b',40),NULL);
    #|UPDATE merge_discussion SET anchor=json_build_object('head_sha',repeat('c',40),'base_sha',repeat('d',40),'commit_sha','10'||repeat('a',38))::text,
    #| display_anchor=json_build_object('head_sha',repeat('e',40))::text;
    #|INSERT INTO merge_review(merge_request_id,user_id,commit_sha,merge_base_sha,target_branch,decision)
    #|VALUES(1,1,repeat('f',40),repeat('0',40),'master','commented');
    #|ALTER TABLE merge_legacy_range DISABLE TRIGGER seal_merge_ranges;
    #|INSERT INTO merge_legacy_range(merge_request_id,version,source_sha,target_sha,target_branch,base_sha,merge_tree,block_reason)
    #|VALUES(1,99,'11'||repeat('b',38),'12'||repeat('c',38),'master','13'||repeat('d',38),'14'||repeat('e',38),'');
    #|ALTER TABLE merge_legacy_range ENABLE TRIGGER seal_merge_ranges;
  let expected =
    // language = SQL
    #|SELECT sha, EXISTS(SELECT FROM merge_archive_consumer a
    #| WHERE a.repository_id=1 AND a.readable AND a.sha=s.sha) OR
    #| EXISTS(SELECT FROM merge_request m WHERE m.repository_id=1
    #| AND s.sha IN (m.head_sha,m.merge_base_sha,m.target_sha)) AS readable
    #|FROM (
    #|  SELECT repeat(to_hex(i),40) AS sha FROM generate_series(0,15) i
    #|  UNION ALL VALUES
    #|    ('10'||repeat('a',38)),
    #|    ('11'||repeat('b',38)),
    #|    ('12'||repeat('c',38)),
    #|    ('13'||repeat('d',38)),
    #|    ('14'||repeat('e',38))
    #|) s
  client.batch_execute(seed)
  client
  .query_all(expected)
  .map(row => (row.get_name("sha"), row.get_name("readable")))
}
