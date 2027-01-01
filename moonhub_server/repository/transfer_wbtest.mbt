///|
async test "repository transfer excludes admitted Web readers and rejects scopes for reused names" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let source = @domain.parse_transport_repo("alice/demo.git")
    change_repository_visibility(
      pool, root, alice, source, 1L, "private", "public",
    )
    let scope = readable_repository_scope(pool, None, source)
    let transfer = () => {
      transfer_repository(
        pool,
        root,
        alice,
        source,
        scope.id.0,
        3L,
        source.path(),
      )
    }
    {
      let (reader, git_dir) = open_repository_read(pool, root, None, scope)
      defer reader.close()
      assert_eq(git_dir, source.git_dir(root))
      try transfer() catch {
        @domain.BadRequest(message~) =>
          assert_true(message.contains("Git read"))
        err => raise err
      } noraise {
        _ => fail("transfer moved a repository with an admitted Web reader")
      }
    }
    ignore(transfer())
    create_managed_repository(pool, root, source, "public", false)
    assert_true(readable_repository_scope(pool, None, source).id != scope.id)
    try open_repository_read(pool, root, None, scope) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      (reader, _) => {
        reader.close()
        fail("the original reader was admitted to the replacement repository")
      }
    }
  })
}

///|
async test "repository transfer preserves the Git history ID and data and switches namespace access" {
  @test_support.with_repository_test_data((pool, root) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let source : @domain.RepoId = { owner: "alice", name: "demo", }
    let target : @domain.RepoId = { owner: "bob", name: "demo", }
    let scope = repository_scope(pool, alice, source)
    let sha = @gitops.branch_sha(source.git_dir(root), "master")
    @db_test.seed_transfer_resources(pool)
    let moved = transfer_repository(
      pool,
      root,
      admin,
      source,
      scope.id.0,
      2L,
      source.path(),
    )
    assert_eq(moved.path(), target.path())
    assert_eq(repository_scope(pool, bob, target).id, scope.id)
    assert_eq(repository_scope(pool, bob, target).team_id, 2L)
    assert_false(can_read_repository(pool, Some(alice), target))
    assert_false(can_read_repository(pool, None, target))
    assert_false(can_read_repository(pool, Some(admin), source))
    assert_false(@fs.exists(source.git_dir(root)))
    assert_eq(@gitops.branch_sha(target.git_dir(root), "master"), sha)
    {
      for
        table in [
          "issue", "merge_request", "repository_release", "pipeline_run",
        ] {
        let row = @db_test.transferred_repository(pool, table)
        assert_eq((row.repository_id : Int64), scope.id.0)
      }
      let audit = @db_test.transfer_audit(pool)
      assert_eq((audit.actor_id : Int64), admin.id.0)
      assert_eq((audit.detail : String), "alice/demo -> bob/demo")
      assert_true(@db_test.transfer_count(pool) == 0)
    }
    create_managed_repository(pool, root, source, "private", false)
    assert_true(repository_scope(pool, alice, source).id != scope.id)
    assert_eq(@gitops.branch_sha(target.git_dir(root), "master"), sha)
  })
}

///|
async test "repository transfer refuses busy resources or a conflicting destination without overwriting files" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let source : @domain.RepoId = { owner: "alice", name: "demo", }
    let target : @domain.RepoId = { owner: "workshop", name: "demo", }
    let attempt = () => {
      transfer_repository(pool, root, alice, source, 1L, 3L, source.path())
    }
    let reader = repository_reader_lock(root, @domain.RepositoryId::new(1L))
    try attempt() catch {
      @domain.BadRequest(message~) => assert_true(message.contains("Git read"))
      err => raise err
    } noraise {
      _ => fail("transfer moved a repository with an admitted reader")
    }
    reader.close()
    @db_test.seed_active_merge(pool)
    try attempt() catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("merge is queued"))
      err => raise err
    } noraise {
      _ => fail("transfer moved a repository with a queued merge")
    }
    @db_test.replace_merge_with_team(pool)
    try attempt() catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("name is already taken"))
      err => raise err
    } noraise {
      _ => fail("transfer replaced a provisioning repository")
    }
    @db_test.replace_transfer_target(pool)
    try attempt() catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("files are still being deleted"))
      err => raise err
    } noraise {
      _ => fail("transfer used a path reserved for deletion")
    }
    @db_test.clear_repository_garbage(pool)
    @fs.mkdir(target.git_dir(root))
    let marker = "\{target.git_dir(root)}/keep"
    @fs.write_file(marker, "existing data")
    try attempt() catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("directory already exists"))
      err => raise err
    } noraise {
      _ => fail("transfer overwrote an unregistered directory")
    }
    assert_eq(@fs.read_file(marker).text(), "existing data")
    assert_eq(
      repository_scope(pool, alice, source).id,
      @domain.RepositoryId::new(1L),
    )
    assert_true(@fs.exists(source.git_dir(root)))
  })
}

