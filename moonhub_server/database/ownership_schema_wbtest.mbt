///|
async test "job outputs and latest releases enforce ownership on fresh and upgraded databases" {
  let parents =
    // language = SQL
    #|INSERT INTO pipeline_run (
    #|  id, repository_id, number, requested_by_user_id, workflow_path, workflow_name,
    #|  source_branch, commit_sha, source_ref, definition_version, workflow_source, definition_json
    #|) VALUES (1, 1, 1, 1, 'ci.yml', 'CI', 'main', repeat('a', 40), 'refs/ci/1', 10, '', '{}');
    #|INSERT INTO pipeline_job (id, run_id, job_key, ordinal, status)
    #|VALUES (1, 1, 'build', 0, 'waiting'), (2, 1, 'test', 1, 'waiting');
    #|INSERT INTO pipeline_job_attempt (id, job_id, number, status, conclusion, finished_at)
    #|VALUES (1, 1, 1, 'completed', 'success', '2026-01-01'),
    #|       (2, 2, 1, 'completed', 'success', '2026-01-01'),
    #|       (3, 1, 2, 'completed', 'success', '2026-01-02');
    #|INSERT INTO repository_release (id, repository_id, tag, commit_sha, source_ref, title, author_id)
    #|VALUES (1, 1, 'v1', repeat('a', 40), 'refs/tags/v1', 'First', 1),
    #|       (2, 2, 'other', repeat('b', 40), 'refs/tags/other', 'Other', 1),
    #|       (3, 1, 'v2', repeat('c', 40), 'refs/tags/v2', 'Second', 1);
  let wrong_job =
    // language = SQL
    #|INSERT INTO pipeline_job_output (job_id, attempt_id, outputs_json) VALUES (1, 2, '{}')
  let wrong_repo =
    // language = SQL
    #|INSERT INTO repository_release_latest (repository_id, release_id) VALUES (1, 2)
  let valid =
    // language = SQL
    #|INSERT INTO pipeline_job_output (job_id, attempt_id, outputs_json) VALUES (1, 1, '{}');
    #|INSERT INTO repository_release_latest (repository_id, release_id) VALUES (1, 1);
  let duplicate =
    // language = SQL
    #|INSERT INTO pipeline_job_output (job_id, attempt_id, outputs_json) VALUES (1, 3, '{}')
  let upsert =
    // language = SQL
    #|INSERT INTO repository_release_latest (repository_id, release_id) VALUES (1, 3)
    #|ON CONFLICT (repository_id) DO UPDATE SET release_id = excluded.release_id
    #|RETURNING release_id
  let remove_job =
    // language = SQL
    #|DELETE FROM pipeline_job WHERE id = 1;
  let remove_repo =
    // language = SQL
    #|DELETE FROM repository WHERE id = 1;
  let children =
    // language = SQL
    #|SELECT (SELECT count(*) FROM pipeline_job_output) AS outputs,
    #|       (SELECT count(*) FROM repository_release_latest) AS latest
  let mut fresh : Array[(String, String)] = []
  for version in [105L, 87L, 85L, 84L] {
    @db_test.with_ssh_test_db(fresh=true, legacy=version != 105L, pool => {
      pool.batch_execute(parents)
      match version {
        105L => fresh = schema_catalog(pool)
        87L =>
          initialize_db(
            pool,
            pr_ref_evidence=@db_test.fixture_pr_evidence(pool),
          )
        _ => migrate_ownership_fixture(pool, version, wrong_job, wrong_repo)
      }
      if version != 105L {
        assert_eq(schema_catalog(pool), fresh)
      }
      for sql in [wrong_job, wrong_repo] {
        try pool.execute(sql) catch {
          @pgclient.Database(detail) => assert_eq(detail.code, Some("23503"))
          err => raise err
        } noraise {
          _ => fail("accepted a mismatched owner")
        }
      }
      pool.batch_execute(valid)
      try pool.execute(duplicate) catch {
        @pgclient.Database(detail) => assert_eq(detail.code, Some("23505"))
        err => raise err
      } noraise {
        _ => fail("accepted duplicate output for a job")
      }
      assert_eq((pool.query_one(upsert).get_name("release_id") : Int64), 3L)
      pool.batch_execute(remove_job)
      let counts = pool.query_one(children)
      assert_eq((counts.get_name("outputs") : Int64), 0L)
      assert_eq((counts.get_name("latest") : Int64), 1L)
      pool.batch_execute(remove_repo)
      assert_eq((pool.query_one(children).get_name("latest") : Int64), 0L)
    })
  }
}

