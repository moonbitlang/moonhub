///|
async test "anonymous repository reads require public ready registration" {
  @db_test.with_ssh_test_db(pool => {
    let public_repo : @domain.RepoId = { owner: "alice", name: "public", }
    let private_repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    assert_true(can_read_repository(pool, None, public_repo))
    assert_true(!can_read_repository(pool, None, private_repo))
    assert_true(can_read_repository(pool, Some(alice), private_repo))
    assert_true(!can_read_repository(pool, Some(bob), private_repo))
    assert_true(can_read_repository(pool, Some(bob), public_repo))
    assert_true(!can_access_repository(pool, bob, public_repo, Write))
    assert_true(
      !can_read_repository(pool, None, { owner: "alice", name: "missing", }),
    )
    {
      let _ = @db_test.hide_public_repository(pool)
    }
    assert_true(!can_read_repository(pool, None, public_repo))
    {
      let _ = @db_test.make_public_repo_private(pool)
    }
    assert_true(!can_read_repository(pool, None, public_repo))
    {
      let _ = @db_test.restore_public_visibility(pool)
      @db_test.set_user_status(pool, @db_test.bob_id, "disabled")
    }
    assert_true(!can_read_repository(pool, Some(bob), public_repo))
  })
}

///|
async test "visible_repositories batches access checks and preserves disk order" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let admin = @identity.active_user_by_name(pool, "admin")
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()

    // Create disk bare repos for registered public and unregistered repos.
    let source = "\{root}/alice/demo.git"
    for path in ["\{root}/alice/public.git", "\{root}/alice/unregistered.git"] {
      let (code, out) = @process.collect_output_merged("git", [
        "clone", "--bare", "--no-hardlinks", "--quiet", source, path,
      ])
      assert_eq(code, 0, msg=out.text())
    }

    // Provision one public and one private ready repository under org `workshop`.
    ignore(
      enqueue_repository(pool, root, alice, workshop, "open", "public", ""),
    )
    ignore(
      enqueue_repository(pool, root, alice, workshop, "secret", "private", ""),
    )
    assert_true(run_next_repository_job(pool, root, None))
    assert_true(run_next_repository_job(pool, root, None))

    // Add an unready public repository that also has a bare directory on disk.
    let pending_public = enqueue_repository(
      pool, root, alice, workshop, "pending-public", "public", "",
    )
    let (p_code, p_out) = @process.collect_output_merged("git", [
      "init",
      "--bare",
      "--quiet",
      pending_public.git_dir(root),
    ])
    assert_eq(p_code, 0, msg=p_out.text())

    let expected_by_per_repo = async fn(
      actor : @domain.CurrentUser?,
    ) -> Array[String] {
      let out : Array[String] = []
      for repo in @gitops.list_repositories(root) {
        if can_read_repository(pool, actor, repo) {
          out.push(repo.path())
        }
      }
      out
    }

    assert_eq(visible_repositories(pool, root, None).map(r => r.path()), [
      "alice/public", "workshop/open",
    ])
    assert_eq(
      visible_repositories(pool, root, None).map(r => r.path()),
      expected_by_per_repo(None),
    )
    assert_eq(
      visible_repositories(pool, root, Some(alice)).map(r => r.path()),
      ["alice/demo", "alice/public", "workshop/open", "workshop/secret"],
    )
    assert_eq(
      visible_repositories(pool, root, Some(alice)).map(r => r.path()),
      expected_by_per_repo(Some(alice)),
    )
    assert_eq(visible_repositories(pool, root, Some(bob)).map(r => r.path()), [
      "alice/public", "workshop/open",
    ])
    assert_eq(
      visible_repositories(pool, root, Some(admin)).map(r => r.path()),
      ["alice/demo", "alice/public", "workshop/open", "workshop/secret"],
    )
    assert_eq(
      visible_repositories(pool, root, Some(admin)).map(r => r.path()),
      expected_by_per_repo(Some(admin)),
    )

    // Non-manager org member sees workshop/secret, still not alice/demo or pending-public.
    ignore(@db_test.grant_team_membership(pool, workshop.id, bob.id))
    assert_eq(visible_repositories(pool, root, Some(bob)).map(r => r.path()), [
      "alice/public", "workshop/open", "workshop/secret",
    ])
    assert_eq(
      visible_repositories(pool, root, Some(bob)).map(r => r.path()),
      expected_by_per_repo(Some(bob)),
    )

    // Disabled users lose read access even to public repositories.
    @db_test.set_user_status(pool, @db_test.bob_id, "disabled")
    assert_eq(visible_repositories(pool, root, Some(bob)).length(), 0)
  })
}

///|
async test "namespace_repositories filters by visibility, membership, readiness, and active user status" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let admin = @identity.active_user_by_name(pool, "admin")
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()

    ignore(
      enqueue_repository(pool, root, alice, workshop, "open", "public", ""),
    )
    ignore(
      enqueue_repository(pool, root, alice, workshop, "secret", "private", ""),
    )
    assert_true(run_next_repository_job(pool, root, None))
    assert_true(run_next_repository_job(pool, root, None))
    // Leave a third public repository unready.
    ignore(
      enqueue_repository(pool, root, alice, workshop, "pending", "public", ""),
    )

    // Managers see every repository in the namespace, including unready jobs.
    assert_eq(
      namespace_repositories(pool, Some(alice), workshop, true).map(r => r.name),
      ["open", "pending", "secret"],
    )
    // Anonymous and non-member viewers only see ready public repositories.
    assert_eq(
      namespace_repositories(pool, None, workshop, false).map(r => r.name),
      ["open"],
    )
    assert_eq(
      namespace_repositories(pool, Some(bob), workshop, false).map(r => r.name),
      ["open"],
    )
    // Site admins see all ready repositories even when can_manage is false.
    assert_eq(
      namespace_repositories(pool, Some(admin), workshop, false).map(r => r.name),
      ["open", "secret"],
    )
    // Org members see ready private + public repositories, excluding unready jobs.
    ignore(@db_test.grant_team_membership(pool, workshop.id, bob.id))
    assert_eq(
      namespace_repositories(pool, Some(bob), workshop, false).map(r => r.name),
      ["open", "secret"],
    )
    // Disabled users receive an empty list.
    @db_test.set_user_status(pool, @db_test.bob_id, "disabled")
    assert_eq(
      namespace_repositories(pool, Some(bob), workshop, false).length(),
      0,
    )
  })
}
