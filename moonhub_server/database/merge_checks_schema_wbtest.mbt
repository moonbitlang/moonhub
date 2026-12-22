///|
async test "baseline defaults MR checks and protects immutable pipeline snapshots" {
  // language = SQL
  let insert_user_sql =
    #|INSERT INTO "user" (id, name_key, display_name, password_hash)
    #|VALUES (1, 'test', 'Test', 'hash');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'test', 'Test', 'personal');
    #|
    #|INSERT INTO repository (id, team_id, name)
    #|VALUES (1, 1, 'repo');
    #|
    #|INSERT INTO branch_rule (repository_id, branch, required_approvals)
    #|VALUES (1, 'main', 1);
    #|
    #|INSERT INTO merge_request (
    #|  id,
    #|  repository_id,
    #|  number,
    #|  author_id,
    #|  title,
    #|  source_branch,
    #|  target_branch,
    #|  current_version
    #|)
    #|VALUES (1, 1, 1, 1, 'Existing', 'feature', 'main', 1);
    #|
    #|INSERT INTO merge_revision (merge_request_id, version, source_sha, target_sha, base_sha)
    #|VALUES (1, 1, 'source', 'target', 'base');
    #|
    #|INSERT INTO pipeline_run (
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
    #|    '.github/workflows/build.yml',
    #|    'Existing',
    #|    'main',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'refs/moonhub/pipelines/existing',
    #|    1,
    #|    'existing workflow',
    #|    '{}'
    #|  );
  // language = SQL
  let select_branch_rule_sql =
    #|SELECT required_approvals
    #|FROM branch_rule
  // language = SQL
  let select_run_check_id_sql =
    #|SELECT merge_check_id
    #|FROM pipeline_run
  // language = SQL
  let select_merge_request_sql =
    #|SELECT check_generation
    #|FROM merge_request
  // language = SQL
  let insert_branch_required_check_sql =
    #|INSERT INTO branch_required_check (repository_id, branch, workflow_path)
    #|VALUES (1, 'main', '.github/workflows/build.yml');
    #|
    #|INSERT INTO merge_check (id, merge_request_id, version, generation, workflow_path)
    #|VALUES (1, 1, 1, 1, '.github/workflows/build.yml');
    #|
    #|INSERT INTO pipeline_run (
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
    #|  definition_json,
    #|  merge_check_id
    #|)
    #|VALUES
    #|  (
    #|    1,
    #|    2,
    #|    1,
    #|    '.github/workflows/build.yml',
    #|    'MR check',
    #|    'feature',
    #|    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    #|    'refs/moonhub/pipelines/mr-1',
    #|    1,
    #|    'target workflow',
    #|    '{}',
    #|    1
    #|  );
    #|
    #|UPDATE merge_check
    #|SET run_number = 2,
    #|  state = 'queued'
    #|WHERE id = 1;
    #|
    #|UPDATE pipeline_run
    #|SET status = 'running'
    #|WHERE number = 2;
  // language = SQL
  let select_check_state_sql =
    #|SELECT state
    #|FROM merge_check
  // language = SQL
  let fail_run_sql =
    #|UPDATE pipeline_run
    #|SET status = 'completed',
    #|  conclusion = 'failure'
    #|WHERE number = 2
  // language = SQL
  let select_check_conclusion_sql =
    #|SELECT conclusion
    #|FROM merge_check
  // language = SQL
  let change_check_version_sql =
    #|UPDATE merge_check
    #|SET version = 2
  // language = SQL
  let change_check_generation_sql =
    #|UPDATE merge_check
    #|SET generation = 2
  // language = SQL
  let change_check_workflow_sql =
    #|UPDATE merge_check
    #|SET workflow_path = 'other'
  // language = SQL
  let unlink_check_sql =
    #|UPDATE pipeline_run
    #|SET merge_check_id = NULL
    #|WHERE number = 2
  // language = SQL
  let change_workflow_source_sql =
    #|UPDATE pipeline_run
    #|SET workflow_source = 'changed'
    #|WHERE number = 2
  // language = SQL
  let insert_merge_check_sql =
    #|INSERT INTO merge_check (merge_request_id, version, generation, workflow_path)
    #|VALUES (1, 1, 1, '.github/workflows/build.yml')
  // language = SQL
  let delete_branch_rule_sql =
    #|DELETE FROM branch_rule
  // language = SQL
  let select_branch_required_check_sql =
    #|SELECT *
    #|FROM branch_required_check
  // language = SQL
  let select_merge_check_sql =
    #|SELECT *
    #|FROM merge_check
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_user_sql)
    initialize_db(pool)
    assert_eq(
      (
        pool.query_one(select_branch_rule_sql).get_name("required_approvals") :
        Int64),
      1L,
    )
    assert_true(pool.query_all(select_branch_required_check_sql).is_empty())
    assert_true(
      (
        pool.query_one(select_run_check_id_sql).get_name("merge_check_id") :
        Int64?)
      is None,
    )
    assert_eq(
      (
        pool.query_one(select_merge_request_sql).get_name("check_generation") :
        Int64),
      1L,
    )
    pool.batch_execute(insert_branch_required_check_sql)
    assert_eq(
      (pool.query_one(select_check_state_sql).get_name("state") : String),
      "running",
    )
    ignore(pool.execute(fail_run_sql))
    assert_eq(
      (
        pool.query_one(select_check_conclusion_sql).get_name("conclusion") :
        String),
      "failure",
    )
    for
      sql in [
        change_check_version_sql, change_check_generation_sql, change_check_workflow_sql,
        unlink_check_sql, change_workflow_source_sql, insert_merge_check_sql,
      ] {
      try pool.execute(sql) catch {
        @pgclient.Database(_) => ()
        err => raise err
      } noraise {
        _ => fail("check identity constraint bypassed: " + sql)
      }
    }
    ignore(pool.execute(delete_branch_rule_sql))
    assert_true(pool.query_all(select_branch_required_check_sql).is_empty())
    assert_eq(pool.query_all(select_merge_check_sql).length(), 1)
    assert_true(@db_test.foreign_keys_valid(pool))
    assert_eq(
      (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
      database_schema_version,
    )
  })
}
