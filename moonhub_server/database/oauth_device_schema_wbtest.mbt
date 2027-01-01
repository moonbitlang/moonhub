///|
async test "schema 89 installs moonhub-cli client and upgrades schema 88 cleanly" {
  let downgrade_sql =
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
    #|DROP TABLE oauth_authorization_code;
    #|ALTER TABLE "access_token" DROP COLUMN oauth_scopes;
    #|ALTER TABLE "access_token" DROP CONSTRAINT IF EXISTS access_token_permission_check;
    #|ALTER TABLE "access_token" ADD CONSTRAINT access_token_permission_check CHECK (permission IN ('read', 'write', 'execute', 'merge', 'ssh', 'git:write'));
    #|DROP TABLE pipeline_acceptance_report;
    #|ALTER TABLE merge_queue_group DROP COLUMN batch_members;
    #|DROP INDEX merge_queue_entry_stack_root_idx;
    #|ALTER TABLE merge_queue_entry DROP COLUMN queued_at, DROP COLUMN bisect_sequential, DROP COLUMN bisect_round, DROP COLUMN bisect_group_id, DROP COLUMN stack_root_entry_id, DROP COLUMN queue_target_branch;
    #|ALTER TABLE branch_rule DROP COLUMN queue_mode;
    #|ALTER TABLE merge_review DROP COLUMN carried_from_merge_base_sha, DROP COLUMN carried_from_commit_sha, DROP COLUMN review_patch_id;
    #|ALTER TABLE merge_request DROP COLUMN review_patch_id;
    #|ALTER TABLE branch_rule DROP COLUMN preserve_approvals_on_equivalent_rebase;
    #|CREATE OR REPLACE VIEW collaboration_access AS
    #|SELECT r.id AS repository_id, u.id AS user_id,
    #|       ((u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member'))) AS contributor
    #|FROM repository r JOIN "user" u ON u.status = 'active'
    #|LEFT JOIN team_member tm ON tm.team_id = r.team_id AND tm.user_id = u.id
    #|WHERE r.ready = TRUE AND (u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member') OR r.visibility = 'public');
    #|DROP TABLE repository_collaborator;
    #|DROP TABLE cas_xet_download_token; DROP TABLE cas_xet_xorb_session;
    #|DROP TABLE cas_xet_reconstruction; DROP TABLE cas_xet_chunk; DROP TABLE cas_xet_xorb;
    #|DROP TABLE cas_lfs_token; DROP TABLE cas_cleanup_intent; DROP TABLE cas_manifest;
    #|DROP TABLE cas_upload_session; DROP TABLE repo_lfs_object; DROP TABLE cas_object;
    #|DROP TABLE oauth_device_code; DROP TABLE oauth_client;
    #|UPDATE moonhub_schema SET version = 88;
  let client_sql =
    // language = SQL
    #|SELECT client_id, name, client_type, allowed_grants, max_scopes, enabled
    #|FROM oauth_client WHERE client_id = 'moonhub-cli'
  let bad_row_sql =
    // language = SQL
    #|INSERT INTO oauth_device_code
    #|  (client_id, device_code_hash, user_code_hash, device_name, scope, expires_days, status, expires_at)
    #|VALUES ('moonhub-cli', repeat('a', 64), repeat('b', 64), 'laptop', 'read,write', 30, 'approved', '2099-01-01 00:00:00')
  @db_test.with_ssh_test_db(fresh=true, pool => {
    assert_eq(@db_test.schema_version(pool), database_schema_version)
    let fresh = schema_catalog(pool)
    let c = pool.query_one(client_sql)
    assert_eq(
      (
        (c.get_name("client_id") : String),
        (c.get_name("name") : String),
        (c.get_name("client_type") : String),
        (c.get_name("allowed_grants") : String),
        (c.get_name("max_scopes") : String),
        (c.get_name("enabled") : Bool),
      ),
      (
        "moonhub-cli", "MoonHub CLI", "public", "device_code", "read,write,execute,merge,ssh",
        true,
      ),
    )
    try pool.execute(bad_row_sql) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
      err => raise err
    } noraise {
      _ => fail("accepted approved device code without user_id")
    }
    pool.batch_execute(downgrade_sql)
    // Schema 88 -> 89 must not require --pr-ref-evidence.
    initialize_db(pool)
    assert_eq(@db_test.schema_version(pool), database_schema_version)
    assert_eq(schema_catalog(pool), fresh)
  })
}
