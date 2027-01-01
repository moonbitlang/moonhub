///|
pub async fn seed_legacy_pr_link(
  pool : @database.Database,
  base : String,
  first : String,
  latest : String,
) -> Unit {
  let sql =
    // language = SQL
    #|WITH request AS (
    #|  INSERT INTO merge_request
    #|    (repository_id, number, author_id, title, source_branch, target_branch, current_version)
    #|  VALUES (1, 42, 1, 'Historical', 'topic', 'master', 2) RETURNING id
    #|)
    #|INSERT INTO merge_revision
    #|  (merge_request_id, version, source_sha, target_sha, base_sha, target_branch)
    #|SELECT id, 1, $2::text, $1::text, $1::text, 'old-target' FROM request
    #|UNION ALL SELECT id, 2, $3::text, $1::text, $1::text, 'master' FROM request
  ignore(pool.execute(sql, params=[base, first, latest]))
}

///|
pub async fn seed_legacy_queue_approval(
  pool : @database.Database,
  base : String,
  head : String,
) -> Unit {
  let sql =
    // language = SQL
    #|WITH rule AS (
    #|  INSERT INTO branch_rule (repository_id, branch, required_approvals, merge_queue)
    #|  VALUES (1, 'master', 0, TRUE)
    #|), push AS (
    #|  INSERT INTO repository_ref_event
    #|    (repository_id, actor_id, source_key, reference, old_sha, new_sha, state)
    #|  VALUES (1, 1, 'legacy-push', 'refs/heads/topic', $1, $2, 'processed')
    #|), unstarted AS (
    #|  INSERT INTO merge_check (merge_request_id, version, generation, workflow_path,
    #|    requested_by_user_id, state, automatic)
    #|  SELECT id, 2, check_generation, '.github/workflows/legacy.yml', 1, 'pending', TRUE
    #|  FROM merge_request WHERE repository_id=1 AND number=42
    #|)
    #|INSERT INTO merge_execution_approval (merge_request_id, generation, source_sha, user_id)
    #|SELECT id, check_generation, $2, 1 FROM merge_request WHERE repository_id=1 AND number=42
  seed_legacy_pr_link(pool, base, head, head)
  ignore(pool.execute(sql, params=[base, head]))
}

///|
pub async fn seed_other_target_approval(
  pool : @database.Database,
  merge_id : Int64,
  user : @ids.UserId,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO merge_execution_approval (merge_request_id, generation, source_sha, user_id, target_branch)
    #|SELECT id, check_generation, head_sha, $2, 'old-target' FROM merge_request WHERE id=$1
  ignore(pool.execute(sql, params=[merge_id, user.0]))
}

///|
pub async fn execution_approval_targets(
  pool : @database.Database,
) -> Array[String?] {
  let sql =
    // language = SQL
    #|SELECT target_branch FROM merge_execution_approval ORDER BY user_id
  pool.query_all(sql).map(row => row.get_name("target_branch"))
}

///|
pub async fn reject_issue_closure(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE issue_activity ADD CONSTRAINT reject_issue_close CHECK (kind <> 'close')
  client.batch_execute(sql)
}

///|
pub async fn allow_issue_closure(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE issue_activity DROP CONSTRAINT reject_issue_close
  client.batch_execute(sql)
}

///|
pub async fn grant_team_membership(
  client : @database.Database,
  scope_team_id : Int64,
  admin_id : @ids.UserId,
) -> Int32 {
  let org_sql =
    // language = SQL
    #|INSERT INTO organization_member (organization_id, user_id, role)
    #|SELECT organization_id, $2, 'member'
    #|FROM namespace
    #|WHERE id = $1
    #|  AND kind = 'organization'
    #|ON CONFLICT (organization_id, user_id) DO NOTHING
  let org_rows = client.execute(org_sql, params=[scope_team_id, admin_id.0])
  if org_rows > 0 {
    return org_rows
  }
  let collab_sql =
    // language = SQL
    #|INSERT INTO repository_collaborator (repository_id, user_id, role)
    #|SELECT r.id, $2, 'write'
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE n.id = $1
    #|  AND n.kind = 'user'
    #|ON CONFLICT (repository_id, user_id) DO UPDATE SET role = 'write'
  client.execute(collab_sql, params=[scope_team_id, admin_id.0])
}

///|
pub async fn linked_issue_id(
  client : @database.Database,
  mr_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT issue_id
    #|FROM merge_request
    #|WHERE id = $1
  client.query_one(sql, params=[mr_id]).get_name("issue_id")
}

