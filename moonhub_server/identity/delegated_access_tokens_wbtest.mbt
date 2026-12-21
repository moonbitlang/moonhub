///|
async test "delegated tokens cap expiry and remain scoped when the repository is removed" {
  @db_test.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    let parent = create_access_token(pool, alice, "issuer", "read", 1)
    let parent_id = access_tokens(pool, alice)[0].id
    let end : String = pool.with_client(client => {
      @db_test.extend_token_expiry(client, parent_id)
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
      ignore(@db_test.delete_team_demo(client))
      ignore(@db_test.seed_private_demo(client))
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
  @db_test.with_ssh_test_db(fresh=true, pool => {
    let alice = active_user_by_name(pool, "alice")
    let original = create_access_token(pool, alice, "existing", "read", 1)
    pool.with_client(client => {
      @db_test.revert_mirror_branch_schema(client)
      @db_test.revert_step_timing_schema(client)
      @db_test.set_schema_68(client)
    })
    @database.initialize_db(pool)
    @database.initialize_db(pool)
    @database.require_current_schema(pool)
    assert_eq(authenticate_access_token(pool, original, "read").id, alice.id)
  })
}

///|
async test "PostgreSQL schema 78 preserves credentials and authenticates under the write lock" {
  @db_test.with_ssh_test_db(fresh=true, pool => {
    let alice = active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let key_tables = ["repository_deploy_key", "ssh_key"]
    pool.with_client(client => {
      assert_eq(
        (@db_test.schema_version(client) : Int64),
        @database.database_schema_version,
      )
      assert_eq(
        @db_test.last_used_tables(client).map(row => (row.name : String)),
        key_tables,
      )
      @db_test.revert_pipeline_scheduling_schema(client)
      @db_test.revert_token_usage_schema(client)
    })
    let parent = create_access_token(
      pool, alice, "issuer", "write,git:write", 1,
    )
    let child = issue_repository_token(pool, parent, repo, "child", "read", 10L)
    let revoked = create_access_token(pool, alice, "revoked", "read", 1)
    revoke_access_token(pool, alice, access_tokens(pool, alice)[0].id)
    pool.with_client(client => @db_test.seed_legacy_token_usage(client))
    @database.initialize_db(pool)
    @database.initialize_db(pool)
    @database.require_current_schema(pool)
    pool.with_client(client => {
      assert_eq(
        @db_test.last_used_tables(client).map(row => (row.name : String)),
        key_tables,
      )
      let row = @db_test.delegation_details(
        client,
        child.id,
        hash_token(parent),
      )
      assert_eq((row.expires_at : String), child.expires_at)
      assert_eq((row.permission_set : String), "write,git:write")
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
