///|
pub async fn enqueue_busy_repository(
  client : @database.DbClient,
  id : Int64,
  value_2 : String,
  id_3 : Int64,
  value_4 : String,
) -> Int32 {
  client.execute(
    "INSERT INTO repository_file_garbage(repository_id,owner,name,kind,resource_id,path,next_attempt_at) VALUES(?,'alice',?,'git',?,?,datetime('now','-1 minute'))",
    params=[id, value_2, id_3, value_4],
  )
}

///|
pub async fn seed_repository_garbage(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "INSERT INTO repository_file_garbage(repository_id,owner,name,kind,resource_id,path,next_attempt_at) VALUES(998,'alice','gone','git',998,'alice/gone.git',datetime('now','-1 minute')),(999,'alice','mirror','mirror',999,'.mirrors/999',datetime('now','-1 minute'));",
  )
}

///|
pub async fn repository_garbage_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT id FROM repository_file_garbage").length()
}

///|
pub async fn retry_repository_cleanup(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE repository_file_garbage SET next_attempt_at=datetime('now') WHERE next_attempt_at>datetime('now')",
  )
}

///|
pub async fn outstanding_repository_cleanup(
  client : @database.DbClient,
) -> Bool {
  client.query_opt(
    "SELECT id FROM repository_file_garbage WHERE repository_id=998",
  )
  is Some(_)
}

///|
pub async fn failed_cleanup_count(client : @database.DbClient) -> Int32 {
  client
  .query_all(
    "SELECT id FROM repository_file_garbage WHERE attempts<>0 OR last_error<>''",
  )
  .length()
}

///|
pub async fn defer_repository_cleanup(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE repository_file_garbage SET next_attempt_at=datetime('now')",
  )
}

///|
pub struct RepositoryCleanupFailureRow {
  attempts : Int64
  last_error : String
}

///|
pub async fn repository_cleanup_failure(
  client : @database.DbClient,
) -> RepositoryCleanupFailureRow {
  let row = client.query_one(
    "SELECT attempts,last_error FROM repository_file_garbage",
  )
  {
    attempts: row.get_name("attempts"),
    last_error: row.get_name("last_error"),
  }
}

///|
pub async fn seed_invalid_cleanup(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO repository_file_garbage(repository_id,owner,name,kind,resource_id,path) VALUES(1,'alice','demo','git',1,'alice/demo.git')",
  )
}

///|
pub async fn seed_cleanup_queue(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "INSERT INTO repository_file_garbage(repository_id,owner,name,kind,resource_id,path) VALUES(8,'alice','demo','git',8,'alice/demo.git'),(9,'alice','missing','git',9,'alice/missing.git'),(10,'alice','escape','git',10,'../outside');",
  )
}

///|
pub struct RemainingCleanupRow {
  path : String
  attempts : Int64
}

///|
pub async fn remaining_cleanup(
  client : @database.DbClient,
) -> Array[RemainingCleanupRow] {
  client
  .query_all("SELECT path,attempts FROM repository_file_garbage")
  .map(row => {
    path: row.get_name("path"),
    attempts: row.get_name("attempts"),
  })
}

///|
pub async fn seed_mirror(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO repository_mirror(id,repository_id,creator_id,url,active,force_push,prune,status) VALUES(45,1,1,'git@example.test:repo',0,0,0,'disabled')",
  )
}

///|
pub async fn seed_rebuilt_mirror(
  client : @database.DbClient,
  rebuilt_scope_id : @ids.RepositoryId,
) -> Int32 {
  client.execute(
    "INSERT INTO repository_mirror(id,repository_id,creator_id,url,active,force_push,prune,status) VALUES(46,?,1,'git@example.test:repo',0,0,0,'disabled')",
    params=[rebuilt_scope_id],
  )
}

///|
pub async fn seed_mirror_cleanup(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO repository_file_garbage(repository_id,owner,name,kind,resource_id,path) VALUES(1,'alice','demo','mirror',46,'.mirrors/46')",
  )
}

///|
pub async fn delete_repository_in_transaction(
  client : @database.DbTransaction,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  client.execute("DELETE FROM repository WHERE id=?", params=[scope_id])
}

///|
pub async fn recreate_demo(client : @database.DbTransaction) -> Int32 {
  client.execute("INSERT INTO repository(team_id,name) VALUES(1,'demo')")
}

