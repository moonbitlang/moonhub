///|
async test "schema 97 installs meta-infra/oauth-sso/acceptance-report/queue-batch/rebase-approval/collaborators/Xet/CAS tables and upgrades schemas 89..96 cleanly" {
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
  let downgrade_96_sql = drop_meta_infra_sql +
    "UPDATE moonhub_schema SET version = 96;"
  let downgrade_95_sql = drop_meta_infra_sql +
    drop_oauth_sso_sql +
    "UPDATE moonhub_schema SET version = 95;"
  let downgrade_94_sql = drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    "UPDATE moonhub_schema SET version = 94;"
  let downgrade_93_sql = drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    drop_queue_batch_sql +
    "UPDATE moonhub_schema SET version = 93;"
  let downgrade_92_sql = drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    drop_queue_batch_sql +
    drop_rebase_sql +
    "UPDATE moonhub_schema SET version = 92;"
  let downgrade_91_sql = drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    drop_queue_batch_sql +
    drop_rebase_sql +
    restore_view_sql +
    "UPDATE moonhub_schema SET version = 91;"
  let downgrade_90_sql = drop_meta_infra_sql +
    drop_oauth_sso_sql +
    drop_acceptance_sql +
    drop_queue_batch_sql +
    drop_rebase_sql +
    restore_view_sql +
    drop_xet_sql +
    "UPDATE moonhub_schema SET version = 90;"
  let downgrade_89_sql = drop_meta_infra_sql +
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
        downgrade_96_sql, downgrade_95_sql, downgrade_94_sql, downgrade_93_sql, downgrade_92_sql,
        downgrade_91_sql, downgrade_90_sql, downgrade_89_sql,
      ] {
      pool.batch_execute(downgrade)
      initialize_db(pool)
      assert_eq(@db_test.schema_version(pool), database_schema_version)
      assert_eq(schema_catalog(pool), fresh)
    }
  })
}