///|
pub async fn seed_issue_attachment(
  client : @database.Database,
  id : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO attachment (
    #|  id,
    #|  repository_id,
    #|  uploader_id,
    #|  filename,
    #|  media_type,
    #|  byte_size,
    #|  sha256,
    #|  ready
    #|)
    #|VALUES ($1, 1, 1, 'image.png', 'image/png', 42, 'digest', 1)
  client.execute(sql, params=[id])
}

///|
pub async fn reject_attachment_link(
  client : @database.Database,
  rejected : String,
) -> Unit {
  let sql =
    // language = SQL
    $|ALTER TABLE attachment_reference ADD CONSTRAINT reject_link CHECK (attachment_id <> '\{rejected}')
  client.batch_execute(sql)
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
  let sql =
    // language = SQL
    #|SELECT attachment_id
    #|FROM attachment_reference
    #|WHERE issue_id = $1
  let row = client.query_one(sql, params=[before_id.0])
  { attachment_id: row.get_name("attachment_id"), }
}

///|
pub async fn comment_body(
  client : @database.Database,
  comment_id : Int64,
) -> String {
  let sql =
    // language = SQL
    #|SELECT body
    #|FROM merge_activity
    #|WHERE id = $1
  client.query_one(sql, params=[comment_id]).get_name("body")
}

///|
pub async fn comment_audit_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM repository_audit
    #|WHERE kind = 'mr_comment_deleted'
  client.query_one(sql).get_name("count")
}

///|
pub async fn remove_alice_membership(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM organization_member
    #|WHERE organization_id = 3
    #|  AND user_id = 1
  client.execute(sql)
}

///|
pub async fn restore_alice_membership(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO organization_member (organization_id, user_id, role)
    #|VALUES (3, 1, 'owner')
    #|ON CONFLICT (organization_id, user_id) DO UPDATE SET role = 'owner'
  client.execute(sql)
}

///|
let update_merge_job_sql : String =
  // language = SQL
  #|UPDATE merge_job
  #|SET status = 'running',
  #|  result_sha = $1, publication_order = nextval('repository_ref_event_id_seq')
  #|WHERE merge_request_id = $2

///|
pub async fn mark_merge_running(
  client : @database.Database,
  result : String,
  mr_id : Int64,
) -> Int32 {
  client.execute(update_merge_job_sql, params=[result, mr_id])
}

///|
pub async fn merge_activity_count(
  client : @database.Database,
  mr_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM merge_activity
    #|WHERE merge_request_id = $1
    #|  AND kind = 'merged'
  client.query_one(sql, params=[mr_id]).get_name("count")
}

///|
pub async fn remove_team_member(
  client : @database.Database,
  scope_team_id : Int64,
  alice_id : @ids.UserId,
) -> Int32 {
  let org_sql =
    // language = SQL
    #|DELETE FROM organization_member om
    #|USING namespace n
    #|WHERE n.id = $1
    #|  AND om.organization_id = n.organization_id
    #|  AND om.user_id = $2
  let org_rows = client.execute(org_sql, params=[scope_team_id, alice_id.0])
  if org_rows > 0 {
    return org_rows
  }
  let collab_sql =
    // language = SQL
    #|DELETE FROM repository_collaborator rc
    #|USING repository r
    #|WHERE r.namespace_id = $1
    #|  AND rc.repository_id = r.id
    #|  AND rc.user_id = $2
  client.execute(collab_sql, params=[scope_team_id, alice_id.0])
}