///|
pub async fn mirror_attempt_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM mirror_attempt").length()
}

///|
pub async fn fail_mirror(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute("UPDATE repository_mirror SET status='failed' WHERE id=?", params=[
    id,
  ])
}

///|
pub async fn set_job_stage_token(
  client : @database.DbClient,
  replacement : String,
  job_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_job SET stage_token=? WHERE repository_id=?",
    params=[replacement, job_id],
  )
}

///|
pub async fn delete_repository(
  client : @database.DbClient,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  client.execute("DELETE FROM repository WHERE id=?", params=[scope_id])
}

///|
pub async fn expire_host_check(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE mirror_host_check SET created_at=datetime('now','-11 minutes')",
  )
}

///|
pub async fn configure_mirror_host(
  client : @database.DbClient,
  host_keys : String,
  active : Bool,
  value_3 : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_mirror SET host_keys=?,active=?,status=? WHERE id=?",
    params=[host_keys, active, value_3, id],
  )
}

///|
pub async fn retry_mirror(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "UPDATE repository_mirror SET next_attempt_at=datetime('now','-1 minute') WHERE id=?",
    params=[id],
  )
}

///|
pub async fn start_mirror_sync(
  client : @database.DbClient,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_mirror SET status='syncing',lease='lost',locked_at=datetime('now','-3 hours'),attempts=1 WHERE id=?",
    params=[id],
  )
}

///|
pub async fn seed_mirror_attempt(
  client : @database.DbClient,
  id : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO mirror_attempt(mirror_id,generation,status) VALUES(?,1,'syncing')",
    params=[id],
  )
}

///|
pub async fn mirror_key_exists(
  client : @database.DbClient,
  first : Int64,
) -> Bool {
  client.query_opt("SELECT mirror_id FROM mirror_ssh_key WHERE mirror_id=?", params=[
    first,
  ])
  is Some(_)
}

///|
pub async fn database_time(client : @database.DbClient) -> String {
  client.query_one("SELECT datetime('now') AS started").get_name("started")
}

///|
pub struct DeferredCleanupRow {
  attempts : Int64
  last_error : String
  deferred : Bool
}

///|
pub async fn deferred_cleanup(
  client : @database.DbClient,
  started : String,
) -> DeferredCleanupRow {
  let row = client.query_one(
    "SELECT attempts,last_error,next_attempt_at>=datetime(?,'+1 second') AS deferred FROM repository_file_garbage",
    params=[started],
  )
  {
    attempts: row.get_name("attempts"),
    last_error: row.get_name("last_error"),
    deferred: row.get_name("deferred"),
  }
}

///|
pub async fn enable_push_pipeline(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE repository SET pipeline_push_enabled = 1 WHERE team_id = 1 AND name = 'demo'",
  )
}

///|
pub async fn set_alice_role(
  client : @database.DbClient,
  role : String,
) -> Int32 {
  client.execute(
    "UPDATE team_member SET role = ? WHERE team_id = 1 AND user_id = 1",
    params=[role],
  )
}

///|
pub struct RefEventsForSourceRow {
  actor_id : Int64
  new_sha : String
  state : String
}

///|
pub async fn ref_events_for_source(
  client : @database.DbClient,
  key : String,
) -> Array[RefEventsForSourceRow] {
  client
  .query_all(
    "SELECT actor_id, new_sha, state FROM repository_ref_event WHERE source_key = ?",
    params=[key],
  )
  .map(row => {
    actor_id: row.get_name("actor_id"),
    new_sha: row.get_name("new_sha"),
    state: row.get_name("state"),
  })
}

///|
pub async fn seed_tag_release(
  client : @database.DbClient,
  sha : String,
  actor_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO repository_release(repository_id,tag,commit_sha,source_ref,title,draft,author_id) VALUES(1,'v1',?,'refs/moonhub/releases/test','Version',0,?)",
    params=[sha, actor_id],
  )
}

///|
pub async fn comparison_intent_exists(
  client : @database.DbClient,
  key : String,
) -> Bool {
  client.query_opt(
    "SELECT 1 FROM merge_comparison_ref_intent WHERE source_key=?",
    params=[key],
  )
  is Some(_)
}

///|
pub async fn hide_public_repository(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET ready = 0 WHERE name = 'public'")
}

