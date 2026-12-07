///|
async test "blob storage migration preserves legacy rows and journals cascade deletion" {
  @test_support.with_ssh_test_db(pool => {
    pool.with_client(client => {
      revert_comparison_schema(client)
      revert_team_membership_invitation_schema(client)
      client.batch_execute(
        (
          #|DROP TRIGGER pipeline_workflow_run_number_immutable;
          #|DROP TABLE pipeline_workflow_run_sequence;
          #|ALTER TABLE pipeline_run DROP COLUMN workflow_run_number;
          #|DROP VIEW pipeline_provider_job_routing;
          #|DROP VIEW pipeline_provider_job_environment;
          #|DROP VIEW pipeline_provider_job_routing_by_policy;
          #|DROP VIEW pipeline_provider_job_environment_by_policy;
          #|DROP VIEW pipeline_job_saved_runner_image;
          #|DROP VIEW pipeline_expanded_job_runner_identity;
          #|DROP TRIGGER pipeline_expanded_job_restore_saved_environment;
          #|DROP TRIGGER pipeline_job_restore_saved_environment;
          #|DROP TABLE pipeline_run_saved_environment;
          #|DROP TABLE pipeline_attempt_report;
          #|DROP TABLE branch_required_result;
          #|ALTER TABLE branch_required_check DROP COLUMN whole_workflow;
          #|DROP TABLE pipeline_artifact_api_capability;
          #|DROP TABLE pipeline_check_run;
          #|DROP TABLE pipeline_dependency_snapshot;
          #|DROP TABLE pipeline_dependency_runtime;
          #|DROP TABLE pipeline_dependency_grant;
          #|DROP TRIGGER pipeline_container_requirement_immutable;
          #|ALTER TABLE pipeline_job DROP COLUMN requires_containers;
          #|ALTER TABLE pipeline_secret_delivery DROP COLUMN source_environment_id;
          #|DROP TRIGGER pipeline_deployment_cancelled;
          #|DROP VIEW pipeline_deployment_admission;
          #|DROP TABLE pipeline_deployment_review;
          #|DROP TABLE pipeline_job_deployment;
          #|DROP TABLE pipeline_run_deployment_snapshot;
          #|DROP TABLE deployment_environment_secret;
          #|DROP TABLE deployment_environment_variable;
          #|DROP TABLE repository_deployment_environment;
          #|DROP TABLE pipeline_call_secret_hash;
          #|DROP TABLE pipeline_call_output;
          #|DROP TABLE pipeline_call_expansion;
          #|DROP VIEW pipeline_concurrency_live;
          #|DROP VIEW pipeline_run_schedule;
          #|DROP TABLE pipeline_concurrency_slot;
          #|CREATE TABLE pipeline_run_schedule(run_id INTEGER PRIMARY KEY REFERENCES pipeline_run(id) ON DELETE CASCADE,repository_id INTEGER NOT NULL REFERENCES repository(id) ON DELETE CASCADE,group_key TEXT NOT NULL COLLATE NOCASE,admitted INTEGER NOT NULL CHECK(admitted IN (0,1)));
          #|CREATE INDEX pipeline_concurrency_group ON pipeline_run_schedule(repository_id,group_key,admitted,run_id);
          #|DROP TABLE pipeline_run_reuse_source;
          #|DROP TABLE pipeline_matrix_expansion;
          #|DROP TABLE pipeline_job_definition;
          #|ALTER TABLE pipeline_job DROP COLUMN actual_conclusion;
          #|ALTER TABLE pipeline_job DROP COLUMN scheduling_error;
          #|ALTER TABLE pipeline_job DROP COLUMN allow_failure;
          #|DROP TRIGGER pipeline_completed_event;
          #|DROP TRIGGER pipeline_mr_lifecycle_event;
          #|DROP TRIGGER pipeline_run_workflow_event_immutable;
          #|DROP INDEX pipeline_run_workflow_event_unique;
          #|ALTER TABLE pipeline_run DROP COLUMN workflow_event_id;
          #|DROP TABLE pipeline_workflow_event;
          #|ALTER TABLE repository_ref_event DROP COLUMN release_payload;
          #|DROP TABLE pipeline_job_reuse;
          #|DROP TRIGGER pipeline_run_attempt_immutable;
          #|DROP INDEX pipeline_run_attempt_unique;
          #|ALTER TABLE pipeline_run DROP COLUMN public_run_id;
          #|ALTER TABLE pipeline_run DROP COLUMN run_attempt;
          #|ALTER TABLE repository_ref_event DROP COLUMN release_branch;
          #|DROP TRIGGER repository_transfer_name_guard;
          #|DROP TABLE repository_transfer;
          #|DROP VIEW pipeline_provider_job_group;
          #|DROP TABLE pipeline_job_runner_group;
          #|DROP TABLE pipeline_runner_group_repository;
          #|DROP TABLE pipeline_runner_group_provider;
          #|DROP TABLE pipeline_runner_group;
          #|DROP TABLE pipeline_job_environment;
          #|DROP TABLE pipeline_provider_environment;
          #|ALTER TABLE pipeline_provider DROP COLUMN environment_protocol;
          #|DROP TRIGGER pipeline_display_title_immutable;
          #|ALTER TABLE pipeline_run DROP COLUMN display_title;
          #|DROP TABLE pipeline_schedule_tick;
          #|DROP TABLE pipeline_schedule_config;
          #|DROP TRIGGER pipeline_artifact_storage_delete;
          #|DROP TABLE pipeline_blob_garbage;
          #|DROP TABLE pipeline_artifact_location;
          #|DROP TRIGGER attachment_storage_delete;
          #|DROP TABLE attachment_file_garbage;
          #|DROP TRIGGER repository_cleanup_name_guard;
          #|DROP TABLE repository_file_garbage;
          #|ALTER TABLE pipeline_worker DROP COLUMN isolation_revision;
          #|PRAGMA user_version=38;
          #|INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json)
          #|VALUES(1,1,(SELECT id FROM user LIMIT 1),'.github/workflows/build.yml','legacy','main','0000000000000000000000000000000000000000','refs/pipeline/legacy',1,'legacy','{}');
          #|INSERT INTO pipeline_job(run_id,job_key,ordinal,status) VALUES(1,'job',0,'queued');
          #|INSERT INTO pipeline_job_attempt(job_id,number,status) VALUES(1,1,'leased');
          #|INSERT INTO pipeline_artifact(repository_id,run_id,attempt_id,name,storage_key,state,size,digest,created_ms,expires_ms)
          #|VALUES(1,1,1,'legacy','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','ready',3,'legacy-digest',1,9999999999999);
        ),
      )
    })
    initialize_db(pool)
    initialize_db(pool)
    pool.with_client(client => {
      assert_eq(
        (
          client.query_one("PRAGMA user_version").get_name("user_version") :
          Int64),
        database_schema_version,
      )
      assert_true(
        client.query_all("SELECT * FROM pipeline_artifact_location").is_empty(),
      )
      assert_true(
        client.query_all("SELECT * FROM pipeline_blob_garbage").is_empty(),
      )
      let trigger = client.query_opt(
        "SELECT name FROM sqlite_master WHERE type='trigger' AND name='pipeline_artifact_storage_delete'",
      )
      assert_true(trigger is Some(_))
      assert_eq(
        (
          client
          .query_one("SELECT size FROM pipeline_artifact WHERE name='legacy'")
          .get_name("size") : Int64),
        3L,
      )
      ignore(client.execute("DELETE FROM pipeline_run WHERE id=1"))
      let intent = client.query_one(
        "SELECT location,key,kind FROM pipeline_blob_garbage",
      )
      assert_eq((intent.get_name("location") : String), "legacy-fs")
      assert_eq((intent.get_name("kind") : String), "namespace")
      assert_eq((intent.get_name("key") : String), "a".repeat(64))
      assert_true(client.query_all("PRAGMA foreign_key_check").is_empty())
    })
  })
}
