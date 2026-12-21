///|
pub async fn reject_issue_closure(client : @database.Database) -> Unit {
  client.batch_execute(
    "ALTER TABLE issue_activity ADD CONSTRAINT reject_issue_close CHECK (kind <> 'close')",
  )
}

///|
pub async fn allow_issue_closure(client : @database.Database) -> Unit {
  client.batch_execute(
    "ALTER TABLE issue_activity DROP CONSTRAINT reject_issue_close",
  )
}

///|
pub async fn grant_team_membership(
  client : @database.Database,
  scope_team_id : Int64,
  admin_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO team_member(team_id, user_id, role) VALUES ($1, $2, 'member')",
    params=[scope_team_id, admin_id.0],
  )
}

///|
pub async fn linked_issue_id(
  client : @database.Database,
  mr_id : Int64,
) -> Int64 {
  client
  .query_one("SELECT issue_id FROM merge_request WHERE id = $1", params=[mr_id])
  .get_name("issue_id")
}

///|
pub async fn seed_issue_attachment(
  client : @database.Database,
  id : String,
) -> Int32 {
  client.execute(
    "INSERT INTO attachment(id,repository_id,uploader_id,filename,media_type,byte_size,sha256,ready) VALUES($1,1,1,'image.png','image/png',42,'digest',1)",
    params=[id],
  )
}

///|
pub async fn reject_attachment_link(
  client : @database.Database,
  rejected : String,
) -> Unit {
  client.batch_execute(
    "ALTER TABLE attachment_reference ADD CONSTRAINT reject_link CHECK (attachment_id <> '\{rejected}')",
  )
}

///|
pub struct IssueAttachmentIdsRow {
  attachment_id : String
}

///|
pub async fn issue_attachment_ids(
  client : @database.Database,
  before_id : @ids.IssueId,
) -> IssueAttachmentIdsRow {
  let row = client.query_one(
    "SELECT attachment_id FROM attachment_reference WHERE issue_id=$1",
    params=[before_id.0],
  )
  { attachment_id: row.get_name("attachment_id"), }
}

///|
pub async fn comment_body(
  client : @database.Database,
  comment_id : Int64,
) -> String {
  client
  .query_one("SELECT body FROM merge_activity WHERE id = $1", params=[
    comment_id,
  ])
  .get_name("body")
}

///|
pub async fn comment_audit_count(client : @database.Database) -> Int64 {
  client
  .query_one(
    "SELECT COUNT(*) AS count FROM repository_audit WHERE kind = 'mr_comment_deleted'",
  )
  .get_name("count")
}

///|
pub async fn remove_alice_membership(client : @database.Database) -> Int32 {
  client.execute("DELETE FROM team_member WHERE team_id = 1 AND user_id = 1")
}

///|
pub async fn restore_alice_membership(client : @database.Database) -> Int32 {
  client.execute(
    "INSERT INTO team_member (team_id, user_id, role) VALUES (1, 1, 'owner')",
  )
}

///|
pub async fn mark_merge_running(
  client : @database.Database,
  result : String,
  mr_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_job SET status = 'running', result_sha = $1 WHERE merge_request_id = $2",
    params=[result, mr_id],
  )
}

///|
pub async fn merge_activity_count(
  client : @database.Database,
  mr_id : Int64,
) -> Int64 {
  client
  .query_one(
    "SELECT COUNT(*) AS count FROM merge_activity WHERE merge_request_id = $1 AND kind = 'merged'",
    params=[mr_id],
  )
  .get_name("count")
}

///|
pub async fn remove_team_member(
  client : @database.Database,
  scope_team_id : Int64,
  alice_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "DELETE FROM team_member WHERE team_id = $1 AND user_id = $2",
    params=[scope_team_id, alice_id.0],
  )
}

