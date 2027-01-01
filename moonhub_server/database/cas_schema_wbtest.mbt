///|
async test "schema 98 installs org webhook triggers and upgrades schemas 89..97 cleanly" {
  let restore_webhook_triggers_sql =
    // language = SQL
    #|CREATE OR REPLACE FUNCTION mh_webhook_issue_activity() RETURNS trigger
    #|LANGUAGE plpgsql AS $$
    #|BEGIN
    #|  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
    #| SELECT r.id,'issue:' || NEW.id,'issue',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','issue','action',NEW.kind,
    #| 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'issue',json_build_object('number',CAST(resource.number AS TEXT),'title',resource.title,'body',resource.description,'state',resource.status,'edit_version',CAST(resource.edit_version AS TEXT)),'activity',json_build_object('id',CAST(NEW.id AS TEXT),'body',NEW.body))
    #| FROM issue resource
    #| JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
    #| LEFT JOIN "user" u ON u.id=NEW.actor_id
    #| WHERE resource.id=NEW.issue_id
    #| AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
    #|  RETURN NEW;
    #|END;
    #|$$;
    #|CREATE OR REPLACE FUNCTION mh_webhook_merge_activity() RETURNS trigger
    #|LANGUAGE plpgsql AS $$
    #|BEGIN
    #|  IF NEW.push_key IS NOT NULL THEN RETURN NEW; END IF;
    #|  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
    #| SELECT r.id,'mr:' || NEW.id,CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event',CASE WHEN NEW.kind IN ('approved','changes_requested','withdrawn') THEN 'review' ELSE 'merge_request' END,'action',NEW.kind,
    #| 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'title',resource.title,'body',resource.description,'state',resource.status,'draft',CAST(CASE resource.draft WHEN TRUE THEN 'true' ELSE 'false' END AS json),'merge_base_sha',resource.merge_base_sha,'source_branch',resource.source_branch,'target_branch',resource.target_branch,'merged_sha',resource.merged_sha,'source_sha',resource.head_sha,'target_sha',resource.target_sha),'activity',json_build_object('id',CAST(NEW.id AS TEXT),'body',NEW.body,'head_sha',resource.head_sha,'discussion_id',CAST(COALESCE(NEW.discussion_id,CASE WHEN NEW.kind='comment' OR (NEW.kind IN ('approved','changes_requested','withdrawn') AND trim(NEW.body) <> '') THEN NEW.id END) AS TEXT)))
    #| FROM merge_request resource
    #| JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
    #| LEFT JOIN "user" u ON u.id=NEW.actor_id
    #| WHERE resource.id=NEW.merge_request_id
    #| AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
    #|  RETURN NEW;
    #|END;
    #|$$;
    #|CREATE OR REPLACE FUNCTION mh_webhook_review_request() RETURNS trigger
    #|LANGUAGE plpgsql AS $$
    #|BEGIN
    #|  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
    #| SELECT r.id,'review:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,'review',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','review','action','review_requested',
    #| 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'head_sha',resource.head_sha),'reviewer_id',CAST(NEW.user_id AS TEXT))
    #| FROM merge_request resource
    #| JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
    #| LEFT JOIN "user" u ON u.id=NEW.requested_by
    #| WHERE resource.id=NEW.merge_request_id
    #| AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
    #|  RETURN NEW;
    #|END;
    #|$$;
    #|CREATE OR REPLACE FUNCTION mh_webhook_merge_push() RETURNS trigger
    #|LANGUAGE plpgsql AS $$
    #|BEGIN
    #|  IF (NEW.kind='merged') IS TRUE THEN
    #|    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
    #|   SELECT r.id,'merge-push:' || NEW.id,'push',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','push','action','updated',
    #|   'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),
    #|   'sender',json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key),
    #|   'ref','refs/heads/' || m.target_branch,'before',COALESCE(q.batch_base_sha,m.target_sha),'after',m.merged_sha)
    #|   FROM merge_request m
    #|   JOIN repository r ON r.id=m.repository_id JOIN team t ON t.id=r.team_id JOIN "user" u ON u.id=NEW.actor_id
    #|   LEFT JOIN merge_queue_entry q ON q.id=(SELECT MAX(e.id) FROM merge_queue_entry e JOIN merge_queue_group g ON g.entry_id=e.id WHERE e.merge_request_id=m.id AND g.state='merged' AND g.head_sha=m.merged_sha)
    #| WHERE (q.id IS NULL OR q.batch_last=TRUE) AND m.id=NEW.merge_request_id AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
    #|  END IF;
    #|  RETURN NEW;
    #|END;
    #|$$;
    #|CREATE OR REPLACE FUNCTION mh_webhook_review_rerequest() RETURNS trigger
    #|LANGUAGE plpgsql AS $$
    #|BEGIN
    #|  IF (NEW.generation<>OLD.generation) IS TRUE THEN
    #|    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
    #|   SELECT r.id,'review:' || NEW.merge_request_id || ':' || NEW.user_id || ':' || NEW.generation,'review',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','review','action','review_requested',
    #|   'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'merge_request',json_build_object('number',CAST(resource.number AS TEXT),'head_sha',resource.head_sha),'reviewer_id',CAST(NEW.user_id AS TEXT))
    #|   FROM merge_request resource
    #|   JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
    #|   LEFT JOIN "user" u ON u.id=NEW.requested_by
    #|   WHERE resource.id=NEW.merge_request_id
    #|   AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
    #|  END IF;
    #|  RETURN NEW;
    #|END;
    #|$$;
    #|CREATE OR REPLACE FUNCTION mh_webhook_pipeline_created() RETURNS trigger
    #|LANGUAGE plpgsql AS $$
    #|BEGIN
    #|  INSERT INTO webhook_event(repository_id,event_key,kind,payload)
    #| SELECT r.id,'run:' || NEW.id || ':' || NEW.status || ':' || COALESCE(NEW.conclusion,''),'workflow_run',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','workflow_run','action',NEW.status,
    #| 'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'run',json_build_object('number',CAST(resource.number AS TEXT),'workflow',resource.workflow_path,'branch',resource.source_branch,'sha',resource.commit_sha,'state',resource.status,'conclusion',resource.conclusion))
    #| FROM pipeline_run resource
    #| JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
    #| LEFT JOIN "user" u ON u.id=NEW.requested_by_user_id
    #| WHERE resource.id=NEW.id
    #| AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
    #|  RETURN NEW;
    #|END;
    #|$$;
    #|CREATE OR REPLACE FUNCTION mh_webhook_pipeline_state() RETURNS trigger
    #|LANGUAGE plpgsql AS $$
    #|BEGIN
    #|  IF (NEW.status<>OLD.status OR COALESCE(NEW.conclusion,'')<>COALESCE(OLD.conclusion,'')) IS TRUE THEN
    #|    INSERT INTO webhook_event(repository_id,event_key,kind,payload)
    #|   SELECT r.id,'run:' || NEW.id || ':' || NEW.status || ':' || COALESCE(NEW.conclusion,''),'workflow_run',json_build_object('schema_version',1,'occurred_at',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),'event','workflow_run','action',NEW.status,
    #|   'repository',json_build_object('id',CAST(r.id AS TEXT),'full_name',t.name_key || '/' || r.name),'sender',CASE WHEN u.id IS NULL THEN NULL ELSE json_build_object('id',CAST(u.id AS TEXT),'username',u.name_key) END,'run',json_build_object('number',CAST(resource.number AS TEXT),'workflow',resource.workflow_path,'branch',resource.source_branch,'sha',resource.commit_sha,'state',resource.status,'conclusion',resource.conclusion))
    #|   FROM pipeline_run resource
    #|   JOIN repository r ON r.id=resource.repository_id JOIN team t ON t.id=r.team_id
    #|   LEFT JOIN "user" u ON u.id=NEW.requested_by_user_id
    #|   WHERE resource.id=NEW.id
    #|   AND EXISTS(SELECT 1 FROM repository_webhook h WHERE h.repository_id=r.id AND h.active=TRUE);
    #|  END IF;
    #|  RETURN NEW;
    #|END;
    #|$$;
  let drop_meta_infra_sql =
    // language = SQL
    #|DROP TRIGGER IF EXISTS webhook_team_membership_change ON team_member;
    #|DROP TRIGGER IF EXISTS webhook_deployment_status_change ON pipeline_job_deployment;
    #|DROP TRIGGER IF EXISTS webhook_check_run_change ON pipeline_check_run;
    #|DROP TRIGGER IF EXISTS webhook_event_team_fanout ON webhook_event;
    #|DROP TRIGGER IF EXISTS team_webhook_event_deliveries ON team_webhook_event;
    #|DROP FUNCTION IF EXISTS mh_webhook_team_membership();
    #|DROP FUNCTION IF EXISTS mh_webhook_deployment_status();
    #|DROP FUNCTION IF EXISTS mh_webhook_check_run();
    #|DROP FUNCTION IF EXISTS mh_repo_event_to_team_webhook();
    #|DROP FUNCTION IF EXISTS mh_team_webhook_event_deliveries();
    #|DROP TABLE team_webhook_delivery;
    #|DROP TABLE team_webhook_event;
    #|DROP TABLE team_webhook;
    #|DROP TABLE team_secret;
  let drop_oauth_sso_sql =
    // language = SQL
    #|DROP TABLE oauth_authorization_code;
    #|ALTER TABLE "access_token" DROP COLUMN oauth_scopes;
    #|ALTER TABLE "access_token" DROP CONSTRAINT IF EXISTS access_token_permission_check;
    #|ALTER TABLE "access_token" ADD CONSTRAINT access_token_permission_check CHECK (permission IN ('read', 'write', 'execute', 'merge', 'ssh', 'git:write'));
  let drop_acceptance_sql =
    // language = SQL
    #|DROP TABLE pipeline_acceptance_report;
  let drop_queue_batch_sql =
    // language = SQL
    #|ALTER TABLE merge_queue_group DROP COLUMN batch_members;
    #|DROP INDEX merge_queue_entry_stack_root_idx;
    #|ALTER TABLE merge_queue_entry DROP COLUMN queued_at, DROP COLUMN bisect_sequential, DROP COLUMN bisect_round, DROP COLUMN bisect_group_id, DROP COLUMN stack_root_entry_id, DROP COLUMN queue_target_branch;
    #|ALTER TABLE branch_rule DROP COLUMN queue_mode;
  let drop_rebase_sql =
    // language = SQL
    #|ALTER TABLE merge_review DROP COLUMN carried_from_merge_base_sha, DROP COLUMN carried_from_commit_sha, DROP COLUMN review_patch_id;
    #|ALTER TABLE merge_request DROP COLUMN review_patch_id;
    #|ALTER TABLE branch_rule DROP COLUMN preserve_approvals_on_equivalent_rebase;
  let restore_view_sql =
    // language = SQL
    #|CREATE OR REPLACE VIEW collaboration_access AS
    #|SELECT r.id AS repository_id, u.id AS user_id,
    #|       ((u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member'))) AS contributor
    #|FROM repository r JOIN "user" u ON u.status = 'active'
    #|LEFT JOIN team_member tm ON tm.team_id = r.team_id AND tm.user_id = u.id
    #|WHERE r.ready = TRUE AND (u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member') OR r.visibility = 'public');
    #|DROP TABLE repository_collaborator;
  let drop_xet_sql =
    // language = SQL
    #|DROP TABLE cas_xet_download_token;
    #|DROP TABLE cas_xet_xorb_session;
    #|DROP TABLE cas_xet_reconstruction;
    #|DROP TABLE cas_xet_chunk;
    #|DROP TABLE cas_xet_xorb;
  let drop_cas_sql =
    // language = SQL
    #|DROP TABLE cas_lfs_token;
    #|DROP TABLE cas_cleanup_intent;
    #|DROP TABLE cas_manifest;
    #|DROP TABLE cas_upload_session;
    #|DROP TABLE repo_lfs_object;
    #|DROP TABLE cas_object;
  let downgrade_97_sql = restore_webhook_triggers_sql +
    "UPDATE moonhub_schema SET version = 97;"
  let downgrade_96_sql = restore_webhook_triggers_sql +
    drop_meta_infra_sql +
    "UPDATE moonhub_schema SET version = 96;"
  let downgrade_95_sql = restore_webhook_triggers_sql +
    drop_meta_infra_sql +
    drop_oauth_sso_sql +
    "UPDATE moonhub_schema SET version = 95;"
  let downgrade_94_sql = restore_webhook_triggers_sql +
    drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    "UPDATE moonhub_schema SET version = 94;"
  let downgrade_93_sql = restore_webhook_triggers_sql +
    drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    drop_queue_batch_sql +
    "UPDATE moonhub_schema SET version = 93;"
  let downgrade_92_sql = restore_webhook_triggers_sql +
    drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    drop_queue_batch_sql +
    drop_rebase_sql +
    "UPDATE moonhub_schema SET version = 92;"
  let downgrade_91_sql = restore_webhook_triggers_sql +
    drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    drop_queue_batch_sql +
    drop_rebase_sql +
    restore_view_sql +
    "UPDATE moonhub_schema SET version = 91;"
  let downgrade_90_sql = restore_webhook_triggers_sql +
    drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    drop_queue_batch_sql +
    drop_rebase_sql +
    restore_view_sql +
    drop_xet_sql +
    "UPDATE moonhub_schema SET version = 90;"
  let downgrade_89_sql = restore_webhook_triggers_sql +
    drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    drop_queue_batch_sql +
    drop_rebase_sql +
    restore_view_sql +
    drop_xet_sql +
    drop_cas_sql +
    "UPDATE moonhub_schema SET version = 89;"
  let bad_oid_sql =
    // language = SQL
    #|INSERT INTO cas_object
    #|  (storage_scope, oid, size, storage_location, storage_key, state, created_at, verified_at)
    #|VALUES ('repo_1', 'not-a-sha256', 10, 'legacy-fs', 'aa/bb', 'committed', 1, 1)
  @db_test.with_ssh_test_db(fresh=true, pool => {
    assert_eq(@db_test.schema_version(pool), database_schema_version)
    let fresh = schema_catalog(pool)
    try pool.execute(bad_oid_sql) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
      err => raise err
    } noraise {
      _ => fail("accepted invalid sha256 oid in cas_object")
    }
    for
      downgrade in [
        downgrade_97_sql, downgrade_96_sql, downgrade_95_sql, downgrade_94_sql, downgrade_93_sql,
        downgrade_92_sql, downgrade_91_sql, downgrade_90_sql, downgrade_89_sql,
      ] {
      pool.batch_execute(downgrade)
      initialize_db(pool)
      assert_eq(@db_test.schema_version(pool), database_schema_version)
      assert_eq(schema_catalog(pool), fresh)
    }
  })
}