///|
pub async fn make_public_repo_private(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE repository SET ready = 1, visibility = 'private' WHERE name = 'public'",
  )
}

///|
pub async fn restore_public_visibility(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE repository SET visibility = 'public' WHERE name = 'public'",
  )
}

///|
pub async fn disable_bob(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE \"user\" SET status = 'disabled' WHERE id = 2")
}

///|
pub async fn start_repository_job(
  client : @database.DbClient,
  job_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_job SET status = 'running' WHERE repository_id = ?",
    params=[job_id],
  )
}

///|
pub async fn claim_repository_job(
  client : @database.DbClient,
  token : String,
  job_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_job SET status = 'running', stage_token = ? WHERE repository_id = ?",
    params=[token, job_id],
  )
}

///|
pub async fn set_bob_role(client : @database.DbClient, role : String) -> Int32 {
  client.execute(
    "INSERT INTO team_member(team_id,user_id,role) VALUES(1,2,?) ON CONFLICT(team_id,user_id) DO UPDATE SET role=excluded.role",
    params=[role],
  )
}

///|
pub async fn demote_alice(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE team_member SET role='member' WHERE team_id=1 AND user_id=1",
  )
}

///|
pub async fn replace_demo(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "DELETE FROM repository WHERE id=1; INSERT INTO repository(team_id,name,visibility) VALUES(1,'demo','private');",
  )
}

///|
pub async fn promote_alice(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE team_member SET role='owner' WHERE team_id=1 AND user_id=1",
  )
}

///|
pub async fn seed_blocking_run(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json) VALUES(1,1,1,'ci.yml','CI','master','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','refs/moonhub/test',10,'','{}');",
  )
}

///|
pub async fn advance_deletion_blocker(
  client : @database.DbClient,
  label : String,
) -> Unit {
  client.batch_execute(
    match label {
      "Actions" =>
        "UPDATE pipeline_run SET status='completed',conclusion='cancelled'; INSERT INTO repository_mirror(repository_id,creator_id,url,active,force_push,prune,status) VALUES(1,1,'git@example.test:demo',1,0,0,'syncing');"
      "mirror" =>
        "UPDATE repository_mirror SET status='succeeded'; INSERT INTO repository_webhook(repository_id,creator_id,url,secret,events) VALUES(1,1,'https://example.test/hook','secret','[]'); INSERT INTO webhook_event(repository_id,event_key,kind,payload) VALUES(1,'test','ping','{}'); INSERT INTO webhook_delivery(webhook_id,event_id,status) VALUES(1,(SELECT id FROM webhook_event WHERE event_key='test'),'sending');"
      "webhook" => "UPDATE webhook_delivery SET status='succeeded';"
      _ => fail("unknown fixture")
    },
  )
}

///|
pub async fn seed_repository_resources(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO pipeline_job(id,run_id,job_key,ordinal,status,conclusion) VALUES(1,1,'build',0,'completed','cancelled');
      #|INSERT INTO pipeline_job_attempt(id,job_id,number,status,conclusion,finished_at) VALUES(1,1,1,'completed','cancelled',datetime('now'));
      #|INSERT INTO pipeline_artifact(id,repository_id,run_id,attempt_id,name,storage_key,state,created_ms,expires_ms,kind) VALUES(1,1,1,1,'artifact','artifact-key','ready',1,999999,'artifact'),(2,1,1,1,'cache','cache-key','ready',1,999999,'cache');
      #|INSERT INTO pipeline_cache(artifact_id,repository_id,scope,key,version,state,created_ms,last_access_ms) VALUES(2,1,'refs/heads/master','cache','v1','ready',1,1);
      #|INSERT INTO repository_release(id,repository_id,tag,commit_sha,source_ref,title,author_id) VALUES(1,1,'v1','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','refs/moonhub/releases/1','Version 1',1);
      #|INSERT INTO release_asset(release_id,name,media_type,state,commit_sha,storage_key,location,expires_ms) VALUES(1,'app.zip','application/zip','ready','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','release-key','legacy-fs',999999);
    ),
  )
}

