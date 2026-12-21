///|
async test "delegated tokens cap expiry and remain scoped when the repository is removed" {
  @test_support.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    let parent = create_access_token(pool, alice, "issuer", "read", 1)
    let parent_id = access_tokens(pool, alice)[0].id
    let end : String = pool.with_client(client => {
      client
      .query_one(
        "UPDATE access_token SET expires_at=datetime('now', '+10 minutes') WHERE id=? RETURNING expires_at",
        params=[parent_id],
      )
      .get_name("expires_at")
    })
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let child = issue_repository_token(
      pool, parent, repo, "read delegate", "read", 60L,
    )
    assert_eq(child.expires_at, end)
    let (actor, bound) = authenticate_repository_token(
      pool,
      child.token,
      "read",
      repo,
    )
    assert_eq(actor.id, alice.id)
    assert_true(bound is Some(_))
    try
      ignore(authenticate_repository_token(pool, child.token, "write", repo))
    catch {
      @domain.Forbidden(..) => ()
      err => raise err
    } noraise {
      _ => fail("read delegate acquired write access")
    }
    try
      ignore(authenticate_git_token(pool, hash_token(child.token), write=false))
    catch {
      @domain.Unauthorized(..) => ()
      err => raise err
    } noraise {
      _ => fail("repository delegate authenticated for Git transport")
    }
    pool.with_client(client => {
      ignore(
        client.execute("DELETE FROM repository WHERE team_id=1 AND name='demo'"),
      )
      ignore(
        client.execute(
          "INSERT INTO repository(team_id,name,visibility) VALUES (1,'demo','private')",
        ),
      )
    })
    try
      ignore(authenticate_repository_token(pool, child.token, "read", repo))
    catch {
      @domain.Unauthorized(..) => ()
      err => raise err
    } noraise {
      _ => fail("deleted repository's credential worked on a replacement")
    }
    try ignore(authenticate_access_token(pool, child.token, "read")) catch {
      @domain.Unauthorized(..) => ()
      err => raise err
    } noraise {
      _ => fail("detached delegation became an account token")
    }
  })
}

///|
async test "upgrade schema 68 without changing existing account tokens" {
  @test_support.with_ssh_test_db(fresh=true, pool => {
    let alice = active_user_by_name(pool, "alice")
    let original = create_access_token(pool, alice, "existing", "read", 1)
    pool.with_client(client => {
      @test_support.revert_mirror_branch_schema(client)
      client.batch_execute(
        "ALTER TABLE pipeline_step DROP COLUMN started_at_ms; ALTER TABLE pipeline_step DROP COLUMN finished_at_ms; ALTER TABLE pipeline_job_attempt DROP COLUMN finished_at_ms; ALTER TABLE pipeline_run DROP COLUMN finished_at_ms; DROP TABLE delegated_access_token;",
      )
      client.batch_execute("UPDATE moonhub_schema SET version = 68")
    })
    @database.initialize_db(pool)
    @database.initialize_db(pool)
    @database.require_current_schema(pool)
    assert_eq(authenticate_access_token(pool, original, "read").id, alice.id)
  })
}

///|
async test "PostgreSQL schema 78 preserves credentials and authenticates under the write lock" {
  @test_support.with_ssh_test_db(fresh=true, pool => {
    let alice = active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let columns =
      #|SELECT table_name::text AS name FROM information_schema.columns
      #|WHERE table_schema=current_schema() AND column_name='last_used_at'
      #|AND table_name IN ('access_token','ssh_key','repository_deploy_key')
      #|ORDER BY table_name
    let key_tables = ["repository_deploy_key", "ssh_key"]
    pool.with_client(client => {
      assert_eq(
        (
          client
          .query_one("SELECT version FROM moonhub_schema")
          .get_name("version") : Int64),
        @database.database_schema_version,
      )
      assert_eq(
        client.query_all(columns).map(row => (row.get_name("name") : String)),
        key_tables,
      )
      @test_support.revert_pipeline_scheduling_schema(client)
      client.batch_execute(
        "ALTER TABLE access_token ADD COLUMN last_used_at TEXT; UPDATE moonhub_schema SET version=76",
      )
    })
    let parent = create_access_token(
      pool, alice, "issuer", "write,git:write", 1,
    )
    let child = issue_repository_token(pool, parent, repo, "child", "read", 10L)
    let revoked = create_access_token(pool, alice, "revoked", "read", 1)
    revoke_access_token(pool, alice, access_tokens(pool, alice)[0].id)
    pool.with_client(client => {
      client.batch_execute(
        "UPDATE access_token SET last_used_at='2026-09-01'; SELECT setval(pg_get_serial_sequence('access_token','id'),40)",
      )
    })
    @database.initialize_db(pool)
    @database.initialize_db(pool)
    @database.require_current_schema(pool)
    pool.with_client(client => {
      assert_eq(
        client.query_all(columns).map(row => (row.get_name("name") : String)),
        key_tables,
      )
      let row = client.query_one(
        "SELECT a.expires_at,p.permission_set,d.parent_token_id FROM access_token a JOIN delegated_access_token d ON d.token_id=a.id JOIN access_token p ON p.id=d.parent_token_id WHERE a.id=? AND p.token_hash=?",
        params=[child.id, hash_token(parent)],
      )
      assert_eq((row.get_name("expires_at") : String), child.expires_at)
      assert_eq((row.get_name("permission_set") : String), "write,git:write")
      @async.with_timeout(5000, () => {
        client.with_transaction(_ => {
          assert_eq(
            authenticate_access_token(pool, parent, "write").id,
            alice.id,
          )
          assert_true(authenticate_account_reader(pool, parent).1)
          assert_eq(
            authenticate_git_token(pool, hash_token(parent), write=true).id,
            alice.id,
          )
          assert_eq(
            authenticate_repository_token(pool, child.token, "read", repo).1,
            Some(@domain.RepositoryId::new(1L)),
          )
          try authenticate_access_token(pool, revoked, "read") catch {
            @domain.Unauthorized(_) => ()
            err => raise err
          } noraise {
            _ => fail("a revoked token authenticated after upgrade")
          }
        })
      })
    })
    ignore(create_access_token(pool, alice, "new", "read", 1))
    assert_eq(access_tokens(pool, alice)[0].id, 41L)
  })
}