///|
pub async fn seed_versioned_merge(
  client : @database.Database,
  sha : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO merge_request (
    #|  id,
    #|  repository_id,
    #|  number,
    #|  author_id,
    #|  title,
    #|  source_branch,
    #|  target_branch,
    #|  range_activity_id,
    #|  merged_sha
    #|)
    #|VALUES
    #|  (1, 1, 1, 1, 'source', 'one', 'main', 1, NULL),
    #|  (2, 1, 2, 1, 'historical', 'two', 'main', 2, NULL),
    $|  (3, 1, 3, 1, 'both', 'three', 'main', 1, '\{sha}'),
    $|  (4, 1, 4, 1, 'merged', 'four', 'main', 1, '\{sha}'),
    $|  (5, 2, 5, 1, 'another repository', 'five', 'main', 1, '\{sha}');
    #|
    $|UPDATE merge_request SET head_sha=CASE WHEN id IN (2,4) THEN 'other' ELSE '\{sha}' END,
    #| target_sha='t', merge_base_sha='b';
  client.batch_execute(sql)
}

///|
pub async fn reset_merge_version(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET head_sha = (SELECT head_sha FROM merge_request WHERE id = 1)
    #|WHERE id = 2
  client.batch_execute(sql)
}

///|
pub async fn seed_merge_list_review_requests(
  client : @database.Database,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO merge_review_request (merge_request_id, user_id, requested_by, pending)
    #|SELECT id, 2, 1, number <> 2
    #|FROM merge_request
    #|WHERE (repository_id = 1 AND number IN (1, 2, 54))
    #|   OR (repository_id = 2 AND number = 1)
  client.batch_execute(sql)
}

///|
pub async fn seed_merge_list_updates(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET title = CASE WHEN number = 4 THEN 'Review by number' ELSE title END,
    #|  source_branch = CASE number
    #|    WHEN 1 THEN 'feature/Fix+UI'
    #|    WHEN 4 THEN 'feature/search'
    #|    ELSE source_branch
    #|  END,
    #|  target_branch = CASE WHEN number = 54 THEN 'release/Next' ELSE target_branch END,
    #|  updated_at = CASE WHEN number = 2 THEN '2025-01-02 12:00:00' ELSE '2025-01-01 12:00:00' END
    #|WHERE repository_id = 1;
    #|
    #|INSERT INTO merge_activity (merge_request_id, actor_id, kind, body, created_at)
    #|SELECT id, 1, 'comment', 'A recent comment', '2025-01-03 12:00:00'
    #|FROM merge_request
    #|WHERE repository_id = 1 AND number = 1;
    #|
    #|INSERT INTO merge_activity (merge_request_id, actor_id, kind, body, created_at)
    #|SELECT id, 1, 'comment', 'An older comment with a higher ID', '2025-01-01 18:00:00'
    #|FROM merge_request
    #|WHERE repository_id = 1 AND number = 1;
  client.batch_execute(sql)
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
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM merge_activity
    #|WHERE merge_request_id = $1
    #|  AND kind = 'retargeted'
  let row = client.query_one(sql, params=[mr_id])
  {
    actor_id: row.get_name("actor_id"),
    version: row.get_name("version"),
    body: row.get_name("body"),
  }
}

///|
pub async fn review_event_count(client : @database.Database) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM collaboration_event
    #|WHERE kind = 'retargeted'
    #|  AND version > 0
  client.query_opt(sql) is Some(_)
}

///|
pub async fn remove_bob_membership(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_collaborator rc
    #|USING repository r
    #|WHERE r.namespace_id = 1
    #|  AND rc.repository_id = r.id
    #|  AND rc.user_id = 2
  client.execute(sql)
}

///|
pub async fn reject_notifications(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE collaboration_notification ADD CONSTRAINT reject_notifications CHECK (false) NOT VALID
  client.batch_execute(sql)
}

///|
pub async fn seed_merge_check(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_check (merge_request_id, range_activity_id, generation, workflow_path)
    #|VALUES ($1, 1, 1, '.github/workflows/check.yml')
  client.execute(sql, params=[mr_id])
}

///|
pub async fn fail_merge_checks(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET state = 'completed',
    #|  conclusion = 'failure'
  client.execute(sql)
}

///|
pub async fn time_out_merge_checks(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET state = 'completed',
    #|  conclusion = 'timed_out'
  client.execute(sql)
}

///|
pub async fn viewed_file_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM merge_viewed_file
  client.query_one(sql).get_name("n")
}

///|
pub async fn publish_repository(
  client : @database.Database,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET visibility = 'public'
    #|WHERE id = $1
  client.execute(sql, params=[scope_id.0])
}

///|
pub async fn delete_merge_request(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_request
    #|WHERE id = $1
  client.execute(sql, params=[mr_id])
}

///|
pub async fn fail_workflow_check(
  client : @database.Database,
  mr_id : Int64,
  workflow_path : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET state = 'completed',
    #|  conclusion = 'failure'
    #|WHERE merge_request_id = $1
    #|  AND workflow_path = $2
  client.execute(sql, params=[mr_id, workflow_path])
}

///|
pub async fn succeed_workflow_checks(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_run r SET status = 'completed', conclusion = 'success'
    #|FROM merge_check c
    #|WHERE c.merge_request_id = $1 AND c.active
    #|  AND r.merge_check_id = c.id AND r.number = c.run_number
    #|  AND r.workflow_path = c.workflow_path AND r.commit_sha = c.candidate_sha
  client.execute(sql, params=[mr_id])
}

///|
pub async fn poll_all_checks(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET checks_poll_after = 0
  client.execute(sql)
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
  let sql =
    // language = SQL
    #|SELECT workflow_event, workflow_event_pending
    #|FROM merge_request
    #|WHERE id = $1
  let row = client.query_one(sql, params=[reopened_id])
  {
    workflow_event: row.get_name("workflow_event"),
    workflow_event_pending: row.get_name("workflow_event_pending"),
  }
}

///|
pub async fn execution_approval_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM merge_execution_approval
  client.query_all(sql).length()
}

///|
pub async fn linked_attachment_count(client : @database.Database) -> Int32 {
  client.query_all(select_attachment_reference_sql).length()
}

