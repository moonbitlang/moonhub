///|
async test "PostgreSQL reference transactions preserve execution permissions with one connection" {
  guard @test_support.postgres_test_configured() else { return }
  @test_support.with_ssh_test_db(
    pool => {
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      pool.with_client(client => {
        ignore(
          client.execute(
            "UPDATE repository SET pipeline_push_enabled = 1 WHERE team_id = 1 AND name = 'demo'",
          ),
        )
      })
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
          ignore(
            client.execute(
              "UPDATE team_member SET role = ? WHERE team_id = 1 AND user_id = 1",
              params=[role],
            ),
          )
        })
        let actor = @identity.active_user_by_name(pool, name)
        assert_eq(actor.is_site_admin, name == "admin")
        let key = (index + 1).to_string().repeat(32)
        for phase in ["prepared", "committed"] {
          record_received_transaction(pool, actor, repo, key, phase, updates)
          pool.with_client(client => {
            let rows = client.query_all(
              "SELECT actor_id, new_sha, state FROM repository_ref_event WHERE source_key = ?",
              params=[key],
            )
            if name == "alice" && role == "member" {
              assert_true(rows.is_empty())
            } else {
              assert_eq(rows.length(), 1)
              assert_eq((rows[0].get_name("actor_id") : Int64), actor.id)
              assert_eq((rows[0].get_name("new_sha") : String), sha)
              assert_eq((rows[0].get_name("state") : String), phase)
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
      @test_support.ref_events(pool, repository_scope(pool, actor, repo)).is_empty(),
    )
    pool.with_client(client => {
      ignore(
        client.execute(
          "INSERT INTO team_member (team_id, user_id, role) VALUES (1, 2, 'member')",
        ),
      )
    })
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
      @test_support.ref_events(pool, repository_scope(pool, actor, repo)).is_empty(),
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