///|
pub async fn repository_child_count(
  client : @database.DbClient,
  table : String,
) -> Int32 {
  guard [
    "pipeline_run", "pipeline_job", "pipeline_job_attempt", "pipeline_artifact",
    "pipeline_cache", "repository_release", "release_asset", "repository_mirror",
    "repository_webhook", "webhook_event", "webhook_delivery", "issue", "merge_request",
    "branch_rule", "attachment",
  ].contains(table) else {
    fail("unknown fixture table")
  }
  client.query_all("SELECT * FROM \{table}").length()
}

///|
pub async fn pipeline_garbage_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM pipeline_blob_garbage").length()
}

///|
pub async fn seed_transfer_resources(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO issue(repository_id,number,author_id,title) VALUES(1,1,1,'Moved issue');
      #|INSERT INTO merge_request(repository_id,number,author_id,title,source_branch,target_branch) VALUES(1,1,1,'Moved PR','feature','master');
      #|INSERT INTO repository_release(repository_id,tag,commit_sha,source_ref,title,author_id) VALUES(1,'v1','test-sha','refs/tags/v1','Moved release',1);
      #|INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json,status,conclusion) VALUES(1,1,1,'ci.yml','CI','master','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','refs/moonhub/test',1,'','{}','completed','success');
    ),
  )
}

///|
pub struct TransferredRepositoryRow {
  repository_id : Int64
}

///|
pub async fn transferred_repository(
  client : @database.DbClient,
  table : String,
) -> TransferredRepositoryRow {
  guard ["issue", "merge_request", "repository_release", "pipeline_run"].contains(
    table,
  ) else {
    fail("unknown fixture table")
  }
  let row = client.query_one("SELECT repository_id FROM \{table}")
  { repository_id: row.get_name("repository_id"), }
}

///|
pub struct TransferAuditRow {
  actor_id : Int64
  detail : String
}

///|
pub async fn transfer_audit(client : @database.DbClient) -> TransferAuditRow {
  let row = client.query_one(
    "SELECT actor_id,detail FROM repository_audit WHERE repository_id=1 AND kind='repository_transferred'",
  )
  { actor_id: row.get_name("actor_id"), detail: row.get_name("detail"), }
}

///|
pub async fn transfer_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM repository_transfer").length()
}

///|
pub async fn seed_active_merge(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "INSERT INTO merge_request(repository_id,number,author_id,title,source_branch,target_branch) VALUES(1,1,1,'Queued PR','feature','master'); INSERT INTO merge_job(merge_request_id,actor_id,version) VALUES(1,1,1);",
  )
}

///|
pub async fn replace_merge_with_team(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "DELETE FROM merge_job; INSERT INTO repository(team_id,name,ready) VALUES(3,'demo',0);",
  )
}

///|
pub async fn replace_transfer_target(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "DELETE FROM repository WHERE team_id=3; INSERT INTO repository_file_garbage(repository_id,owner,name,kind,resource_id,path) VALUES(9,'workshop','demo','git',9,'workshop/demo.git');",
  )
}

///|
pub async fn clear_repository_garbage(client : @database.DbClient) -> Unit {
  client.batch_execute("DELETE FROM repository_file_garbage")
}

///|
pub async fn demote_workshop_owner(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "UPDATE team_member SET role='member' WHERE team_id=3 AND user_id=1",
  )
}

///|
pub async fn reject_transfer(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "ALTER TABLE repository ADD CONSTRAINT \"injected transfer failure\" CHECK (false) NOT VALID",
  )
}

///|
pub async fn repository_audit_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM repository_audit").length()
}

///|
pub struct BranchRuleAuditRow {
  actor_id : @ids.UserId
  kind : String
}

///|
pub async fn branch_rule_audit(
  client : @database.DbClient,
  scope_id : @ids.RepositoryId,
) -> Array[BranchRuleAuditRow] {
  client
  .query_all(
    "SELECT actor_id,kind FROM repository_audit WHERE repository_id=? AND kind IN ('branch_protected','branch_unprotected') ORDER BY id",
    params=[scope_id],
  )
  .map(row => {
    actor_id: row.get_name("actor_id"),
    kind: row.get_name("kind"),
  })
}

///|
pub async fn grant_token_membership(
  client : @database.DbClient,
  admin_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO team_member(team_id,user_id,role) VALUES (1,?,'member')",
    params=[admin_id],
  )
}

///|
pub async fn ref_event_total(client : @database.DbClient) -> Int64 {
  client.query_one("SELECT count(*) n FROM repository_ref_event").get_name("n")
}