///|
pub async fn issue_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM issue
  client.query_all(sql).length()
}

///|
pub async fn seed_failed_merge(
  client : @database.DbTransaction,
  mr_id : Int64,
  actor_id : @ids.UserId,
  version : Int64,
  error : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_job (merge_request_id, actor_id, status, last_error)
    #|SELECT id, $2, 'failed', $4 FROM merge_request WHERE id=$1 AND range_activity_id=$3
  client.execute(sql, params=[mr_id, actor_id.0, version, error])
}

///|
pub async fn block_revision(
  client : @database.DbTransaction,
  reason : String,
  mr_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET block_reason = $1
    #|WHERE id = $2
  client.execute(sql, params=[reason, mr_id])
}

///|
pub async fn seed_error_activity(
  client : @database.DbTransaction,
  mr_id : Int64,
  actor_id : @ids.UserId,
  body : String,
  version : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_activity (merge_request_id, actor_id, kind, body, version)
    #|VALUES ($1, $2, 'merge_failed', $3, $4)
  client.execute(sql, params=[mr_id, actor_id.0, body, version])
}

///|
pub async fn reject_issue_write(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|ALTER TABLE issue ADD CONSTRAINT "private-secret-database-path" CHECK (false) NOT VALID
  client.execute(sql)
}

///|
pub async fn succeed_first_run(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET conclusion = 'success'
    #|WHERE number = 1
  client.execute(sql)
}

///|
pub async fn seed_job_environment(
  client : @database.Database,
  environment_json : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job_environment (job_id, environment_json)
    #|SELECT id, $1
    #|FROM pipeline_job
    #|WHERE job_key = 'build'
  client.execute(sql, params=[environment_json])
}

///|
pub async fn seed_provider_environment(
  client : @database.Database,
  provider_id : Int64,
  name : String,
  environment_json : String,
  default_image : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_provider_environment (provider_id, name, environment_json, labels_json, is_default)
    #|VALUES ($1, $2, $3, '[]', $4)
  client.execute(sql, params=[
    provider_id, name, environment_json, default_image,
  ])
}

///|
pub async fn seed_merge_comment(
  client : @database.Database,
  mr_id : Int64,
  actor_id : @ids.UserId,
  body : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_activity (merge_request_id, actor_id, version, kind, body)
    #|VALUES ($1, $2, 1, 'comment', $3)
  client.execute(sql, params=[mr_id, actor_id.0, body])
}

///|
pub async fn poll_comparison(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET comparison_poll_after = 0
    #|WHERE id = $1
  client.execute(sql, params=[mr_id])
}

///|
pub async fn seed_anchor_comment(
  client : @database.Database,
  mr_id : Int64,
  actor_id : @ids.UserId,
  body : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_activity (merge_request_id, actor_id, kind, body, version)
    #|VALUES ($1, $2, 'comment', $3, 1)
    #|RETURNING id
  client.query_one(sql, params=[mr_id, actor_id.0, body]).get_name("id")
}

///|
pub async fn change_discussion_anchor(
  client : @database.Database,
  anchor : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_discussion
    #|SET
    #|  anchor = jsonb_set($1::text::jsonb, '{new_path}', to_jsonb('missing.txt'::text))::text
    #|WHERE id = $2
  client.execute(sql, params=[anchor, id])
}

///|
pub async fn delete_issue_number(
  db : @database.Database,
  repo : @ids.RepositoryId,
  number : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM issue WHERE repository_id=$1 AND number=$2
  db.execute(sql, params=[repo.0, number])
}

///|
pub async fn seed_archive_activity(
  client : @database.Database,
  sha : String,
) -> Unit {
  let sql =
    // language = SQL
    #|WITH mr AS (
    #|  INSERT INTO merge_request (repository_id,number,author_id,title,source_branch,target_branch)
    #|  VALUES (1,1,1,'History','topic','master') RETURNING id
    #|)
    #|INSERT INTO merge_activity (merge_request_id,actor_id,kind,version,head_sha,merge_base_sha,target_sha)
    #|SELECT id,1,'opened',1,$1,$1,$1 FROM mr
  ignore(client.execute(sql, params=[sha]))
}

///|
pub async fn expire_remap(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_discussion_remap SET lease_until=now()-interval '1 second',due_at=now()
    #|WHERE merge_request_id=$1
  client.execute(sql, params=[id])
}

///|
pub async fn merge_lifecycle_event_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n FROM pipeline_workflow_event
    #|WHERE event_name = 'pull_request' AND source_key LIKE 'mr-activity:%'
  client.query_one(sql).get_name("n")
}

///|
pub async fn advance_check_generation(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE merge_request SET check_generation = check_generation + 1 WHERE id = $1
  ignore(tx.execute(sql, params=[merge_id]))
}
