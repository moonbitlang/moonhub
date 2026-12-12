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
      ignore(
        authenticate_git_token(
          pool,
          hash_token(child.token),
          write=false,
          touch=false,
        ),
      )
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
  @test_support.with_ssh_test_db(pool => {
    let alice = active_user_by_name(pool, "alice")
    let original = create_access_token(pool, alice, "existing", "read", 1)
    pool.with_client(client => {
      @test_support.revert_mirror_branch_schema(client)
      client.batch_execute(
        "ALTER TABLE pipeline_step DROP COLUMN started_at_ms; ALTER TABLE pipeline_step DROP COLUMN finished_at_ms; ALTER TABLE pipeline_job_attempt DROP COLUMN finished_at_ms; ALTER TABLE pipeline_run DROP COLUMN finished_at_ms; DROP TABLE delegated_access_token;",
      )
      client.batch_execute(
        if @test_support.postgres_test_configured() {
          "UPDATE moonhub_schema SET version = 68"
        } else {
          "PRAGMA user_version = 68"
        },
      )
    })
    @database.initialize_db(pool)
    @database.initialize_db(pool)
    @database.require_current_schema(pool)
    assert_eq(authenticate_access_token(pool, original, "read").id, alice.id)
  })
}