///|
/// Recreate the changed portion of schemas 84 and 85. Include an orphan predating
/// validation of the old release FK, without requiring superuser privileges.
async fn migrate_ownership_fixture(
  pool : Database,
  version : Int64,
  wrong_job : String,
  wrong_repo : String,
) -> Unit {
  let legacy =
    // language = SQL
    #|ALTER TABLE merge_request DROP COLUMN merged_by_user_id;
    #|ALTER TABLE pipeline_job_output
    #|  DROP CONSTRAINT pipeline_job_output_job_id_attempt_id_fkey,
    #|  ADD FOREIGN KEY (job_id) REFERENCES pipeline_job(id) ON DELETE CASCADE,
    #|  ADD FOREIGN KEY (attempt_id) REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE;
    #|ALTER TABLE pipeline_job_attempt DROP CONSTRAINT pipeline_job_attempt_job_id_id_key;
    #|ALTER TABLE repository_release_latest DROP CONSTRAINT repository_release_latest_repository_id_release_id_fkey;
    #|ALTER TABLE repository_release DROP CONSTRAINT repository_release_repository_id_id_key;
    #|INSERT INTO repository_release_latest (repository_id, release_id) VALUES (2, 404);
    #|ALTER TABLE repository_release_latest
    #|  ADD FOREIGN KEY (repository_id) REFERENCES repository(id) ON DELETE CASCADE,
    #|  ADD FOREIGN KEY (release_id) REFERENCES repository_release(id) ON DELETE CASCADE NOT VALID;
  let set_version =
    #|UPDATE moonhub_schema SET version = $1
  let routing_view =
    #|SELECT pg_get_viewdef('pipeline_provider_job_routing_by_policy'::regclass) AS definition
  let create_index =
    // language = SQL
    #|CREATE INDEX pipeline_run_repository ON pipeline_run(repository_id, number)
  let contents =
    // language = SQL
    #|SELECT (SELECT array_agg(attempt_id ORDER BY job_id)::text FROM pipeline_job_output) AS attempts,
    #|       (SELECT array_agg(release_id ORDER BY repository_id)::text FROM repository_release_latest) AS releases
  let repair =
    // language = SQL
    #|DELETE FROM repository_release_latest WHERE release_id = 404;
    #|ALTER TABLE repository_release_latest VALIDATE CONSTRAINT repository_release_latest_release_id_fkey;
    #|UPDATE repository_release_latest SET release_id = 1;
    #|UPDATE pipeline_job_output SET attempt_id = 1;
  let break_ddl =
    // language = SQL
    #|DROP INDEX pipeline_run_repository
  let clear =
    // language = SQL
    #|DELETE FROM pipeline_job_output;
    #|DELETE FROM repository_release_latest;
  let current_routing : String = pool
    .query_one(routing_view)
    .get_name("definition")
  if version == 84L {
    let legacy_routing =
      #|CREATE OR REPLACE VIEW pipeline_provider_job_routing_by_policy AS
      #|SELECT candidate.* FROM pipeline_provider_job_environment_by_policy candidate
    pool.batch_execute(legacy_routing)
  }
  let previous_routing : String = pool
    .query_one(routing_view)
    .get_name("definition")
  ignore(pool.execute(set_version, params=[version]))
  pool.batch_execute(legacy)
  pool.batch_execute(create_index)
  pool.batch_execute(wrong_job)
  pool.batch_execute(wrong_repo)
  try initialize_db(pool) catch {
    @domain.BadRequest(message~) => {
      assert_true(message.contains("pipeline_job_output=1"))
      assert_true(message.contains("repository_release_latest=2"))
    }
    err => raise err
  } noraise {
    _ => fail("migration accepted inconsistent ownership")
  }
  assert_eq(@db_test.schema_version(pool), version)
  let original = pool.query_one(contents)
  assert_eq((original.get_name("attempts") : String), "{2}")
  assert_eq((original.get_name("releases") : String), "{2,404}")
  pool.batch_execute(repair)
  pool.batch_execute(break_ddl)
  let before = schema_catalog(pool)
  try initialize_db(pool) catch {
    @pgclient.Database(detail) => assert_eq(detail.code, Some("42704"))
    err => raise err
  } noraise {
    _ => fail("missing schema 85 index should abort migration")
  }
  assert_eq(@db_test.schema_version(pool), version)
  assert_eq(schema_catalog(pool), before)
  assert_eq(
    (pool.query_one(routing_view).get_name("definition") : String),
    previous_routing,
  )
  pool.batch_execute(create_index)
  let evidence = @db_test.fixture_pr_evidence(pool)
  @async.with_task_group(group => {
    let ready : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
    let first = group.spawn(() => {
      ready.put(())
      initialize_db(pool, pr_ref_evidence=evidence)
    })
    ready.get()
    initialize_db(pool, pr_ref_evidence=evidence)
    first.wait()
  })
  assert_eq(@db_test.schema_version(pool), database_schema_version)
  let migrated = pool.query_one(contents)
  assert_eq((migrated.get_name("attempts") : String), "{1}")
  assert_eq((migrated.get_name("releases") : String), "{1}")
  assert_eq(
    (pool.query_one(routing_view).get_name("definition") : String),
    current_routing,
  )
  pool.batch_execute(clear)
}

