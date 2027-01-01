///|
pub async fn seed_event_webhook(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_webhook (repository_id, creator_id, url, secret, events)
    #|VALUES (1, 1, 'https://example.test/hook', 'secret', '[]');
    #|
    #|INSERT INTO issue (id, repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 1, 'Example');
    #|
    #|INSERT INTO issue_activity (issue_id, actor_id, kind, body)
    #|VALUES (1, 1, 'comment', 'Message');
    #|
    #|INSERT INTO merge_request (
    #|  id,
    #|  repository_id,
    #|  number,
    #|  author_id,
    #|  title,
    #|  source_branch,
    #|  target_branch,
    #|  range_activity_id
    #|)
    #|VALUES (1, 1, 2, 1, 'Change', 'source', 'master', 1);
    #|
    #|UPDATE merge_request SET head_sha=repeat('a',40),target_sha=repeat('b',40),merge_base_sha=repeat('c',40) WHERE id=1;
    #|
    #|INSERT INTO merge_activity (merge_request_id, actor_id, kind, version)
    #|VALUES (1, 1, 'edit', 1);
    #|
    #|INSERT INTO merge_review_request (merge_request_id, user_id, requested_by)
    #|VALUES (1, 2, 1);
    #|
    #|INSERT INTO repository_deploy_key (id, repository_id, title, public_key, fingerprint, creator_id)
    #|VALUES (1, 1, 'test', 'fixture', 'fixture', 1);
    #|
    #|INSERT INTO webhook_ref_intent (
    #|  repository_id,
    #|  actor_id,
    #|  deploy_key_id,
    #|  source_key,
    #|  reference,
    #|  old_sha,
    #|  new_sha,
    #|  state
    #|)
    #|VALUES
    #|  (
    #|    1,
    #|    1,
    #|    NULL,
    #|    'user',
    #|    'refs/heads/master',
    #|    repeat('0', 40),
    #|    repeat('a', 40),
    #|    'prepared'
    #|  ),
    #|  (
    #|    1,
    #|    NULL,
    #|    1,
    #|    'key',
    #|    'refs/heads/master',
    #|    repeat('a', 40),
    #|    repeat('b', 40),
    #|    'prepared'
    #|  );
    #|
    #|UPDATE webhook_ref_intent
    #|SET state = 'ready';
    #|
    #|INSERT INTO pipeline_run (
    #|  id,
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
    #|    1,
    #|    '.github/workflows/ci.yml',
    #|    'Build',
    #|    'master',
    #|    repeat('a', 40),
    #|    'refs/moonhub/pipelines/test',
    #|    3,
    #|    'source',
    #|    '{}'
    #|  );
    #|
    #|UPDATE pipeline_run
    #|SET status = 'completed',
    #|  conclusion = 'success'
    #|WHERE id = 1;
  client.batch_execute(sql)
}

///|
pub struct WebhookEventsRow {
  payload : String
  kind : String
}

///|
pub async fn webhook_events(
  client : @database.Database,
) -> Array[WebhookEventsRow] {
  let sql =
    // language = SQL
    #|SELECT kind, payload
    #|FROM webhook_event
    #|ORDER BY id
  client
  .query_all(sql)
  .map(row => { payload: row.get_name("payload"), kind: row.get_name("kind"), })
}

///|
pub async fn workflow_event_payload(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT payload_json
    #|FROM pipeline_workflow_event
    #|WHERE event_name = 'workflow_run'
  client.query_one(sql).get_name("payload_json")
}

///|
pub async fn queued_event_payload(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT payload_json
    #|FROM pipeline_workflow_event
    #|WHERE event_name = 'pull_request'
  client.query_one(sql).get_name("payload_json")
}

///|
pub async fn ready_ref_events(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_ref_event
    #|SET state = 'ready'
  client.execute(sql)
}

///|
pub async fn revoke_membership(
  client : @database.Database,
  actor_id : @ids.UserId,
  scope_team_id : Int64,
) -> Int32 {
  let org_sql =
    // language = SQL
    #|DELETE FROM organization_member om
    #|USING namespace n
    #|WHERE n.id = $2
    #|  AND om.organization_id = n.organization_id
    #|  AND om.user_id = $1
  let org_rows = client.execute(org_sql, params=[actor_id.0, scope_team_id])
  if org_rows > 0 {
    return org_rows
  }
  let collab_sql =
    // language = SQL
    #|DELETE FROM repository_collaborator rc
    #|USING repository r
    #|WHERE r.namespace_id = $2
    #|  AND rc.repository_id = r.id
    #|  AND rc.user_id = $1
  client.execute(collab_sql, params=[actor_id.0, scope_team_id])
}

///|
pub async fn restore_default_branch(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET default_branch = 'master'
    #|WHERE id = 1
  client.execute(sql)
}

///|
pub async fn reset_workflow_events(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_workflow_event
    #|SET state = 'pending', retry_after = 0
  client.execute(sql)
}

///|
pub async fn revert_workflow_event_schema(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE pipeline_workflow_event DROP CONSTRAINT pipeline_workflow_event_event_name_check;
    #|
    #|INSERT INTO pipeline_workflow_event (repository_id, actor_id, source_key, event_name, branch, payload_json)
    #|VALUES (1, 1, 'future', 'future_event', 'master', '{}');
  client.batch_execute(sql)
}

///|
pub struct WorkflowEventStateRow {
  state : String
  last_error : String
}

///|
pub async fn workflow_event_state(
  client : @database.Database,
) -> WorkflowEventStateRow {
  let sql =
    // language = SQL
    #|SELECT state, last_error
    #|FROM pipeline_workflow_event
    #|WHERE source_key = 'future'
  let row = client.query_one(sql)
  { state: row.get_name("state"), last_error: row.get_name("last_error"), }
}