///|
async test "repository transfer rechecks destination authorization after waiting on its lock" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let source : @domain.RepoId = { owner: "alice", name: "demo", }
    let target : @domain.RepoId = { owner: "workshop", name: "demo", }
    let lock = repository_write_lock(root, target)
    @async.with_task_group(group => {
      defer lock.close()
      let pending = group.spawn(() => {
        try
          transfer_repository(pool, root, alice, source, 1L, 3L, source.path())
        catch {
          @domain.Forbidden(_) => ()
          err => raise err
        } noraise {
          _ => fail("transfer accepted revoked destination permission")
        }
      })
      let source_lock = repository_lock_path(root, source)
      @async.with_timeout(5000, () => {
        while @gitops.try_file_lock(source_lock) is Some(available) {
          available.close()
          @async.sleep(10)
        }
      })
      @db_test.set_team_role(pool, 3L, @db_test.alice_id, "member")
      lock.close()
      pending.wait()
    })
    assert_false(@fs.exists(target.git_dir(root)))
    assert_eq(
      repository_scope(pool, alice, source).id,
      @domain.RepositoryId::new(1L),
    )
  })
}

///|
async test "repository transfer rolls back a Git move when the final database update fails" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let source : @domain.RepoId = { owner: "alice", name: "demo", }
    let target : @domain.RepoId = { owner: "workshop", name: "demo", }
    let sha = @gitops.branch_sha(source.git_dir(root), "master")
    @db_test.reject_transfer(pool)
    try
      transfer_repository(pool, root, alice, source, 1L, 3L, source.path())
    catch {
      err =>
        assert_true(
          @db_test.server_error_details(err).message.contains(
            "injected transfer failure",
          ),
        )
    } noraise {
      _ => fail("transfer ignored database update failure")
    }
    assert_eq(
      repository_scope(pool, alice, source).id,
      @domain.RepositoryId::new(1L),
    )
    assert_false(@fs.exists(target.git_dir(root)))
    assert_eq(@gitops.branch_sha(source.git_dir(root), "master"), sha)
    assert_true(@db_test.transfer_count(pool) == 0)
    assert_true(@db_test.repository_audit_count(pool) == 0)
  })
}

///|
async test "transfer recovery waits for the name lock and restores the source after an interrupted move" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let source : @domain.RepoId = { owner: "alice", name: "demo", }
    let target : @domain.RepoId = { owner: "workshop", name: "demo", }
    let sha = @gitops.branch_sha(source.git_dir(root), "master")
    @fs.mkdir("\{root}/workshop")
    let addresses : SshAddressConfig = {
      public_override: Some({ host: "example.org", port: 22, }),
      internal: None,
    }
    assert_eq(
      repository_details(pool, root, alice, source, addresses).state,
      Ready,
    )
    for moved in [false, true] {
      @db_test.begin_demo_transfer(pool)
      let pending = repository_details(pool, root, alice, source, addresses)
      assert_eq(pending.state, Transferring)
      assert_true(
        pending.clone_url.0 is None && pending.default_branch.0 is None,
      )
      if moved {
        @fs.rename(source.git_dir(root), target.git_dir(root), replace=false)
      }
      assert_false(can_read_repository(pool, Some(alice), source))
      assert_false(can_read_repository(pool, Some(alice), target))
      try
        create_managed_repository(pool, root, target, "private", false)
      catch {
        @domain.BadRequest(message~) =>
          assert_true(message.contains("unfinished transfer"))
        err => raise err
      } noraise {
        _ => fail("repository creation used a name reserved by a transfer")
      }
      let lock = repository_write_lock(root, target)
      ignore(recover_repository_transfers(pool, root))
      assert_false(can_read_repository(pool, Some(alice), source))
      lock.close()
      ignore(recover_repository_transfers(pool, root))
      let restored = repository_details(pool, root, alice, source, addresses)
      assert_eq(restored.state, Ready)
      assert_true(restored.clone_url.0 is Some(_))
      assert_eq(
        repository_scope(pool, alice, source).id,
        @domain.RepositoryId::new(1L),
      )
      assert_false(@fs.exists(target.git_dir(root)))
      assert_eq(@gitops.branch_sha(source.git_dir(root), "master"), sha)
    }
    create_managed_repository(pool, root, target, "private", false)
    assert_true(
      repository_scope(pool, alice, target).id != @domain.RepositoryId::new(1L),
    )
  })
}

///|
async test "cross-organization transfer clears team_repository, organization_secret_repository, and collaborators" {
  @test_support.with_repository_test_data((pool, root) => {
    let source = @test_support.move_demo_to_workshop(pool, root)
    let admin = @identity.active_user_by_name(pool, "admin")
    @db_test.seed_workshop_team_and_secret_bindings(pool, 1L)
    assert_eq(@db_test.repository_org_binding_counts(pool, 1L), (1L, 1L, 1L))
    let moved = transfer_repository(
      pool,
      root,
      admin,
      source,
      1L,
      4L,
      source.path(),
    )
    assert_eq(moved.path(), "squad/demo")
    assert_eq(@db_test.repository_org_binding_counts(pool, 1L), (0L, 0L, 0L))
    let audit = @db_test.transfer_audit(pool)
    assert_eq((audit.actor_id : Int64), admin.id.0)
    assert_true(audit.detail.contains("workshop/demo -> squad/demo"))
  })
}
