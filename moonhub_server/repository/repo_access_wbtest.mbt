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
async test "visible_repositories queries ready visible repositories in owner/name order without disk scans" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let admin = @identity.active_user_by_name(pool, "admin")
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()

    // Create an unregistered bare repo on disk; it must never leak into listings.
    let source = "\{root}/alice/demo.git"
    let out_result = @process.run(
      "git",
      [
        "clone",
        "--bare",
        "--no-hardlinks",
        "--quiet",
        source,
        "\{root}/alice/unregistered.git",
      ],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = out_result.exit_code
    assert_eq(code, 0, msg=out_result.stdout_text())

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
    let p_out_result = @process.run(
      "git",
      ["init", "--bare", "--quiet", pending_public.git_dir(root)],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let p_code = p_out_result.exit_code
    assert_eq(p_code, 0, msg=p_out_result.stdout_text())

    // `alice/public` is ready in DB even without a disk directory; it is listed consistently with `namespace_repositories`.
    assert_eq(visible_repositories(pool, None).map(r => r.path()), [
      "alice/public", "workshop/open",
    ])
    assert_eq(visible_repositories(pool, Some(alice)).map(r => r.path()), [
      "alice/demo", "alice/public", "workshop/open", "workshop/secret",
    ])
    assert_eq(visible_repositories(pool, Some(bob)).map(r => r.path()), [
      "alice/public", "workshop/open",
    ])
    assert_eq(visible_repositories(pool, Some(admin)).map(r => r.path()), [
      "alice/demo", "alice/public", "workshop/open", "workshop/secret",
    ])

    // Non-manager org member sees workshop/secret, still not alice/demo or pending-public.
    ignore(@db_test.grant_team_membership(pool, workshop.id, bob.id))
    assert_eq(visible_repositories(pool, Some(bob)).map(r => r.path()), [
      "alice/public", "workshop/open", "workshop/secret",
    ])

    // Disabled users lose read access even to public repositories.
    @db_test.set_user_status(pool, @db_test.bob_id, "disabled")
    assert_eq(visible_repositories(pool, Some(bob)).length(), 0)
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
