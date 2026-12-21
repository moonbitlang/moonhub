///|
async test "PostgreSQL reference transactions preserve execution permissions with one connection" {
  @db_test.with_ssh_test_db(
    pool => {
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      pool.with_client(client => ignore(@db_test.enable_push_pipeline(client)))
      let zero = "0".repeat(40)
      let sha = "a".repeat(40)
      let updates = "\{zero} \{sha} refs/heads/main"
      for
        index, (name, role) in [
          ("alice", "owner"),
          ("alice", "admin"),
          ("alice", "member"),
          ("admin", "member"),
        ] {
        pool.with_client(client => {
          @db_test.set_team_role(client, 1L, @db_test.alice_id, role)
        })
        let actor = @identity.active_user_by_name(pool, name)
        assert_eq(actor.is_site_admin, name == "admin")
        let key = (index + 1).to_string().repeat(32)
        for phase in ["prepared", "committed"] {
          record_received_transaction(pool, actor, repo, key, phase, updates)
          pool.with_client(client => {
            let rows = @db_test.ref_events_for_source(client, key)
            if name == "alice" && role == "member" {
              assert_true(rows.is_empty())
            } else {
              assert_eq(rows.length(), 1)
              assert_eq((rows[0].actor_id : Int64), actor.id.0)
              assert_eq((rows[0].new_sha : String), sha)
              assert_eq((rows[0].state : String), phase)
            }
          })
        }
      }
    },
    connections=1,
  )
}

///|
async test "reference transaction ignores deletes noops and unauthorized auto execution" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    set_pipeline_push_enabled(pool, root, actor, repo, true)
    let sha = @gitops.branch_sha(repo.git_dir(root), "master")
    let zero = "0".repeat(40)
    for
      line in [
        "\{sha} \{zero} refs/heads/master",
        "\{sha} \{sha} refs/heads/master",
        "ref:refs/heads/master ref:refs/heads/main HEAD",
      ] {
      record_received_transaction(
        pool,
        actor,
        repo,
        "a".repeat(32),
        "prepared",
        line,
      )
    }
    assert_true(
      @db_test.ref_events(pool, repository_scope(pool, actor, repo).id).is_empty(),
    )
    pool.with_client(client => ignore(@db_test.add_bob_to_alice(client)))
    let contributor = @identity.active_user_by_name(pool, "bob")
    record_received_transaction(
      pool,
      contributor,
      repo,
      "b".repeat(32),
      "prepared",
      "\{zero} \{sha} refs/heads/new",
    )
    assert_true(
      @db_test.ref_events(pool, repository_scope(pool, actor, repo).id).is_empty(),
    )
    try set_pipeline_push_enabled(pool, root, contributor, repo, false) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("member changed automatic execution settings")
    }
  })
}

///|
async test "ambiguous prepared refs block new writes instead of inventing a successful push" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    set_pipeline_push_enabled(pool, root, actor, repo, true)
    let sha = @gitops.branch_sha(repo.git_dir(root), "master")
    record_received_transaction(
      pool,
      actor,
      repo,
      "a".repeat(32),
      "prepared",
      "\{"b".repeat(40)} \{"c".repeat(40)} refs/heads/master",
    )
    try
      with_repository_write(
        pool,
        root,
        actor,
        repository_scope(pool, actor, repo),
        (_, _) => {
          fail("entered write while recovery was ambiguous")
          ()
        },
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("unconfirmed push event"))
      err => raise err
    } noraise {
      _ => fail("accepted ambiguous event")
    }
    assert_eq(@gitops.branch_sha(repo.git_dir(root), "master"), sha)
  })
}
