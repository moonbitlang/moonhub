///|
pub async fn assert_foreign_keys_valid(pool : @database.Database) -> Unit {
  pool.with_client(client => assert_true(foreign_keys_valid(client)))
}

///|
let unvalidated_foreign_keys : String = "SELECT conname::text FROM pg_constraint WHERE contype='f' AND connamespace=current_schema()::regnamespace AND NOT convalidated"

///|
pub async fn revert_pipeline_scheduling_schema(
  client : @database.DbClient,
) -> Unit {
  client.batch_execute(
    (
      #|DROP VIEW IF EXISTS pipeline_current_run CASCADE;
      #|DROP TABLE pipeline_schedule_retry, pipeline_reconciliation;
      #|ALTER TABLE pipeline_schedule_config DROP COLUMN rule_snapshot, DROP COLUMN scan_revision, DROP COLUMN last_scan_ms;
    ),
  )
}

///|
pub async fn revert_merge_queue_schema(client : @database.DbClient) -> Unit {
  revert_pipeline_scheduling_schema(client)
  let sql =
    #|ALTER TABLE access_token ADD COLUMN last_used_at TEXT;
    #|DROP INDEX pipeline_run_merge_group_unique;
    #|ALTER TABLE pipeline_run DROP COLUMN merge_group_id;
    #|DROP TABLE merge_queue_group;
    #|DROP TABLE merge_queue_entry;
    #|ALTER TABLE branch_rule DROP COLUMN merge_queue;
    #|ALTER TABLE branch_rule DROP COLUMN queue_build_concurrency;
    #|ALTER TABLE branch_rule DROP COLUMN queue_timeout_minutes;
    #|ALTER TABLE branch_rule DROP COLUMN queue_merge_method;
    #|ALTER TABLE branch_rule DROP COLUMN queue_minimum_batch;
    #|ALTER TABLE branch_rule DROP COLUMN queue_maximum_batch;
    #|ALTER TABLE branch_rule DROP COLUMN queue_batch_wait_minutes;
    #|ALTER TABLE branch_rule DROP COLUMN queue_only_passing;
  client.batch_execute(sql)
}

///|
// Migration fixtures start on the current schema. Remove later migration data
// before setting an older version so migrations can be replayed.
pub async fn revert_mirror_branch_schema(client : @database.DbClient) -> Unit {
  client.batch_execute("ALTER TABLE access_token DROP COLUMN permission_set")
  client.batch_execute(
    "DROP INDEX IF EXISTS merge_request_merged_sha; DROP INDEX IF EXISTS merge_revision_source_sha; DROP INDEX IF EXISTS pipeline_run_commit_workflow",
  )
  revert_merge_queue_schema(client)
  client.batch_execute("ALTER TABLE repository_mirror DROP COLUMN branch")
}

///|
pub async fn foreign_keys_valid(client : @database.DbClient) -> Bool {
  client.query_all(unvalidated_foreign_keys).is_empty()
}