///|
pub async fn seed_successful_mirror_attempt(
  client : @database.DbClient,
  mirror_id : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO mirror_attempt(mirror_id,generation,status,completed_at) VALUES(?,1,'succeeded',datetime('now'))",
    params=[mirror_id],
  )
}

///|
pub async fn check_generation(
  client : @database.DbClient,
  initial_id : Int64,
) -> Int64 {
  client
  .query_one("SELECT check_generation FROM merge_request WHERE id = ?", params=[
    initial_id,
  ])
  .get_name("check_generation")
}

///|
pub async fn start_repository_jobs(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository_job SET status = 'running'")
}

///|
pub async fn fail_running_jobs(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE repository_job SET status = 'failed' WHERE status = 'pending'",
  )
}

///|
pub async fn seed_named_repository(
  client : @database.DbClient,
  name : String,
) -> Int32 {
  client.execute("INSERT INTO repository (team_id, name) VALUES (1, ?)", params=[
    name,
  ])
}

///|
pub async fn repository_secret_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM repository_secret").length()
}

///|
pub async fn secret_audit_count(client : @database.DbClient) -> Int32 {
  client
  .query_all("SELECT * FROM repository_audit WHERE kind='secret_saved'")
  .length()
}

///|
pub async fn fail_import_job(
  client : @database.DbClient,
  error : String,
) -> Int32 {
  client.execute(
    "UPDATE repository_job SET status = 'failed', last_error = ?",
    params=[error],
  )
}

///|
pub async fn make_repository_public(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET visibility='public' WHERE id=1")
}

///|
pub async fn make_repository_private(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET visibility='private' WHERE id=1")
}

///|
pub async fn reserved_team_count(client : @database.DbClient) -> Int64 {
  client
  .query_one(
    "SELECT count(*) n FROM team WHERE name_key IN ('api','twirp','assets','-')",
  )
  .get_name("n")
}

///|
pub async fn repository_job_count(client : @database.DbClient) -> Int64 {
  client.query_one("SELECT count(*) n FROM repository_job").get_name("n")
}

///|
pub async fn seed_browser_repository_entry(
  client : @database.DbClient,
  repo_owner : String,
  repo_name : String,
) -> Unit {
  let _ = client.execute(
    "INSERT INTO team (name_key, display_name, kind) VALUES (?, ?, 'org') ON CONFLICT DO NOTHING",
    params=[repo_owner, repo_owner],
  )
  let _ = client.execute(
    "INSERT INTO repository (team_id, name, visibility) SELECT id, ?, 'public' FROM team WHERE name_key=?",
    params=[repo_name, repo_owner],
  )
}

///|
pub struct BrowserInvitationMailRow {
  id : Int64
}

///|
pub async fn browser_invitation_mail(
  client : @database.DbClient,
) -> BrowserInvitationMailRow {
  let row = client.query_one(
    (
      #|SELECT id
      #|FROM email_outbox
      #|WHERE to_email = 'invited-admin@example.com'
      #|ORDER BY id DESC
      #|LIMIT 1
    ),
  )
  { id: row.get_name("id"), }
}

///|
pub async fn set_bob_address(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE \"user\" SET email = 'bob@example.com' WHERE id = 2")
}

///|
pub async fn seed_repository_issues(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO issue (repository_id, number, author_id, title, status)
      #|SELECT 1, n, 1, 'Fixture issue ' || n, CASE WHEN n = 53 THEN 'closed' ELSE 'open' END FROM generate_series(1, 53) AS n;
      #|INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch, draft, status)
      #|SELECT 1, n, 1, 'Fixture PR ' || n, 'feature-' || n, 'master', (n = 53)::integer,
      #|  CASE n WHEN 54 THEN 'closed' WHEN 55 THEN 'merged' ELSE 'open' END FROM generate_series(1, 55) AS n;
      #|INSERT INTO issue (repository_id, number, author_id, title) VALUES (2, 1, 1, 'Other repository issue');
      #|INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch)
      #|VALUES (2, 1, 1, 'Other repository PR', 'feature', 'master');
    ),
  )
}

///|
pub async fn fail_run(
  client : @database.DbClient,
  first_id : @ids.RunId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_run SET status='completed', conclusion='failure' WHERE id=?",
    params=[first_id],
  )
}

