-- Run in the application write transaction with writers drained.
-- Schema 72 added this check inline. Its generated name can differ from
-- the name assigned by a clean install.
DO $$
DECLARE mirror_check name;
BEGIN
  SELECT conname INTO STRICT mirror_check FROM pg_constraint
  WHERE conrelid = 'repository_mirror'::regclass AND contype = 'c'
    AND (SELECT attnum FROM pg_attribute
         WHERE attrelid = conrelid AND attname = 'branch') = ANY(conkey);
  EXECUTE format('ALTER TABLE repository_mirror DROP CONSTRAINT %I', mirror_check);
END $$;
ALTER TABLE pipeline_provider_environment DROP CONSTRAINT pipeline_provider_environment_check;
ALTER TABLE invitation DROP CONSTRAINT invitation_check2;
DROP VIEW
  collaboration_access,
  collaboration_notification_visible,
  pipeline_provider_job_group,
  pipeline_run_schedule,
  pipeline_concurrency_live,
  pipeline_deployment_admission,
  pipeline_job_saved_runner_image,
  pipeline_expanded_job_runner_identity,
  pipeline_provider_job_environment_by_policy,
  pipeline_provider_job_environment,
  pipeline_provider_job_routing_by_policy,
  pipeline_provider_job_routing,
  pipeline_current_run;
DROP INDEX repository_release_tag;
DROP INDEX pipeline_concurrency_unadmitted_run;
DROP INDEX merge_discussion_file_cursor;
DROP INDEX pipeline_provider_default_environment;
DROP INDEX merge_queue_entry_live;
DROP INDEX merge_queue_entry_due;
DROP INDEX merge_queue_group_cleanup;
DROP TRIGGER pipeline_container_requirement_immutable ON pipeline_job;

