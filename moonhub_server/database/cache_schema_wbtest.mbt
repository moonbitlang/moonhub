///|
async test "baseline defaults artifact kind and protects cache scope" {
  let insert_user_sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash)
    #|VALUES (1, 'legacy', 'Legacy', 'hash');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'legacy', 'Legacy', 'personal');
    #|
    #|INSERT INTO repository (id, team_id, name, visibility)
    #|VALUES (1, 1, 'repo', 'private');
    #|
    #|INSERT INTO pipeline_run (
    #|  id,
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
    #|    1,
    #|    '.github/workflows/ci.yml',
    #|    'Old',
    #|    'main',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'refs/moonhub/pipelines/old',
    #|    2,
    #|    'source',
    #|    '{}'
    #|  );
    #|
    #|INSERT INTO pipeline_job (id, run_id, job_key, ordinal, status)
    #|VALUES (1, 1, 'build', 0, 'queued');
    #|
    #|INSERT INTO pipeline_job_attempt (id, job_id, number, status)
    #|VALUES (1, 1, 1, 'running');
    #|
    #|INSERT INTO pipeline_artifact (
    #|  id,
    #|  repository_id,
    #|  run_id,
    #|  attempt_id,
    #|  name,
    #|  storage_key,
    #|  state,
    #|  size,
    #|  digest,
    #|  created_ms,
    #|  expires_ms
    #|)
    #|VALUES (1, 1, 1, 1, 'bundle', 'key', 'ready', 7, 'digest', 1, 999999);
  let select_pipeline_artifact_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_artifact
    #|WHERE id = 1
  let select_pipeline_cache_scope_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_cache_scope
  let insert_pipeline_cache_scope_sql =
    // language = SQL
    #|INSERT INTO pipeline_cache_scope
    #|VALUES (1, 'refs/heads/main', '', 'refs/heads/main')
  let update_pipeline_cache_scope_sql =
    // language = SQL
    #|UPDATE pipeline_cache_scope
    #|SET scope = 'refs/heads/other'
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_user_sql)
    initialize_db(pool)
    let row = pool.query_one(select_pipeline_artifact_sql)
    assert_eq((row.get_name("kind") : String), "artifact")
    assert_eq((row.get_name("name") : String), "bundle")
    assert_eq((row.get_name("size") : Int64), 7L)
    assert_eq((row.get_name("digest") : String), "digest")
    assert_true(pool.query_all(select_pipeline_cache_scope_sql).is_empty())
    ignore(pool.execute(insert_pipeline_cache_scope_sql))
    let immutable = try {
      ignore(pool.execute(update_pipeline_cache_scope_sql))
      false
    } catch {
      _ => true
    }
    assert_true(immutable)
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
