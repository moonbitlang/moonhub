-- Foreign keys, secondary indexes and views for schema 69.

ALTER TABLE "team_member" ADD FOREIGN KEY (team_id) REFERENCES team(id) ON DELETE CASCADE;

ALTER TABLE "team_member" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "invitation" ADD FOREIGN KEY (team_id) REFERENCES team(id) ON DELETE CASCADE;

ALTER TABLE "invitation" ADD FOREIGN KEY (invited_by_user_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "invitation" ADD FOREIGN KEY (accepted_user_id) REFERENCES "user"(id) ON DELETE SET NULL;

ALTER TABLE "invitation" ADD FOREIGN KEY (invited_user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "session" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "invitation_session" ADD FOREIGN KEY (invitation_id) REFERENCES invitation(id) ON DELETE CASCADE;

ALTER TABLE "email_outbox" ADD FOREIGN KEY (invitation_id) REFERENCES invitation(id) ON DELETE SET NULL;

ALTER TABLE "email_outbox" ADD FOREIGN KEY (password_reset_id) REFERENCES password_reset(id) ON DELETE SET NULL;

ALTER TABLE "email_outbox" ADD FOREIGN KEY (notification_id) REFERENCES collaboration_notification(id) ON DELETE CASCADE;

ALTER TABLE "email_outbox" ADD FOREIGN KEY (registration_verification_id) REFERENCES registration_email_verification(id) ON DELETE SET NULL;

ALTER TABLE "repository" ADD FOREIGN KEY (team_id) REFERENCES team(id) ON DELETE CASCADE;

ALTER TABLE "ssh_key" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "repository_job" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "repository_job" ADD FOREIGN KEY (requested_by_user_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "repository_job" ADD FOREIGN KEY (source_repository_id) REFERENCES repository(id) ON DELETE SET NULL;

ALTER TABLE "site_settings" ADD FOREIGN KEY (updated_by_user_id) REFERENCES "user"(id) ON DELETE SET NULL;

ALTER TABLE "branch_rule" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "merge_request" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "merge_request" ADD FOREIGN KEY (author_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "merge_request" ADD FOREIGN KEY (issue_id) REFERENCES issue(id) ON DELETE SET NULL;

ALTER TABLE "merge_revision" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "merge_review" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "merge_review" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "merge_activity" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "merge_activity" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "merge_activity" ADD FOREIGN KEY (discussion_id) REFERENCES merge_discussion(id) ON DELETE CASCADE;

ALTER TABLE "merge_job" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "merge_job" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "issue" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "issue" ADD FOREIGN KEY (author_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "issue" ADD FOREIGN KEY (assignee_id) REFERENCES "user"(id) ON DELETE SET NULL;

ALTER TABLE "issue_activity" ADD FOREIGN KEY (issue_id) REFERENCES issue(id) ON DELETE CASCADE;

ALTER TABLE "issue_activity" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "repository_audit" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "repository_audit" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "mail_settings" ADD FOREIGN KEY (updated_by_user_id) REFERENCES "user"(id) ON DELETE SET NULL;

ALTER TABLE "pipeline_run" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_run" ADD FOREIGN KEY (requested_by_user_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "pipeline_run" ADD FOREIGN KEY (trigger_event_id) REFERENCES repository_ref_event(id);

ALTER TABLE "pipeline_run" ADD FOREIGN KEY (merge_check_id) REFERENCES merge_check(id);

ALTER TABLE "pipeline_run" ADD FOREIGN KEY (public_run_id) REFERENCES pipeline_run(id);

ALTER TABLE "pipeline_run" ADD FOREIGN KEY (workflow_event_id) REFERENCES pipeline_workflow_event(id);

ALTER TABLE "pipeline_job" ADD FOREIGN KEY (run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_need" ADD FOREIGN KEY (run_id, job_key) REFERENCES pipeline_job(run_id, job_key) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_need" ADD FOREIGN KEY (run_id, needs_job_key) REFERENCES pipeline_job(run_id, job_key) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_attempt" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_attempt" ADD FOREIGN KEY (provider_id) REFERENCES pipeline_provider(id);

ALTER TABLE "pipeline_job_attempt" ADD FOREIGN KEY (worker_id) REFERENCES pipeline_worker(id);

ALTER TABLE "pipeline_provider_repository" ADD FOREIGN KEY (provider_id) REFERENCES pipeline_provider(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_provider_repository" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_provider_label" ADD FOREIGN KEY (provider_id) REFERENCES pipeline_provider(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_label" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_log_chunk" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_log_tail" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_step" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "password_reset" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "repository_ref_event" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "repository_ref_event" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id);

ALTER TABLE "repository_deploy_key" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE SET NULL;

ALTER TABLE "repository_deploy_key" ADD FOREIGN KEY (creator_id) REFERENCES "user"(id);

ALTER TABLE "branch_required_check" ADD FOREIGN KEY (repository_id, branch) REFERENCES branch_rule(repository_id, branch) ON DELETE CASCADE;

ALTER TABLE "merge_check" ADD FOREIGN KEY (requested_by_user_id) REFERENCES "user"(id);

ALTER TABLE "merge_check" ADD FOREIGN KEY (merge_request_id, version) REFERENCES merge_revision(merge_request_id, version) ON DELETE CASCADE;

ALTER TABLE "collaboration_thread" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "collaboration_thread" ADD FOREIGN KEY (issue_id) REFERENCES issue(id) ON DELETE CASCADE;

ALTER TABLE "collaboration_thread" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "notification_subscription" ADD FOREIGN KEY (thread_id) REFERENCES collaboration_thread(id) ON DELETE CASCADE;

ALTER TABLE "notification_subscription" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "notification_preferences" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "merge_review_request" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "merge_review_request" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "merge_review_request" ADD FOREIGN KEY (requested_by) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "merge_review_request" ADD FOREIGN KEY (merge_request_id, version) REFERENCES merge_revision(merge_request_id, version);

ALTER TABLE "collaboration_event" ADD FOREIGN KEY (thread_id) REFERENCES collaboration_thread(id) ON DELETE CASCADE;

ALTER TABLE "collaboration_event" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id) ON DELETE SET NULL;

ALTER TABLE "collaboration_event" ADD FOREIGN KEY (recipient_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "collaboration_event" ADD FOREIGN KEY (discussion_id) REFERENCES merge_discussion(id) ON DELETE CASCADE;

ALTER TABLE "collaboration_event" ADD FOREIGN KEY (comment_id) REFERENCES merge_activity(id) ON DELETE CASCADE;

ALTER TABLE "collaboration_notification" ADD FOREIGN KEY (event_id) REFERENCES collaboration_event(id) ON DELETE CASCADE;

ALTER TABLE "collaboration_notification" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "merge_execution_approval" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "merge_execution_approval" ADD FOREIGN KEY (user_id) REFERENCES "user"(id);

ALTER TABLE "merge_discussion" ADD FOREIGN KEY (id) REFERENCES merge_activity(id) ON DELETE CASCADE;

ALTER TABLE "merge_discussion" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "merge_discussion" ADD FOREIGN KEY (author_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "merge_discussion" ADD FOREIGN KEY (state_actor_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "attachment" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "attachment" ADD FOREIGN KEY (uploader_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "attachment_reference" ADD FOREIGN KEY (attachment_id) REFERENCES attachment(id) ON DELETE CASCADE;

ALTER TABLE "attachment_reference" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "attachment_reference" ADD FOREIGN KEY (issue_id) REFERENCES issue(id) ON DELETE CASCADE;

ALTER TABLE "attachment_reference" ADD FOREIGN KEY (merge_activity_id) REFERENCES merge_activity(id) ON DELETE CASCADE;

ALTER TABLE "attachment_reference" ADD FOREIGN KEY (issue_activity_id) REFERENCES issue_activity(id) ON DELETE CASCADE;

ALTER TABLE "repository_webhook" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "repository_webhook" ADD FOREIGN KEY (creator_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "webhook_event" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "webhook_delivery" ADD FOREIGN KEY (webhook_id) REFERENCES repository_webhook(id) ON DELETE CASCADE;

ALTER TABLE "webhook_delivery" ADD FOREIGN KEY (event_id) REFERENCES webhook_event(id) ON DELETE CASCADE;

ALTER TABLE "webhook_attempt" ADD FOREIGN KEY (delivery_id) REFERENCES webhook_delivery(id) ON DELETE CASCADE;

ALTER TABLE "webhook_ref_intent" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "webhook_ref_intent" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "webhook_ref_intent" ADD FOREIGN KEY (deploy_key_id) REFERENCES repository_deploy_key(id) ON DELETE RESTRICT;

ALTER TABLE "pipeline_worker" ADD FOREIGN KEY (provider_id) REFERENCES pipeline_provider(id);

ALTER TABLE "repository_mirror" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "repository_mirror" ADD FOREIGN KEY (creator_id) REFERENCES "user"(id) ON DELETE RESTRICT;

ALTER TABLE "mirror_attempt" ADD FOREIGN KEY (mirror_id) REFERENCES repository_mirror(id) ON DELETE CASCADE;

ALTER TABLE "mirror_ref_intent" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "mirror_ssh_key" ADD FOREIGN KEY (mirror_id) REFERENCES repository_mirror(id) ON DELETE CASCADE;

ALTER TABLE "mirror_host_check" ADD FOREIGN KEY (mirror_id) REFERENCES repository_mirror(id) ON DELETE CASCADE;

ALTER TABLE "repository_secret" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_secret_delivery" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_artifact_runtime" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_artifact" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_artifact" ADD FOREIGN KEY (run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_artifact" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_artifact_block" ADD FOREIGN KEY (artifact_id) REFERENCES pipeline_artifact(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_artifact_capability" ADD FOREIGN KEY (runtime_hash) REFERENCES pipeline_artifact_runtime(token_hash) ON DELETE CASCADE;

ALTER TABLE "pipeline_artifact_capability" ADD FOREIGN KEY (artifact_id) REFERENCES pipeline_artifact(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_cache_scope" ADD FOREIGN KEY (run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_cache" ADD FOREIGN KEY (artifact_id) REFERENCES pipeline_artifact(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_cache" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_output" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_output" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "repository_variable" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_oidc_runtime" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "user_preferences" ADD FOREIGN KEY (user_id) REFERENCES "user" (id) ON DELETE CASCADE;

ALTER TABLE "pipeline_artifact_location" ADD FOREIGN KEY (artifact_id) REFERENCES pipeline_artifact(id) ON DELETE CASCADE;

ALTER TABLE "repository_release" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "repository_release" ADD FOREIGN KEY (author_id) REFERENCES "user"(id);

ALTER TABLE "repository_release_latest" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "repository_release_latest" ADD FOREIGN KEY (release_id) REFERENCES repository_release(id) ON DELETE CASCADE;

ALTER TABLE "release_asset" ADD FOREIGN KEY (release_id) REFERENCES repository_release(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_api_runtime" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_schedule_config" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_schedule_config" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_schedule_tick" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_schedule_tick" ADD FOREIGN KEY (run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_environment" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "repository_transfer" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE RESTRICT;

ALTER TABLE "repository_transfer" ADD FOREIGN KEY (target_team_id) REFERENCES team(id) ON DELETE RESTRICT;

ALTER TABLE "pipeline_runner_group_provider" ADD FOREIGN KEY (group_id) REFERENCES pipeline_runner_group(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_runner_group_provider" ADD FOREIGN KEY (provider_id) REFERENCES pipeline_provider(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_runner_group_repository" ADD FOREIGN KEY (group_id) REFERENCES pipeline_runner_group(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_runner_group_repository" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_runner_group" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_reuse" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_reuse" ADD FOREIGN KEY (source_job_id) REFERENCES pipeline_job(id);

ALTER TABLE "pipeline_workflow_event" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_workflow_event" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id);

ALTER TABLE "pipeline_job_definition" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_matrix_expansion" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_run_reuse_source" ADD FOREIGN KEY (run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_run_reuse_source" ADD FOREIGN KEY (source_run_id) REFERENCES pipeline_run(id);

ALTER TABLE "pipeline_concurrency_slot" ADD FOREIGN KEY (run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_concurrency_slot" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_concurrency_slot" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_call_expansion" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_call_output" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_call_secret_hash" ADD FOREIGN KEY (public_run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "repository_deployment_environment" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "deployment_environment_variable" ADD FOREIGN KEY (environment_id) REFERENCES repository_deployment_environment(id) ON DELETE CASCADE;

ALTER TABLE "deployment_environment_secret" ADD FOREIGN KEY (environment_id) REFERENCES repository_deployment_environment(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_run_deployment_snapshot" ADD FOREIGN KEY (run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_job_deployment" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_deployment_review" ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_deployment_review" ADD FOREIGN KEY (actor_id) REFERENCES "user"(id) ON DELETE SET NULL;

ALTER TABLE "pipeline_dependency_grant" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_dependency_grant" ADD FOREIGN KEY (source_repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_dependency_runtime" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_dependency_snapshot" ADD FOREIGN KEY (public_run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_check_run" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_check_run" ADD FOREIGN KEY (run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_check_run" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_check_run" ADD FOREIGN KEY (writer_id) REFERENCES "user"(id);

ALTER TABLE "pipeline_artifact_api_capability" ADD FOREIGN KEY (api_hash) REFERENCES pipeline_api_runtime(token_hash) ON DELETE CASCADE;

ALTER TABLE "pipeline_artifact_api_capability" ADD FOREIGN KEY (artifact_id) REFERENCES pipeline_artifact(id) ON DELETE CASCADE;

ALTER TABLE "branch_required_result" ADD FOREIGN KEY(repository_id,branch,workflow_path) REFERENCES branch_required_check(repository_id,branch,workflow_path) ON DELETE CASCADE;

ALTER TABLE "pipeline_attempt_report" ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_workflow_run_sequence" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_run_saved_environment" ADD FOREIGN KEY (run_id) REFERENCES pipeline_run(id) ON DELETE CASCADE;

ALTER TABLE "access_token" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "merge_comparison_ref_intent" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "merge_comparison_work" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "merge_comparison_work" ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE;

ALTER TABLE "merge_viewed_file" ADD FOREIGN KEY (user_id) REFERENCES "user"(id) ON DELETE CASCADE;

ALTER TABLE "merge_viewed_file" ADD FOREIGN KEY (merge_request_id) REFERENCES merge_request(id) ON DELETE CASCADE;

ALTER TABLE "registration_code" ADD FOREIGN KEY (created_by_user_id) REFERENCES "user"(id) ON DELETE SET NULL;

ALTER TABLE "registration_code" ADD FOREIGN KEY (redeemed_by_user_id) REFERENCES "user"(id) ON DELETE SET NULL;

ALTER TABLE "registration_email_verification" ADD FOREIGN KEY (registration_code_id) REFERENCES registration_code(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_provider_environment" ADD FOREIGN KEY (provider_id) REFERENCES pipeline_provider(id) ON DELETE CASCADE;

ALTER TABLE "pipeline_provider_environment" ADD FOREIGN KEY (current_environment_id) REFERENCES pipeline_provider_environment(id) ON DELETE CASCADE;

CREATE INDEX team_member_user_id_index ON team_member (user_id);

CREATE INDEX invitation_team_id_index ON invitation (team_id);

CREATE INDEX invitation_email_index ON invitation (email);

CREATE INDEX invitation_accepted_user_id_index ON invitation (accepted_user_id);

CREATE INDEX session_user_id_index ON session (user_id);

CREATE INDEX session_expires_at_index ON session (expires_at);

CREATE INDEX invitation_session_invitation_id_index
  ON invitation_session (invitation_id);

CREATE INDEX email_outbox_to_email_index ON email_outbox (to_email);

CREATE INDEX email_outbox_invitation_id_index ON email_outbox (invitation_id);

CREATE INDEX email_outbox_sent_at_index ON email_outbox (sent_at);

CREATE INDEX email_outbox_pending_index
  ON email_outbox (next_attempt_at, id) WHERE status = 'pending';

CREATE INDEX repository_team_id_index ON repository (team_id);

CREATE INDEX repository_visibility_index ON repository (visibility);

CREATE INDEX ssh_key_user_id_index ON ssh_key (user_id);

CREATE INDEX repository_job_status_index ON repository_job (status, repository_id);

CREATE UNIQUE INDEX merge_request_open_branches ON merge_request(repository_id, source_branch, target_branch) WHERE status = 'open';

CREATE INDEX merge_activity_request ON merge_activity(merge_request_id, id);

CREATE INDEX merge_job_status ON merge_job(status, merge_request_id);

CREATE INDEX issue_repository_status ON issue(repository_id, status, number);

CREATE INDEX issue_activity_issue ON issue_activity(issue_id, id);

CREATE INDEX pipeline_run_repository ON pipeline_run(repository_id, number);

CREATE INDEX pipeline_job_status ON pipeline_job(status, id);

CREATE UNIQUE INDEX pipeline_job_active_attempt ON pipeline_job_attempt(job_id)
  WHERE status <> 'completed';

CREATE UNIQUE INDEX pipeline_attempt_request ON pipeline_job_attempt(provider_id, request_id);

CREATE UNIQUE INDEX pipeline_attempt_token ON pipeline_job_attempt(token_hash);

CREATE INDEX pipeline_attempt_lease ON pipeline_job_attempt(lease_until_ms)
  WHERE status <> 'completed';

CREATE INDEX pipeline_log_cursor ON pipeline_log_chunk(attempt_id, id);

CREATE INDEX password_reset_user_created_index ON password_reset (user_id, created_at);

CREATE INDEX email_outbox_password_reset_index ON email_outbox (password_reset_id);

CREATE INDEX repository_ref_event_pending ON repository_ref_event(state, id);

CREATE UNIQUE INDEX pipeline_run_push_unique ON pipeline_run(trigger_event_id, workflow_path)
  WHERE trigger_event_id IS NOT NULL;

CREATE INDEX repository_deploy_key_repository ON repository_deploy_key(repository_id);

CREATE INDEX merge_check_pending ON merge_check(state, retry_after, id);

CREATE INDEX pipeline_run_merge_check ON pipeline_run(merge_check_id);

CREATE INDEX merge_review_request_user ON merge_review_request(user_id, pending, merge_request_id);

CREATE INDEX collaboration_notification_user ON collaboration_notification(user_id, read_at, id);

CREATE UNIQUE INDEX email_outbox_notification ON email_outbox(notification_id) WHERE notification_id IS NOT NULL;

CREATE INDEX merge_discussion_request ON merge_discussion(merge_request_id, resolved, id);

CREATE INDEX merge_activity_discussion ON merge_activity(discussion_id, id);

CREATE INDEX attachment_pending ON attachment(repository_id, uploader_id, created_at);

CREATE UNIQUE INDEX attachment_mr_reference ON attachment_reference(attachment_id, merge_request_id);

CREATE UNIQUE INDEX attachment_issue_reference ON attachment_reference(attachment_id, issue_id);

CREATE UNIQUE INDEX attachment_mr_comment_reference ON attachment_reference(attachment_id, merge_activity_id);

CREATE UNIQUE INDEX attachment_issue_comment_reference ON attachment_reference(attachment_id, issue_activity_id);

CREATE INDEX repository_webhook_repository ON repository_webhook(repository_id,id);

CREATE INDEX webhook_delivery_pending ON webhook_delivery(status,next_attempt_at,id);

CREATE INDEX webhook_ref_intent_state ON webhook_ref_intent(state,id);

CREATE INDEX pipeline_worker_provider ON pipeline_worker(provider_id);

CREATE UNIQUE INDEX pipeline_worker_active_attempt ON pipeline_job_attempt(worker_id) WHERE worker_id IS NOT NULL AND status <> 'completed';

CREATE INDEX repository_mirror_pending ON repository_mirror(active,status,next_attempt_at);

CREATE INDEX mirror_ref_intent_state ON mirror_ref_intent(state,repository_id);

CREATE INDEX pipeline_matrix_active ON pipeline_job(run_id, matrix_group, status);

CREATE INDEX pipeline_artifact_runtime_attempt ON pipeline_artifact_runtime(attempt_id);

CREATE INDEX pipeline_artifact_cleanup ON pipeline_artifact(state,expires_ms,id);

CREATE INDEX pipeline_artifact_runtime_expiry ON pipeline_artifact_runtime(expires_ms);

CREATE INDEX pipeline_artifact_run ON pipeline_artifact(run_id,id);

CREATE INDEX pipeline_artifact_capability_runtime ON pipeline_artifact_capability(runtime_hash);

CREATE INDEX pipeline_artifact_capability_artifact ON pipeline_artifact_capability(artifact_id);

CREATE INDEX pipeline_artifact_capability_expiry ON pipeline_artifact_capability(expires_ms);

CREATE UNIQUE INDEX pipeline_artifact_name ON pipeline_artifact(run_id,name) WHERE state <> 'deleted' AND kind='artifact';

CREATE UNIQUE INDEX pipeline_cache_key ON pipeline_cache(repository_id,scope,key,version) WHERE state <> 'deleted';

CREATE INDEX pipeline_cache_lookup ON pipeline_cache(repository_id,scope,version,state,created_ms);

CREATE INDEX pipeline_cache_eviction ON pipeline_cache(repository_id,state,last_access_ms);

CREATE INDEX pipeline_oidc_runtime_attempt ON pipeline_oidc_runtime(attempt_id);

CREATE INDEX pipeline_blob_garbage_due ON pipeline_blob_garbage(not_before_ms);

CREATE UNIQUE INDEX repository_release_tag ON repository_release(repository_id,tag) WHERE deleted=0;

CREATE UNIQUE INDEX release_asset_name ON release_asset(release_id,name) WHERE state<>'deleted';

CREATE UNIQUE INDEX pipeline_run_attempt_unique ON pipeline_run(COALESCE(public_run_id,id),run_attempt);

CREATE INDEX pipeline_workflow_event_pending ON pipeline_workflow_event(state,retry_after,id);

CREATE UNIQUE INDEX pipeline_run_workflow_event_unique ON pipeline_run(workflow_event_id,workflow_path) WHERE workflow_event_id IS NOT NULL;

CREATE UNIQUE INDEX pipeline_concurrency_run ON pipeline_concurrency_slot(run_id) WHERE job_id IS NULL;

CREATE INDEX pipeline_concurrency_pending ON pipeline_concurrency_slot(repository_id,group_key,admitted,id);

CREATE INDEX pipeline_run_active ON pipeline_run(id)
    WHERE status IN ('queued', 'running');

CREATE INDEX pipeline_concurrency_unadmitted_run ON pipeline_concurrency_slot(run_id, job_id)
    WHERE admitted = 0;

CREATE INDEX pipeline_job_deployment_environment ON pipeline_job_deployment(environment_id,job_id);

CREATE INDEX pipeline_deployment_review_job ON pipeline_deployment_review(job_id,policy_version,id);

CREATE INDEX pipeline_dependency_runtime_attempt ON pipeline_dependency_runtime(attempt_id);

CREATE INDEX pipeline_check_commit ON pipeline_check_run(repository_id,head_sha,run_id);

CREATE INDEX pipeline_artifact_api_expiry ON pipeline_artifact_api_capability(expires_ms);

CREATE INDEX access_token_owner ON access_token(user_id, id);

CREATE INDEX merge_request_comparison_queue
  ON merge_request(comparison_poll_after, repository_id, id) WHERE status = 'open';

CREATE INDEX merge_request_comparison_source
  ON merge_request(repository_id, source_branch) WHERE status = 'open';

CREATE INDEX merge_request_comparison_target
  ON merge_request(repository_id, target_branch) WHERE status = 'open';

CREATE INDEX merge_comparison_work_repository ON merge_comparison_work(repository_id);

CREATE INDEX merge_viewed_file_request ON merge_viewed_file(merge_request_id);

CREATE INDEX merge_discussion_file_cursor ON merge_discussion(
  merge_request_id,
  json_extract(anchor, '$.base_sha'),
  json_extract(anchor, '$.head_sha'),
  json_extract(anchor, '$.old_path'),
  json_extract(anchor, '$.new_path'),
  id
);

CREATE UNIQUE INDEX invitation_sent_name_key_index
  ON invitation (name_key) WHERE status = 'sent' AND invited_user_id IS NULL;

CREATE UNIQUE INDEX invitation_sent_email_index
  ON invitation (email) WHERE status = 'sent' AND invited_user_id IS NULL;

CREATE UNIQUE INDEX invitation_sent_team_user_index
  ON invitation (invited_user_id, team_id) WHERE status = 'sent' AND invited_user_id IS NOT NULL;

CREATE INDEX registration_verification_browser ON registration_email_verification (browser_hash, id);

CREATE INDEX registration_verification_code ON registration_email_verification (registration_code_id, created_at);

CREATE UNIQUE INDEX pipeline_provider_environment_name ON pipeline_provider_environment(provider_id,name)
  WHERE current_environment_id IS NULL;

CREATE UNIQUE INDEX pipeline_provider_default_environment ON pipeline_provider_environment(provider_id)
  WHERE is_default=1;

CREATE INDEX pipeline_provider_environment_history ON pipeline_provider_environment(current_environment_id);

CREATE VIEW collaboration_access AS
SELECT r.id AS repository_id, u.id AS user_id,
       ((u.is_site_admin = 1 OR tm.role IN ('owner', 'admin', 'member')))::integer AS contributor
FROM repository r JOIN "user" u ON u.status = 'active'
LEFT JOIN team_member tm ON tm.team_id = r.team_id AND tm.user_id = u.id
WHERE r.ready = 1 AND (u.is_site_admin = 1 OR tm.role IN ('owner', 'admin', 'member') OR r.visibility = 'public');

CREATE VIEW collaboration_notification_visible AS
SELECT n.id, n.user_id, n.read_at, e.kind, e.version, e.created_at,
       e.actor_id, e.discussion_id, e.comment_id,
       COALESCE(actor.display_name, 'Moonhub') AS actor,
       t.id AS thread_id, t.repository_id, t.issue_id, t.merge_request_id,
       owner.name_key AS owner, r.name AS repository_name,
       COALESCE(i.number, m.number) AS number, COALESCE(i.title, m.title) AS title
FROM collaboration_notification n JOIN collaboration_event e ON e.id = n.event_id
JOIN collaboration_thread t ON t.id = e.thread_id
JOIN collaboration_access access ON access.repository_id = t.repository_id AND access.user_id = n.user_id
JOIN repository r ON r.id = t.repository_id JOIN team owner ON owner.id = r.team_id
LEFT JOIN "user" actor ON actor.id = e.actor_id
LEFT JOIN issue i ON i.id = t.issue_id LEFT JOIN merge_request m ON m.id = t.merge_request_id;

CREATE VIEW pipeline_provider_job_group AS
SELECT p.id AS provider_id,j.id AS job_id
FROM pipeline_provider p CROSS JOIN pipeline_job j
JOIN pipeline_run r ON r.id=j.run_id
LEFT JOIN pipeline_job_runner_group required ON required.job_id=j.id
WHERE required.job_id IS NULL OR EXISTS (
  SELECT 1 FROM pipeline_runner_group g
  JOIN pipeline_runner_group_provider member ON member.group_id=g.id AND member.provider_id=p.id
  JOIN pipeline_runner_group_repository grant_ ON grant_.group_id=g.id AND grant_.repository_id=r.repository_id
  WHERE g.name=required.group_name
);

CREATE VIEW pipeline_run_schedule AS SELECT run_id,repository_id,group_key,admitted FROM pipeline_concurrency_slot WHERE job_id IS NULL;

CREATE VIEW pipeline_concurrency_live AS
  SELECT s.*,COALESCE(j.status,r.status) AS status,r.cancel_requested FROM pipeline_concurrency_slot s JOIN pipeline_run r ON r.id=s.run_id LEFT JOIN pipeline_job j ON j.id=s.job_id WHERE COALESCE(j.status,r.status)<>'completed';

CREATE VIEW pipeline_deployment_admission AS
 SELECT d.job_id FROM pipeline_job_deployment d JOIN repository_deployment_environment e ON e.id=d.environment_id JOIN pipeline_job j ON j.id=d.job_id JOIN pipeline_run r ON r.id=j.run_id
 WHERE d.state='approved' AND d.policy_version=e.version AND e.repository_id=r.repository_id
 AND (json_array_length(e.reviewers_json)=0 OR EXISTS (
   SELECT 1 FROM pipeline_deployment_review v JOIN "user" u ON u.id=v.actor_id JOIN repository repo ON repo.id=r.repository_id LEFT JOIN team_member tm ON tm.team_id=repo.team_id AND tm.user_id=u.id
   WHERE v.job_id=d.job_id AND v.environment_id=e.id AND v.policy_version=e.version AND v.decision='approved' AND u.status='active'
     AND (u.is_site_admin=1 OR tm.role IN ('owner','admin','member'))
     AND EXISTS (SELECT 1 FROM json_each(e.reviewers_json) reviewer WHERE reviewer.value=u.id::text)
 ));

CREATE VIEW pipeline_job_saved_runner_image AS
SELECT job_id, environment_json FROM pipeline_job_environment
UNION ALL
SELECT reuse.job_id, source.environment_json
FROM pipeline_job_reuse reuse
JOIN pipeline_job_environment source ON source.job_id=reuse.source_job_id
WHERE NOT EXISTS (SELECT 1 FROM pipeline_job_environment saved WHERE saved.job_id=reuse.job_id);

CREATE VIEW pipeline_expanded_job_runner_identity AS
SELECT job_id, json_array(
  json_extract(definition_json,'$.matrix'),
  json_extract(definition_json,'$.call_inputs'),
  json_extract(definition_json,'$.runs_on'),
  json_extract(definition_json,'$.runner_group'),
  json_extract(definition_json,'$.containers') IS NOT NULL
) AS identity_json
FROM pipeline_job_definition;

CREATE VIEW pipeline_provider_job_environment_by_policy AS
WITH policy(use_saved_environment) AS (VALUES (0), (1))
SELECT candidate.* FROM (
SELECT p.id AS provider_id, j.id AS job_id, e.id AS environment_id,
  e.environment_json, e.is_default, policy.use_saved_environment,
  COALESCE(pinned.environment_json, reused.environment_json) IS NOT NULL AS has_saved_environment
FROM pipeline_provider p
JOIN pipeline_provider_environment e ON e.provider_id=p.id
CROSS JOIN pipeline_job j
CROSS JOIN policy
LEFT JOIN pipeline_job_environment pinned ON pinned.job_id=j.id AND policy.use_saved_environment=1
LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id=j.id AND policy.use_saved_environment=1 AND pinned.job_id IS NULL
LEFT JOIN pipeline_job_environment reused ON reused.job_id=reuse.source_job_id
WHERE (e.current_environment_id IS NULL OR
  (policy.use_saved_environment=1 AND COALESCE(pinned.job_id,reused.job_id) IS NOT NULL))
AND NOT EXISTS (
  SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
  AND NOT EXISTS (SELECT 1 FROM json_each(e.labels_json) own WHERE own.value=required.label)
  AND NOT EXISTS (
    SELECT 1 FROM pipeline_provider_label shared
    WHERE shared.provider_id=p.id AND shared.label=required.label
      AND shared.label NOT LIKE 'ubuntu-%' AND shared.label NOT LIKE 'debian-%'
      AND shared.label NOT IN ('x64','arm64')
  )
)
-- Prefer an equivalent current binding, then the earliest retained definition.
-- Keep this correlated with the job: materializing all job/profile candidates
-- would make each heartbeat or claim scan the complete historical job queue.
AND (e.current_environment_id IS NULL OR NOT EXISTS (
  SELECT 1 FROM pipeline_provider_environment preferred
  WHERE preferred.provider_id=e.provider_id
    AND (preferred.current_environment_id IS NULL OR preferred.id<e.id)
    AND json_extract(preferred.environment_json,'$.image')=json_extract(e.environment_json,'$.image')
    AND json_extract(preferred.environment_json,'$.selector')=json_extract(e.environment_json,'$.selector')
    AND json_extract(preferred.environment_json,'$.architecture')=json_extract(e.environment_json,'$.architecture')
    AND NOT EXISTS (
      SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
      AND NOT EXISTS (SELECT 1 FROM json_each(preferred.labels_json) own WHERE own.value=required.label)
      AND NOT EXISTS (
        SELECT 1 FROM pipeline_provider_label shared WHERE shared.provider_id=p.id AND shared.label=required.label
          AND shared.label NOT LIKE 'ubuntu-%' AND shared.label NOT LIKE 'debian-%'
          AND shared.label NOT IN ('x64','arm64')
      )
    )
))
AND (
  COALESCE(pinned.job_id, reused.job_id) IS NOT NULL OR e.is_default=1 OR EXISTS (
    SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
    AND NOT EXISTS (
      SELECT 1 FROM pipeline_provider_label shared
      WHERE shared.provider_id=p.id AND shared.label=required.label
        AND shared.label NOT LIKE 'ubuntu-%' AND shared.label NOT LIKE 'debian-%'
        AND shared.label NOT IN ('x64','arm64')
    )
  )
)
AND (
  COALESCE(pinned.job_id, reused.job_id) IS NULL OR (
    json_extract(COALESCE(pinned.environment_json,reused.environment_json),'$.image')=json_extract(e.environment_json,'$.image')
    AND json_extract(COALESCE(pinned.environment_json,reused.environment_json),'$.selector')=json_extract(e.environment_json,'$.selector')
    AND json_extract(COALESCE(pinned.environment_json,reused.environment_json),'$.architecture')=json_extract(e.environment_json,'$.architecture')
  )
)
UNION ALL
SELECT p.id, j.id, NULL, NULL, 1, policy.use_saved_environment, false
FROM pipeline_provider p CROSS JOIN pipeline_job j CROSS JOIN policy
WHERE NOT EXISTS (SELECT 1 FROM pipeline_provider_environment e WHERE e.provider_id=p.id)
  AND (policy.use_saved_environment=0 OR NOT EXISTS (SELECT 1 FROM pipeline_job_saved_runner_image pinned WHERE pinned.job_id=j.id))
  AND NOT EXISTS (
    SELECT 1 FROM pipeline_job_label required WHERE required.job_id=j.id
    AND NOT EXISTS (
      SELECT 1 FROM pipeline_provider_label own
      WHERE own.provider_id=p.id AND own.label=required.label
    )
  )
) candidate JOIN pipeline_provider_job_group authorized
ON authorized.job_id=candidate.job_id AND authorized.provider_id=candidate.provider_id;

CREATE VIEW pipeline_provider_job_environment AS
SELECT provider_id, job_id, environment_id, environment_json, is_default
FROM pipeline_provider_job_environment_by_policy WHERE use_saved_environment=1;

CREATE VIEW pipeline_provider_job_routing_by_policy AS
SELECT candidate.*
FROM pipeline_provider_job_environment_by_policy candidate
JOIN pipeline_provider p ON p.id = candidate.provider_id
WHERE (
  (p.mode = 'docker' AND candidate.environment_id IS NOT NULL)
  OR NOT EXISTS (
    SELECT 1 FROM pipeline_job_label
    WHERE job_id = candidate.job_id
      AND label IN ('ubuntu-slim', 'ubuntu-22.04-slim', 'ubuntu-24.04-slim', 'debian-12-slim')
  )
)
AND CASE
  WHEN p.mode <> 'asg' THEN NOT EXISTS (
    SELECT 1 FROM pipeline_job_label
    WHERE job_id = candidate.job_id AND label IN ('windows-vm', 'macos-vm')
  )
  AND (
    p.mode <> 'docker'
    -- Keep the exact image available to jobs pinned before the provider changed.
    OR candidate.has_saved_environment
    OR NOT EXISTS (
      SELECT 1 FROM pipeline_job_label requested
      JOIN pipeline_provider_environment environment ON environment.provider_id = p.id AND environment.current_environment_id IS NULL
      CROSS JOIN LATERAL json_each(environment.labels_json) advertised
      WHERE requested.job_id = candidate.job_id
        AND requested.label IN ('ubuntu-latest', 'ubuntu-22.04', 'ubuntu-24.04')
        AND (
          advertised.value = requested.label || '-slim'
          OR (advertised.value = 'ubuntu-slim' AND (
            requested.label = 'ubuntu-latest'
            OR requested.label = json_extract(environment.environment_json, '$.selector')
          ))
        )
    )
  )
  WHEN json_extract(p.config_json, '$.execution_mode') = 'windows-vm' THEN
    (EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label = 'windows') OR (
      EXISTS (SELECT 1 FROM pipeline_job_runner_group WHERE job_id = candidate.job_id)
      AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
        WHERE job_id = candidate.job_id AND label IN ('linux', 'windows', 'macos'))
    ))
    AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label = 'macos-vm')
    AND (
      json_extract(p.config_json, '$.windows_vm_default') = 'enabled'
      OR EXISTS (SELECT 1 FROM pipeline_job_label
        WHERE job_id = candidate.job_id AND label = 'windows-vm')
    )
  WHEN json_extract(p.config_json, '$.execution_mode') = 'macos-vm' THEN
    (EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label = 'macos') OR (
      EXISTS (SELECT 1 FROM pipeline_job_runner_group WHERE job_id = candidate.job_id)
      AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
        WHERE job_id = candidate.job_id AND label IN ('linux', 'windows', 'macos'))
    ))
    AND NOT EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label IN ('linux', 'windows', 'windows-vm', 'x64', 'macos-14'))
  WHEN json_extract(p.config_json, '$.execution_mode') = 'linux-ci' THEN
    NOT EXISTS (SELECT 1 FROM pipeline_job_label
      WHERE job_id = candidate.job_id AND label IN ('windows', 'macos', 'windows-vm', 'macos-vm'))
  ELSE false
END;

CREATE VIEW pipeline_provider_job_routing AS
SELECT provider_id, job_id, environment_id, environment_json, is_default
FROM pipeline_provider_job_routing_by_policy WHERE use_saved_environment=1;


ALTER TABLE delegated_access_token ADD FOREIGN KEY (token_id) REFERENCES access_token(id) ON DELETE CASCADE;
ALTER TABLE delegated_access_token ADD FOREIGN KEY (parent_token_id) REFERENCES access_token(id) ON DELETE SET NULL;
ALTER TABLE delegated_access_token ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE SET NULL;
CREATE INDEX delegated_access_token_parent ON delegated_access_token(parent_token_id);
CREATE INDEX delegated_access_token_repository ON delegated_access_token(repository_id);

CREATE INDEX IF NOT EXISTS merge_request_merged_sha
    ON merge_request(repository_id, merged_sha) WHERE merged_sha IS NOT NULL;

CREATE INDEX IF NOT EXISTS merge_revision_source_sha
    ON merge_revision(source_sha, merge_request_id, version);

CREATE INDEX IF NOT EXISTS pipeline_run_commit_workflow
    ON pipeline_run(repository_id, commit_sha, workflow_path, number DESC)
    WHERE merge_check_id IS NULL;
