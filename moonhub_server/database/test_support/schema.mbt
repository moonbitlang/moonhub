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

///|
pub async fn revert_step_timing_schema(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "ALTER TABLE pipeline_step DROP COLUMN started_at_ms; ALTER TABLE pipeline_step DROP COLUMN finished_at_ms; ALTER TABLE pipeline_job_attempt DROP COLUMN finished_at_ms; ALTER TABLE pipeline_run DROP COLUMN finished_at_ms; DROP TABLE delegated_access_token;",
  )
}

///|
pub async fn set_schema_68(client : @database.DbClient) -> Unit {
  client.batch_execute("UPDATE moonhub_schema SET version = 68")
}

///|
pub async fn schema_version(client : @database.DbClient) -> Int64 {
  client.query_one("SELECT version FROM moonhub_schema").get_name("version")
}

///|
pub struct LastUsedTablesRow {
  name : String
}

///|
pub async fn last_used_tables(
  client : @database.DbClient,
) -> Array[LastUsedTablesRow] {
  client
  .query_all(
    (
      #|SELECT table_name::text AS name FROM information_schema.columns
      #|WHERE table_schema=current_schema() AND column_name='last_used_at'
      #|AND table_name IN ('access_token','ssh_key','repository_deploy_key')
      #|ORDER BY table_name
    ),
  )
  .map(row => { name: row.get_name("name"), })
}

///|
pub async fn revert_token_usage_schema(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "ALTER TABLE access_token ADD COLUMN last_used_at TEXT; UPDATE moonhub_schema SET version=76",
  )
}

///|
pub async fn seed_legacy_token_usage(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "UPDATE access_token SET last_used_at='2026-09-01'; SELECT setval(pg_get_serial_sequence('access_token','id'),40)",
  )
}
