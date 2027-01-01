///|
async test "repository visibility changes enforce managers and current state" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let admin = @identity.active_user_by_name(pool, "admin")
    let repo = @test_support.move_demo_to_workshop(pool, root)
    let settings = repository_settings(pool, alice, repo)
    assert_eq(settings.visibility, "private")
    assert_false(can_read_repository(pool, None, repo))
    try repository_settings(pool, bob, repo) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("outsider accessed settings")
    }
    change_repository_visibility(
      pool,
      root,
      admin,
      repo,
      settings.scope.id.0,
      "private",
      "public",
    )
    assert_true(can_read_repository(pool, None, repo))
    try
      change_repository_visibility(
        pool,
        root,
        alice,
        repo,
        settings.scope.id.0,
        "private",
        "public",
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("visibility has changed"))
      err => raise err
    } noraise {
      _ => fail("accepted stale visibility")
    }
    for role in ["member", "admin", "owner"] {
      @db_test.add_team_member(pool, 3L, @db_test.bob_id.0, role)
      if role == "admin" || role == "owner" {
        assert_eq(repository_settings(pool, bob, repo).visibility, "public")
      } else {
        try repository_settings(pool, bob, repo) catch {
          @domain.Forbidden(_) => ()
          err => raise err
        } noraise {
          _ => fail("non-manager accessed settings")
        }
      }
    }
    change_repository_visibility(
      pool,
      root,
      alice,
      repo,
      settings.scope.id.0,
      "public",
      "private",
    )
    assert_false(can_read_repository(pool, None, repo))
    for (previous, target) in [("private", "private"), ("private", "unknown")] {
      try
        change_repository_visibility(
          pool,
          root,
          alice,
          repo,
          settings.scope.id.0,
          previous,
          target,
        )
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted invalid transition")
      }
    }
  })
}

///|
async test "waiting settings writes recheck identity and authorization" {
  for action in ["visibility", "delete"] {
    @test_support.with_repository_test_data((pool, root) => {
      let alice = @identity.active_user_by_name(pool, "alice")
      let repo = @test_support.move_demo_to_workshop(pool, root)
      for mode in ["permission", "identity"] {
        let settings = repository_settings(pool, alice, repo)
        let lock = repository_write_lock(root, repo)
        @async.with_task_group(group => {
          let waiting = group.spawn(() => {
            try {
              if action == "visibility" {
                change_repository_visibility(
                  pool,
                  root,
                  alice,
                  repo,
                  settings.scope.id.0,
                  "private",
                  "public",
                )
              } else {
                delete_repository(
                  pool,
                  root,
                  alice,
                  repo,
                  settings.scope.id.0,
                  repo.path(),
                )
              }
            } catch {
              @domain.Forbidden(_) | @domain.BadRequest(_) => ()
              err => raise err
            } noraise {
              _ => fail("waiting operation skipped revalidation")
            }
          })
          @async.sleep(50)
          if mode == "permission" {
            @db_test.set_team_role(pool, 3L, @db_test.alice_id, "member")
          } else {
            @db_test.replace_demo(pool, namespace_id=3L)
          }
          lock.close()
          waiting.wait()
        })
        @db_test.set_team_role(pool, 3L, @db_test.alice_id, "owner")
        assert_eq(repository_settings(pool, alice, repo).visibility, "private")
      }
    })
  }
}

///|
async test "deletion rejects unfinished Actions syncing mirrors and sending webhooks" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    @db_test.seed_blocking_run(pool)
    for label in ["Actions", "mirror", "webhook"] {
      try delete_repository(pool, root, alice, repo, 1L, repo.path()) catch {
        @domain.BadRequest(message~) => assert_true(message.contains(label))
        err => raise err
      } noraise {
        _ => fail("deleted a busy repository")
      }
      assert_true(can_read_repository(pool, Some(alice), repo))
      assert_true(@db_test.repository_garbage_count(pool) == 0)
      @db_test.advance_deletion_blocker(pool, label)
    }
    try delete_repository(pool, root, alice, repo, 1L, "alice/Demo") catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted incorrect confirmation")
    }
    @db_test.seed_repository_resources(pool)
    delete_repository(pool, root, alice, repo, 1L, repo.path())
    assert_false(can_read_repository(pool, Some(alice), repo))
    assert_true(@fs.exists(repo.git_dir(root)))
    for
      table in [
        "pipeline_run", "pipeline_job", "pipeline_job_attempt", "pipeline_artifact",
        "pipeline_cache", "repository_release", "release_asset", "repository_mirror",
        "repository_webhook", "webhook_event", "webhook_delivery",
      ] {
      assert_true(@db_test.repository_child_count(pool, table) == 0)
    }
    assert_eq(@db_test.repository_garbage_count(pool), 2)
    assert_eq(@db_test.pipeline_garbage_count(pool), 2)
    assert_eq(@db_test.release_garbage_count(pool), 1)
  })
}

///|
async test "set_repository_visibility enforces managers, idempotency and live write tokens" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let alice_write = @identity.create_access_token(
      pool, alice, "alice-write", "write", 1,
    )
    let bob_write = @identity.create_access_token(
      pool, bob, "bob-write", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let set_vis = async fn(actor, token, target) {
      set_repository_visibility(
        pool,
        root,
        actor,
        repo,
        target,
        no_ssh_address_config,
        write_token=token,
      )
    }
    try ignore(set_vis(bob, bob_write, Public)) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("outsider changed repository visibility")
    }
    let updated = set_vis(alice, alice_write, Public)
    assert_eq((updated.visibility, updated.state), (Public, Ready))
    assert_true(can_read_repository(pool, None, repo))
    assert_eq(set_vis(alice, alice_write, Public).visibility, Public)
    ignore(@db_test.set_bob_role(pool, "member"))
    try ignore(set_vis(bob, bob_write, Private)) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("non-manager changed repository visibility")
    }
    let token_id = @identity.access_tokens(pool, alice)[0].id
    let lock = repository_write_lock(root, repo)
    @async.with_task_group(group => {
      let waiting = group.spawn(() => {
        try ignore(set_vis(alice, alice_write, Private)) catch {
          @domain.Unauthorized(_) => ()
          err => raise err
        } noraise {
          _ => fail("revoked write token changed visibility after waiting")
        }
      })
      @async.sleep(50)
      @identity.revoke_access_token(pool, alice, token_id)
      lock.close()
      waiting.wait()
    })
    assert_true(can_read_repository(pool, None, repo))
    let fresh = @identity.create_access_token(
      pool, alice, "alice-write-2", "write", 1,
    )
    assert_eq(set_vis(alice, fresh, Private).visibility, Private)
    assert_false(can_read_repository(pool, None, repo))
  })
}