DO $$ BEGIN
  IF EXISTS (SELECT FROM attachment WHERE claimed NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in attachment';
  END IF;
END $$;
ALTER TABLE attachment
  DROP CONSTRAINT attachment_claimed_check,
  ALTER COLUMN claimed DROP DEFAULT,
  ALTER COLUMN claimed TYPE boolean USING (claimed = 1),
  ALTER COLUMN claimed SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM branch_required_check WHERE whole_workflow NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in branch_required_check';
  END IF;
END $$;
ALTER TABLE branch_required_check
  DROP CONSTRAINT branch_required_check_whole_workflow_check,
  ALTER COLUMN whole_workflow DROP DEFAULT,
  ALTER COLUMN whole_workflow TYPE boolean USING (whole_workflow = 1),
  ALTER COLUMN whole_workflow SET DEFAULT TRUE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM branch_rule WHERE allow_self_approval NOT IN (0,1) OR merge_queue NOT IN (0,1) OR queue_only_passing NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in branch_rule';
  END IF;
END $$;
ALTER TABLE branch_rule
  DROP CONSTRAINT branch_rule_allow_self_approval_check,
  ALTER COLUMN allow_self_approval DROP DEFAULT,
  ALTER COLUMN allow_self_approval TYPE boolean USING (allow_self_approval = 1),
  ALTER COLUMN allow_self_approval SET DEFAULT FALSE,
  DROP CONSTRAINT branch_rule_merge_queue_check,
  ALTER COLUMN merge_queue DROP DEFAULT,
  ALTER COLUMN merge_queue TYPE boolean USING (merge_queue = 1),
  ALTER COLUMN merge_queue SET DEFAULT FALSE,
  DROP CONSTRAINT branch_rule_queue_only_passing_check,
  ALTER COLUMN queue_only_passing DROP DEFAULT,
  ALTER COLUMN queue_only_passing TYPE boolean USING (queue_only_passing = 1),
  ALTER COLUMN queue_only_passing SET DEFAULT TRUE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM invitation WHERE is_site_admin NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in invitation';
  END IF;
END $$;
ALTER TABLE invitation
  DROP CONSTRAINT invitation_is_site_admin_check,
  ALTER COLUMN is_site_admin DROP DEFAULT,
  ALTER COLUMN is_site_admin TYPE boolean USING (is_site_admin = 1),
  ALTER COLUMN is_site_admin SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM merge_check WHERE automatic NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in merge_check';
  END IF;
END $$;
ALTER TABLE merge_check
  DROP CONSTRAINT merge_check_automatic_check,
  ALTER COLUMN automatic DROP DEFAULT,
  ALTER COLUMN automatic TYPE boolean USING (automatic = 1),
  ALTER COLUMN automatic SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM merge_discussion WHERE resolved NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in merge_discussion';
  END IF;
END $$;
ALTER TABLE merge_discussion
  DROP CONSTRAINT merge_discussion_resolved_check,
  ALTER COLUMN resolved DROP DEFAULT,
  ALTER COLUMN resolved TYPE boolean USING (resolved = 1),
  ALTER COLUMN resolved SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM merge_queue_entry WHERE active NOT IN (0,1) OR batch_last NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in merge_queue_entry';
  END IF;
END $$;
ALTER TABLE merge_queue_entry
  DROP CONSTRAINT merge_queue_entry_active_check,
  ALTER COLUMN active DROP DEFAULT,
  ALTER COLUMN active TYPE boolean USING (active = 1),
  ALTER COLUMN active SET DEFAULT TRUE,
  DROP CONSTRAINT merge_queue_entry_batch_last_check,
  ALTER COLUMN batch_last DROP DEFAULT,
  ALTER COLUMN batch_last TYPE boolean USING (batch_last = 1),
  ALTER COLUMN batch_last SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM merge_queue_group WHERE ref_cleaned NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in merge_queue_group';
  END IF;
END $$;
ALTER TABLE merge_queue_group
  DROP CONSTRAINT merge_queue_group_ref_cleaned_check,
  ALTER COLUMN ref_cleaned DROP DEFAULT,
  ALTER COLUMN ref_cleaned TYPE boolean USING (ref_cleaned = 1),
  ALTER COLUMN ref_cleaned SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM merge_request WHERE draft NOT IN (0,1) OR workflow_event_pending NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in merge_request';
  END IF;
END $$;
ALTER TABLE merge_request
  DROP CONSTRAINT merge_request_draft_check,
  ALTER COLUMN draft DROP DEFAULT,
  ALTER COLUMN draft TYPE boolean USING (draft = 1),
  ALTER COLUMN draft SET DEFAULT FALSE,
  DROP CONSTRAINT merge_request_workflow_event_pending_check,
  ALTER COLUMN workflow_event_pending DROP DEFAULT,
  ALTER COLUMN workflow_event_pending TYPE boolean USING (workflow_event_pending = 1),
  ALTER COLUMN workflow_event_pending SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM merge_review_request WHERE pending NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in merge_review_request';
  END IF;
END $$;
ALTER TABLE merge_review_request
  DROP CONSTRAINT merge_review_request_pending_check,
  ALTER COLUMN pending DROP DEFAULT,
  ALTER COLUMN pending TYPE boolean USING (pending = 1),
  ALTER COLUMN pending SET DEFAULT TRUE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM notification_preferences WHERE email_enabled NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in notification_preferences';
  END IF;
END $$;
ALTER TABLE notification_preferences
  DROP CONSTRAINT notification_preferences_email_enabled_check,
  ALTER COLUMN email_enabled DROP DEFAULT,
  ALTER COLUMN email_enabled TYPE boolean USING (email_enabled = 1),
  ALTER COLUMN email_enabled SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM notification_subscription WHERE subscribed NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in notification_subscription';
  END IF;
END $$;
ALTER TABLE notification_subscription
  DROP CONSTRAINT notification_subscription_subscribed_check,
  ALTER COLUMN subscribed DROP DEFAULT,
  ALTER COLUMN subscribed TYPE boolean USING (subscribed = 1),
  ALTER COLUMN subscribed SET DEFAULT TRUE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM pipeline_call_expansion WHERE cancel_requested NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in pipeline_call_expansion';
  END IF;
END $$;
ALTER TABLE pipeline_call_expansion
  DROP CONSTRAINT pipeline_call_expansion_cancel_requested_check,
  ALTER COLUMN cancel_requested DROP DEFAULT,
  ALTER COLUMN cancel_requested TYPE boolean USING (cancel_requested = 1),
  ALTER COLUMN cancel_requested SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM pipeline_concurrency_slot WHERE admitted NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in pipeline_concurrency_slot';
  END IF;
END $$;
ALTER TABLE pipeline_concurrency_slot
  DROP CONSTRAINT pipeline_concurrency_slot_admitted_check,
  ALTER COLUMN admitted TYPE boolean USING (admitted = 1);

DO $$ BEGIN
  IF EXISTS (SELECT FROM pipeline_job WHERE allow_failure NOT IN (0,1) OR matrix_fail_fast NOT IN (0,1) OR requires_containers NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in pipeline_job';
  END IF;
END $$;
ALTER TABLE pipeline_job
  DROP CONSTRAINT pipeline_job_allow_failure_check,
  ALTER COLUMN allow_failure DROP DEFAULT,
  ALTER COLUMN allow_failure TYPE boolean USING (allow_failure = 1),
  ALTER COLUMN allow_failure SET DEFAULT FALSE,
  DROP CONSTRAINT pipeline_job_matrix_fail_fast_check,
  ALTER COLUMN matrix_fail_fast DROP DEFAULT,
  ALTER COLUMN matrix_fail_fast TYPE boolean USING (matrix_fail_fast = 1),
  ALTER COLUMN matrix_fail_fast SET DEFAULT FALSE,
  DROP CONSTRAINT pipeline_job_requires_containers_check,
  ALTER COLUMN requires_containers DROP DEFAULT,
  ALTER COLUMN requires_containers TYPE boolean USING (requires_containers = 1),
  ALTER COLUMN requires_containers SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM pipeline_provider_environment WHERE is_default NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in pipeline_provider_environment';
  END IF;
END $$;
ALTER TABLE pipeline_provider_environment
  DROP CONSTRAINT pipeline_provider_environment_is_default_check,
  ALTER COLUMN is_default TYPE boolean USING (is_default = 1);

DO $$ BEGIN
  IF EXISTS (SELECT FROM pipeline_provider WHERE paused NOT IN (0,1) OR revoked NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in pipeline_provider';
  END IF;
END $$;
ALTER TABLE pipeline_provider
  DROP CONSTRAINT pipeline_provider_paused_check,
  ALTER COLUMN paused DROP DEFAULT,
  ALTER COLUMN paused TYPE boolean USING (paused = 1),
  ALTER COLUMN paused SET DEFAULT FALSE,
  DROP CONSTRAINT pipeline_provider_revoked_check,
  ALTER COLUMN revoked DROP DEFAULT,
  ALTER COLUMN revoked TYPE boolean USING (revoked = 1),
  ALTER COLUMN revoked SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM pipeline_run WHERE cancel_requested NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in pipeline_run';
  END IF;
END $$;
ALTER TABLE pipeline_run
  DROP CONSTRAINT pipeline_run_cancel_requested_check,
  ALTER COLUMN cancel_requested DROP DEFAULT,
  ALTER COLUMN cancel_requested TYPE boolean USING (cancel_requested = 1),
  ALTER COLUMN cancel_requested SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM pipeline_schedule_config WHERE enabled NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in pipeline_schedule_config';
  END IF;
END $$;
ALTER TABLE pipeline_schedule_config
  DROP CONSTRAINT pipeline_schedule_config_enabled_check,
  ALTER COLUMN enabled DROP DEFAULT,
  ALTER COLUMN enabled TYPE boolean USING (enabled = 1),
  ALTER COLUMN enabled SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM pipeline_worker WHERE draining NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in pipeline_worker';
  END IF;
END $$;
ALTER TABLE pipeline_worker
  DROP CONSTRAINT pipeline_worker_draining_check,
  ALTER COLUMN draining DROP DEFAULT,
  ALTER COLUMN draining TYPE boolean USING (draining = 1),
  ALTER COLUMN draining SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM repository_deploy_key WHERE write_access NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in repository_deploy_key';
  END IF;
END $$;
ALTER TABLE repository_deploy_key
  DROP CONSTRAINT repository_deploy_key_write_access_check,
  ALTER COLUMN write_access DROP DEFAULT,
  ALTER COLUMN write_access TYPE boolean USING (write_access = 1),
  ALTER COLUMN write_access SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM repository_mirror WHERE active NOT IN (0,1) OR force_push NOT IN (0,1) OR prune NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in repository_mirror';
  END IF;
END $$;
ALTER TABLE repository_mirror
  DROP CONSTRAINT repository_mirror_active_check,
  ALTER COLUMN active TYPE boolean USING (active = 1),
  DROP CONSTRAINT repository_mirror_force_push_check,
  ALTER COLUMN force_push TYPE boolean USING (force_push = 1),
  DROP CONSTRAINT repository_mirror_prune_check,
  ALTER COLUMN prune TYPE boolean USING (prune = 1);

DO $$ BEGIN
  IF EXISTS (SELECT FROM repository WHERE pipeline_push_enabled NOT IN (0,1) OR ready NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in repository';
  END IF;
END $$;
ALTER TABLE repository
  DROP CONSTRAINT repository_pipeline_push_enabled_check,
  ALTER COLUMN pipeline_push_enabled DROP DEFAULT,
  ALTER COLUMN pipeline_push_enabled TYPE boolean USING (pipeline_push_enabled = 1),
  ALTER COLUMN pipeline_push_enabled SET DEFAULT FALSE,
  DROP CONSTRAINT repository_ready_check,
  ALTER COLUMN ready DROP DEFAULT,
  ALTER COLUMN ready TYPE boolean USING (ready = 1),
  ALTER COLUMN ready SET DEFAULT TRUE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM repository_release WHERE deleted NOT IN (0,1) OR draft NOT IN (0,1) OR prerelease NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in repository_release';
  END IF;
END $$;
ALTER TABLE repository_release
  DROP CONSTRAINT repository_release_deleted_check,
  ALTER COLUMN deleted DROP DEFAULT,
  ALTER COLUMN deleted TYPE boolean USING (deleted = 1),
  ALTER COLUMN deleted SET DEFAULT FALSE,
  DROP CONSTRAINT repository_release_draft_check,
  ALTER COLUMN draft DROP DEFAULT,
  ALTER COLUMN draft TYPE boolean USING (draft = 1),
  ALTER COLUMN draft SET DEFAULT TRUE,
  DROP CONSTRAINT repository_release_prerelease_check,
  ALTER COLUMN prerelease DROP DEFAULT,
  ALTER COLUMN prerelease TYPE boolean USING (prerelease = 1),
  ALTER COLUMN prerelease SET DEFAULT FALSE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM repository_webhook WHERE active NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in repository_webhook';
  END IF;
END $$;
ALTER TABLE repository_webhook
  DROP CONSTRAINT repository_webhook_active_check,
  ALTER COLUMN active DROP DEFAULT,
  ALTER COLUMN active TYPE boolean USING (active = 1),
  ALTER COLUMN active SET DEFAULT TRUE;

DO $$ BEGIN
  IF EXISTS (SELECT FROM "user" WHERE is_site_admin NOT IN (0,1)) THEN
    RAISE EXCEPTION 'Invalid boolean data in "user"';
  END IF;
END $$;
ALTER TABLE "user"
  DROP CONSTRAINT user_is_site_admin_check,
  ALTER COLUMN is_site_admin DROP DEFAULT,
  ALTER COLUMN is_site_admin TYPE boolean USING (is_site_admin = 1),
  ALTER COLUMN is_site_admin SET DEFAULT FALSE;

ALTER TABLE merge_discussion DROP CONSTRAINT merge_discussion_anchor_check,
  ADD CONSTRAINT merge_discussion_anchor_check CHECK (((anchor IS NULL) OR (anchor IS JSON)));

ALTER TABLE pipeline_attempt_report DROP CONSTRAINT pipeline_attempt_report_content_json_check,
  ADD CONSTRAINT pipeline_attempt_report_content_json_check CHECK (((content_json IS JSON) AND (octet_length(content_json) <= 4194304)));

ALTER TABLE pipeline_call_expansion DROP CONSTRAINT pipeline_call_expansion_inputs_json_check,
  ADD CONSTRAINT pipeline_call_expansion_inputs_json_check CHECK (((inputs_json IS JSON) AND (octet_length(inputs_json) <= 65535)));

ALTER TABLE pipeline_call_output DROP CONSTRAINT pipeline_call_output_outputs_json_check,
  ADD CONSTRAINT pipeline_call_output_outputs_json_check CHECK (((outputs_json IS JSON) AND (octet_length(outputs_json) <= 32768)));

ALTER TABLE pipeline_job_definition DROP CONSTRAINT pipeline_job_definition_definition_json_check,
  ADD CONSTRAINT pipeline_job_definition_definition_json_check CHECK (((definition_json IS JSON) AND (octet_length(definition_json) <= 1048576)));

ALTER TABLE pipeline_job_deployment DROP CONSTRAINT pipeline_job_deployment_variables_json_check,
  ADD CONSTRAINT pipeline_job_deployment_variables_json_check CHECK (((variables_json IS JSON) AND (octet_length(variables_json) <= 262144)));

ALTER TABLE pipeline_job_environment DROP CONSTRAINT pipeline_job_environment_environment_json_check,
  ADD CONSTRAINT pipeline_job_environment_environment_json_check CHECK ((environment_json IS JSON));

ALTER TABLE pipeline_matrix_expansion DROP CONSTRAINT pipeline_matrix_expansion_matrix_json_check,
  ADD CONSTRAINT pipeline_matrix_expansion_matrix_json_check CHECK (((matrix_json IS JSON) AND (octet_length(matrix_json) <= 65536)));

ALTER TABLE pipeline_provider DROP CONSTRAINT pipeline_provider_config_json_check,
  ADD CONSTRAINT pipeline_provider_config_json_check CHECK ((config_json IS JSON));

ALTER TABLE pipeline_provider DROP CONSTRAINT pipeline_provider_config_schema_check,
  ADD CONSTRAINT pipeline_provider_config_schema_check CHECK ((config_schema IS JSON));

ALTER TABLE pipeline_provider_environment DROP CONSTRAINT pipeline_provider_environment_environment_json_check,
  ADD CONSTRAINT pipeline_provider_environment_environment_json_check CHECK ((environment_json IS JSON));

ALTER TABLE pipeline_provider_environment DROP CONSTRAINT pipeline_provider_environment_labels_json_check,
  ADD CONSTRAINT pipeline_provider_environment_labels_json_check CHECK ((labels_json IS JSON));

ALTER TABLE pipeline_provider_environment DROP CONSTRAINT pipeline_provider_environment_release_json_check,
  ADD CONSTRAINT pipeline_provider_environment_release_json_check CHECK ((release_json IS JSON));

ALTER TABLE pipeline_run_deployment_snapshot DROP CONSTRAINT pipeline_run_deployment_snapshot_data_json_check,
  ADD CONSTRAINT pipeline_run_deployment_snapshot_data_json_check CHECK (((data_json IS JSON) AND (octet_length(data_json) <= 1048576)));

ALTER TABLE pipeline_run_saved_environment DROP CONSTRAINT pipeline_run_saved_environment_environment_json_check,
  ADD CONSTRAINT pipeline_run_saved_environment_environment_json_check CHECK ((environment_json IS JSON));

ALTER TABLE pipeline_run_saved_environment DROP CONSTRAINT pipeline_run_saved_environment_expanded_identity_json_check,
  ADD CONSTRAINT pipeline_run_saved_environment_expanded_identity_json_check CHECK ((expanded_identity_json IS JSON));

ALTER TABLE pipeline_worker DROP CONSTRAINT pipeline_worker_prepared_environments_json_check,
  ADD CONSTRAINT pipeline_worker_prepared_environments_json_check CHECK ((prepared_environments_json IS JSON));

ALTER TABLE pipeline_workflow_event DROP CONSTRAINT pipeline_workflow_event_payload_json_check,
  ADD CONSTRAINT pipeline_workflow_event_payload_json_check CHECK (((payload_json IS JSON) AND (octet_length(payload_json) <= 196608)));

ALTER TABLE repository_deployment_environment DROP CONSTRAINT repository_deployment_environment_reviewers_json_check,
  ADD CONSTRAINT repository_deployment_environment_reviewers_json_check CHECK (((reviewers_json IS JSON) AND (jsonb_typeof(reviewers_json::jsonb) = 'array'::text) AND (jsonb_array_length(reviewers_json::jsonb) <= 16)));

ALTER TABLE repository_ref_event DROP CONSTRAINT repository_ref_event_release_payload_check,
  ADD CONSTRAINT repository_ref_event_release_payload_check CHECK (((release_payload IS NULL) OR (release_payload IS JSON)));

DROP FUNCTION instr(text,text);
DROP FUNCTION json_valid(text);
DROP FUNCTION json_extract(text,text);
DROP FUNCTION json_type(text,text);
DROP FUNCTION json_type(text);
DROP FUNCTION json_set(text,text,json);
DROP FUNCTION json_each(text,text);
DROP FUNCTION json_array_length(text);
DROP FUNCTION max(bigint,bigint);
DROP FUNCTION min(bigint,bigint);

ALTER TABLE invitation ADD CONSTRAINT invitation_check2 CHECK ((((kind = 'root'::text) AND (is_site_admin = TRUE) AND (team_id IS NULL) AND (team_role IS NULL) AND (invited_by_user_id IS NULL)) OR ((kind = 'team_member'::text) AND (is_site_admin = FALSE) AND (team_id IS NOT NULL) AND (team_role = ANY (ARRAY['admin'::text, 'member'::text])) AND (invited_by_user_id IS NOT NULL))));

ALTER TABLE pipeline_provider_environment ADD CONSTRAINT pipeline_provider_environment_check CHECK (((current_environment_id IS NULL) OR ((current_environment_id <> id) AND (is_default = FALSE))));

ALTER TABLE repository_mirror ADD CONSTRAINT repository_mirror_check CHECK (((branch IS NULL) OR ((branch <> ''::text) AND (force_push = FALSE) AND (prune = FALSE))));