///|
pub async fn seed_versioned_merge(
  client : @database.Database,
  sha : String,
) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO merge_request(id, repository_id, number, author_id, title, source_branch, target_branch, current_version, merged_sha) VALUES
      #|(1,1,1,1,'source','one','main',1,NULL),
      #|(2,1,2,1,'historical','two','main',2,NULL),
      $|(3,1,3,1,'both','three','main',1,'\{sha}'),
      $|(4,1,4,1,'merged','four','main',1,'\{sha}'),
      $|(5,2,5,1,'another repository','five','main',1,'\{sha}');
      #|INSERT INTO merge_revision(merge_request_id, version, source_sha, target_sha, base_sha) VALUES
      $|(1,1,'\{sha}','t','b'), (2,1,'\{sha}','t','b'), (2,2,'other','t','b'),
      $|(3,1,'\{sha}','t','b'), (4,1,'other','t','b'), (5,1,'\{sha}','t','b');
    ),
  )
}

///|
pub async fn reset_merge_version(client : @database.Database) -> Unit {
  client.batch_execute("UPDATE merge_request SET current_version=1 WHERE id=2")
}

///|
pub struct MergeActivityRowsRow {
  actor_id : Int64
  version : Int64
  body : String
}

///|
pub async fn merge_activity_rows(
  client : @database.Database,
  mr_id : Int64,
) -> MergeActivityRowsRow {
  let row = client.query_one(
    "SELECT * FROM merge_activity WHERE merge_request_id = $1 AND kind = 'retargeted'",
    params=[mr_id],
  )
  {
    actor_id: row.get_name("actor_id"),
    version: row.get_name("version"),
    body: row.get_name("body"),
  }
}

///|
pub async fn review_event_count(client : @database.Database) -> Bool {
  client.query_opt(
    "SELECT id FROM collaboration_event WHERE kind = 'retargeted' AND version = 2",
  )
  is Some(_)
}

///|
pub async fn remove_bob_membership(client : @database.Database) -> Int32 {
  client.execute("DELETE FROM team_member WHERE team_id = 1 AND user_id = 2")
}

///|
pub async fn reject_notifications(client : @database.Database) -> Unit {
  client.batch_execute(
    "ALTER TABLE collaboration_notification ADD CONSTRAINT reject_notifications CHECK (false) NOT VALID",
  )
}

///|
pub async fn seed_merge_check(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO merge_check(merge_request_id, version, generation, workflow_path) VALUES ($1, 1, 1, '.github/workflows/check.yml')",
    params=[mr_id],
  )
}

///|
pub async fn fail_merge_checks(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE merge_check SET state = 'completed', conclusion = 'failure'",
  )
}

///|
pub async fn time_out_merge_checks(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE merge_check SET state = 'completed', conclusion = 'timed_out'",
  )
}

///|
pub async fn viewed_file_count(client : @database.Database) -> Int64 {
  client.query_one("SELECT COUNT(*) AS n FROM merge_viewed_file").get_name("n")
}

///|
pub async fn publish_repository(
  client : @database.Database,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  client.execute("UPDATE repository SET visibility='public' WHERE id=$1", params=[
    scope_id.0,
  ])
}

///|
pub async fn delete_merge_request(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  client.execute("DELETE FROM merge_request WHERE id=$1", params=[mr_id])
}

///|
pub async fn fail_workflow_check(
  client : @database.Database,
  mr_id : Int64,
  workflow_path : String,
) -> Int32 {
  client.execute(
    "UPDATE merge_check SET state = 'completed', conclusion = 'failure' WHERE merge_request_id = $1 AND workflow_path = $2",
    params=[mr_id, workflow_path],
  )
}

///|
pub async fn succeed_workflow_checks(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_check SET state = 'completed', conclusion = 'success' WHERE merge_request_id = $1",
    params=[mr_id],
  )
}

///|
pub async fn poll_all_checks(client : @database.Database) -> Int32 {
  client.execute("UPDATE merge_request SET checks_poll_after = 0")
}

///|
pub struct WorkflowEventStatusRow {
  workflow_event : String
  workflow_event_pending : Bool
}