///|
/// Compare logical definitions independently of fixture schema names, OIDs,
/// sequence positions and physical column order after ALTER TABLE.
async fn schema_catalog(pool : Database) -> Array[(String, String)] {
  let catalog =
    // language = SQL
    #|WITH relations AS (
    #|  SELECT oid, relname, relkind FROM pg_class WHERE relnamespace = current_schema()::regnamespace
    #|)
    #|SELECT name, replace(definition,current_schema() || '.','') AS definition FROM (
    #|SELECT 'column ' || c.relname || '.' || a.attname AS name,
    #|       json_build_array(format_type(a.atttypid,a.atttypmod), a.attnotnull,
    #|         a.attidentity, a.attgenerated, a.attcollation::regcollation::text,
    #|         pg_get_expr(d.adbin,d.adrelid))::text AS definition
    #|FROM relations c JOIN pg_attribute a ON a.attrelid=c.oid
    #|LEFT JOIN pg_attrdef d ON d.adrelid=c.oid AND d.adnum=a.attnum
    #|WHERE c.relkind IN ('r','v') AND a.attnum>0 AND NOT a.attisdropped
    #|UNION ALL
    #|SELECT 'constraint ' || c.relname || '.' || k.conname, pg_get_constraintdef(k.oid)
    #|FROM relations c JOIN pg_constraint k ON k.conrelid=c.oid
    #|UNION ALL
    #|SELECT 'index ' || relname, pg_get_indexdef(oid) FROM relations WHERE relkind='i'
    #|UNION ALL
    #|SELECT 'view ' || relname, pg_get_viewdef(oid) FROM relations WHERE relkind='v'
    #|UNION ALL
    #|SELECT 'trigger ' || c.relname || '.' || t.tgname, pg_get_triggerdef(t.oid)
    #|FROM relations c JOIN pg_trigger t ON t.tgrelid=c.oid WHERE NOT t.tgisinternal
    #|UNION ALL
    #|SELECT 'function ' || proname, pg_get_functiondef(oid) FROM pg_proc
    #|WHERE pronamespace=current_schema()::regnamespace
    #|UNION ALL
    #|SELECT 'sequence ' || c.relname, (to_jsonb(s) - 'seqrelid')::text
    #|FROM relations c JOIN pg_sequence s ON s.seqrelid=c.oid
    #|) definitions
    #|ORDER BY 1, 2
  pool
  .query_all(catalog)
  .map(row => (row.get_name("name"), row.get_name("definition")))
}