///|
pub async fn seed_commit_run(
  client : @database.DbClient,
  number : Int64,
  latest_id : @ids.RunId,
) -> Int32 {
  client.execute(
    (
      #|INSERT INTO pipeline_run (repository_id, number, requested_by_user_id, workflow_path, workflow_name, source_branch, commit_sha, source_ref, definition_version, workflow_source, definition_json)
      #|SELECT repository_id, ?, requested_by_user_id, '.github/workflows/lint.yml', 'Lint <nightly>', source_branch, commit_sha, source_ref || '-lint', definition_version, workflow_source, definition_json
      #|FROM pipeline_run WHERE id=?
    ),
    params=[number, latest_id],
  )
}

///|
pub async fn publish_demo(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET visibility='public' WHERE name='demo'")
}

///|
pub async fn promote_bob(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE team_member SET role='admin' WHERE team_id=1 AND user_id=2",
  )
}

///|
pub async fn demote_bob(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE team_member SET role='member' WHERE team_id=1 AND user_id=2",
  )
}

///|
pub async fn seed_deleted_repository_data(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "INSERT INTO issue(repository_id,number,author_id,title) VALUES(1,1,1,'Deleted issue'); INSERT INTO merge_request(repository_id,number,author_id,title,source_branch,target_branch) VALUES(1,1,1,'Deleted pull request','feature','master'); INSERT INTO branch_rule(repository_id,branch) VALUES(1,'master'); INSERT INTO attachment(id,repository_id,uploader_id,filename,media_type,byte_size,sha256) VALUES('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',1,1,'test.txt','application/octet-stream',3,'digest');",
  )
}

///|
pub async fn seed_busy_mirror(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "INSERT INTO repository_mirror(repository_id,creator_id,url,active,force_push,prune,status) VALUES(1,1,'git@example.test:repo',1,0,0,'syncing');",
  )
}

///|
pub async fn grant_demo_access(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "INSERT INTO team_member(team_id,user_id,role) VALUES(3,2,'member'); INSERT INTO issue(repository_id,number,author_id,title) VALUES(1,1,1,'Transferred issue');",
  )
}

///|
pub async fn make_demo_private(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET visibility='private' WHERE name='demo'")
}

///|
pub async fn trust_mirror_host(
  client : @database.DbClient,
  host_keys : String,
) -> Int32 {
  client.execute(
    "UPDATE repository_mirror SET host_keys=?,active=1,status='pending'",
    params=[host_keys],
  )
}

///|
pub async fn finish_mirror_sync(
  client : @database.DbClient,
  mirror_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_mirror SET status='succeeded',last_success_at=datetime('now') WHERE id=?",
    params=[mirror_id],
  )
}

///|
pub async fn mark_pending_unready(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET ready = 0 WHERE name = 'pending'")
}

///|
pub async fn delete_unregistered_repository(
  client : @database.DbClient,
) -> Int32 {
  client.execute("DELETE FROM repository WHERE name = 'unregistered'")
}

///|
pub async fn seed_org_repositories(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO repository (team_id, name, visibility) VALUES (3, 'org-public', 'public'), (3, 'org-private', 'private')",
  )
}

///|
pub async fn make_second_repo_private(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET visibility = 'private' WHERE id = 2")
}

///|
pub async fn mark_legacy_import(
  client : @database.DbClient,
  external_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_job SET source_kind = 'legacy' WHERE repository_id = ?",
    params=[external_id],
  )
}

///|
pub async fn seed_browser_user(
  client : @database.DbClient,
  key : String,
) -> Int32 {
  client.execute(
    "INSERT INTO \"user\" (name_key, display_name, password_hash) VALUES ('ssh_browser', 'Browser', ?)",
    params=[key],
  )
}

///|
pub async fn seed_browser_team(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO team (name_key, display_name, kind) VALUES ('alice', 'Alice', 'personal')",
  )
}

///|
pub async fn seed_browser_repository(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO repository (team_id, name, visibility) SELECT id, 'demo', 'private' FROM team WHERE name_key = 'alice'",
  )
}

///|
pub async fn publish_repositories(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET visibility = 'public'")
}

///|
pub async fn delete_repositories(client : @database.DbClient) -> Int32 {
  client.execute("DELETE FROM repository")
}