///|
pub async fn workflow_event_status(
  client : @database.Database,
  reopened_id : Int64,
) -> WorkflowEventStatusRow {
  let row = client.query_one(
    "SELECT workflow_event, workflow_event_pending FROM merge_request WHERE id = $1",
    params=[reopened_id],
  )
  {
    workflow_event: row.get_name("workflow_event"),
    workflow_event_pending: row.get_name("workflow_event_pending"),
  }
}

///|
pub async fn execution_approval_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT * FROM merge_execution_approval").length()
}

///|
pub async fn linked_attachment_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT attachment_id FROM attachment_reference").length()
}

///|
pub async fn issue_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT id FROM issue").length()
}

///|
pub async fn seed_failed_merge(
  client : @database.DbTransaction,
  mr_id : Int64,
  actor_id : @ids.UserId,
  version : Int64,
  error : String,
) -> Int32 {
  client.execute(
    "INSERT INTO merge_job (merge_request_id, actor_id, version, status, last_error) VALUES ($1, $2, $3, 'failed', $4)",
    params=[mr_id, actor_id.0, version, error],
  )
}

///|
pub async fn block_revision(
  client : @database.DbTransaction,
  reason : String,
  mr_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_revision SET block_reason = $1 WHERE merge_request_id = $2",
    params=[reason, mr_id],
  )
}

///|
pub async fn seed_error_activity(
  client : @database.DbTransaction,
  mr_id : Int64,
  actor_id : @ids.UserId,
  body : String,
  version : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO merge_activity (merge_request_id, actor_id, kind, body, version) VALUES ($1, $2, 'merge_failed', $3, $4)",
    params=[mr_id, actor_id.0, body, version],
  )
}

///|
pub async fn reject_issue_write(client : @database.Database) -> Int32 {
  client.execute(
    "ALTER TABLE issue ADD CONSTRAINT \"private-secret-database-path\" CHECK (false) NOT VALID",
  )
}

///|
pub async fn succeed_first_run(client : @database.Database) -> Int32 {
  client.execute("UPDATE pipeline_run SET conclusion='success' WHERE number=1")
}

///|
pub async fn seed_job_environment(
  client : @database.Database,
  environment_json : String,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_job_environment(job_id,environment_json) SELECT id,$1 FROM pipeline_job WHERE job_key='build'",
    params=[environment_json],
  )
}

///|
pub async fn seed_provider_environment(
  client : @database.Database,
  provider_id : Int64,
  name : String,
  environment_json : String,
  default_image : Bool,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default) VALUES($1,$2,$3,'[]',$4)",
    params=[provider_id, name, environment_json, default_image],
  )
}

///|
pub async fn seed_merge_comment(
  client : @database.Database,
  mr_id : Int64,
  actor_id : @ids.UserId,
  body : String,
) -> Int32 {
  client.execute(
    "INSERT INTO merge_activity(merge_request_id, actor_id, version, kind, body) VALUES ($1, $2, 1, 'comment', $3)",
    params=[mr_id, actor_id.0, body],
  )
}

///|
pub async fn poll_comparison(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_request SET comparison_poll_after = 0 WHERE id = $1",
    params=[mr_id],
  )
}

///|
pub async fn seed_anchor_comment(
  client : @database.Database,
  mr_id : Int64,
  actor_id : @ids.UserId,
  body : String,
) -> Int64 {
  client
  .query_one(
    "INSERT INTO merge_activity(merge_request_id, actor_id, kind, body, version) VALUES ($1, $2, 'comment', $3, 1) RETURNING id",
    params=[mr_id, actor_id.0, body],
  )
  .get_name("id")
}

///|
pub async fn change_discussion_anchor(
  client : @database.Database,
  anchor : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_discussion SET anchor = jsonb_set($1::text::jsonb, '{new_path}', to_jsonb('missing.txt'::text))::text WHERE id = $2",
    params=[anchor, id],
  )
}
