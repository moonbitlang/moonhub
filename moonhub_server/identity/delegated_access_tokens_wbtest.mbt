///|
async test "delegated tokens cap expiry and remain scoped when the repository is removed" {
  @db_test.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    let parent = create_access_token(pool, alice, "issuer", "read", 1)
    let parent_id = access_tokens(pool, alice)[0].id
    let end : String = @db_test.extend_token_expiry(pool, parent_id)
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
    {
      ignore(@db_test.delete_team_demo(pool))
      ignore(@db_test.seed_private_demo(pool))
    }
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
async test "PostgreSQL schema 84 preserves credentials and authenticates during a write" {
  @db_test.with_ssh_test_db(fresh=true, pool => {
    let alice = active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let key_tables = ["repository_deploy_key", "ssh_key"]
    {
      assert_eq(
        (@db_test.schema_version(pool) : Int64),
        @database.database_schema_version,
      )
      assert_eq(
        @db_test.last_used_tables(pool).map(row => (row.name : String)),
        key_tables,
      )
    }
    let parent = create_access_token(
      pool, alice, "issuer", "write,git:write", 1,
    )
    let child = issue_repository_token(pool, parent, repo, "child", "read", 10L)
    let revoked = create_access_token(pool, alice, "revoked", "read", 1)
    revoke_access_token(pool, alice, access_tokens(pool, alice)[0].id)
    @db_test.advance_token_sequence(pool)
    @database.initialize_db(pool)
    @database.initialize_db(pool)
    @database.require_current_schema(pool)
    {
      assert_eq(
        @db_test.last_used_tables(pool).map(row => (row.name : String)),
        key_tables,
      )
      let row = @db_test.delegation_details(pool, child.id, hash_token(parent))
      assert_eq((row.expires_at : String), child.expires_at)
      assert_eq((row.permission_set : String), "write,git:write")
      @async.with_timeout(5000, () => {
        pool.with_transaction(tx => {
          tx.lock(Schedule(1L))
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
    }
    ignore(create_access_token(pool, alice, "new", "read", 1))
    assert_eq(access_tokens(pool, alice)[0].id, 41L)
  })
}

///|
async test "ordinary and delegated issuers serialize only the same user's quota" {
  for delegated in 0..<3 {
    @db_test.with_ssh_test_db(pool => {
      let alice = active_user_by_name(pool, "alice")
      let bob = active_user_by_name(pool, "bob")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let parents = [
        for i in 0..<19 => {
          create_access_token(pool, alice, i.to_string(), "read", 1)
        }
      ]
      @async.with_task_group(group => {
        let tasks = pool.with_transaction(tx => {
          tx.lock(AccessTokenQuota(alice.id.0))
          let tasks = [
            for i in 0..<2 => {
              group.spawn(() => {
                try {
                  if i < delegated {
                    ignore(
                      issue_repository_token(
                        pool,
                        parents[i],
                        repo,
                        "child",
                        "read",
                        60L,
                      ),
                    )
                  } else {
                    ignore(
                      create_access_token(pool, alice, "ordinary", "read", 1),
                    )
                  }
                  true
                } catch {
                  @domain.BadRequest(message~) => {
                    assert_eq(
                      message, "revoke an existing token before creating another",
                    )
                    false
                  }
                  err => raise err
                }
              })
            }
          ]
          @async.with_timeout(4000, () => {
            while @db_test.blocked_writers(tx) < 2L {
              @async.pause()
            }
            ignore(create_access_token(pool, bob, "independent", "read", 1))
          })
          tasks
        })
        assert_true(tasks[0].wait() != tasks[1].wait())
      })
      assert_eq(
        pool.with_transaction(tx => @queries.count_active_tokens(tx, alice.id)),
        20L,
      )
    })
  }
}
