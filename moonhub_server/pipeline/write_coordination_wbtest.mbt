///|
// Hold the contested resource until both transactions are waiting in PostgreSQL.
async fn race_writes(
  pool : @database.Database,
  hold : async (@database.DbTransaction) -> Unit,
  write : async (Int32) -> Unit,
  quota~ : Bool = false,
  independent? : async () -> Unit,
) -> Int32 {
  @async.with_task_group(group => {
    let tasks = pool.with_transaction(tx => {
      hold(tx)
      let tasks = [
        for i in 0..<2 => {
          group.spawn(() => {
            try write(i) catch {
              @runtime.Conflict(_) if !quota => false
              @domain.BadRequest(message~) if quota &&
                (message.contains("500") || message.contains("256 KiB")) =>
                false
              err => raise err
            } noraise {
              _ => true
            }
          })
        }
      ]
      @async.with_timeout(4000, () => {
        while @db_test.blocked_writers(tx) < 2L {
          @async.pause()
        }
        if independent is Some(f) {
          f()
        }
      })
      tasks
    })
    let first = tasks[0].wait()
    assert_true(first != tasks[1].wait())
    if first {
      0
    } else {
      1
    }
  })
}

///|
async test "configuration races preserve revisions, quotas and repository independence" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let hold : async (@database.DbTransaction) -> Unit = tx => {
      tx.lock(PipelineConfig(1L))
    }
    ignore(
      race_writes(
        pool,
        hold,
        i => {
          ignore(
            @runtime.save_variable(
              pool,
              alice,
              protocol_repo,
              "MESSAGE",
              i.to_string(),
              0L,
            ),
          )
        },
        independent=() => {
          ignore(
            @runtime.save_variable(
              pool,
              alice,
              { owner: "alice", name: "public", },
              "MESSAGE",
              "other",
              0L,
            ),
          )
        },
      ),
    )
    let version = @runtime.list_variables(pool, alice, protocol_repo)[0].version.0
    ignore(
      race_writes(pool, hold, i => {
        if i == 0 {
          @runtime.delete_variable(
            pool, alice, protocol_repo, "MESSAGE", version,
          )
        } else {
          ignore(
            @runtime.save_variable(
              pool, alice, protocol_repo, "MESSAGE", "updated", version,
            ),
          )
        }
      }),
    )
    assert_eq(@db_test.variable_audit(pool).length(), 3)
    ignore(@db_test.delete_variables(pool))
    @db_test.fill_variable_quota(pool)
    ignore(
      race_writes(
        pool,
        hold,
        i => {
          ignore(
            @runtime.save_variable(
              pool,
              alice,
              protocol_repo,
              "NEW_" + i.to_string(),
              "",
              0L,
            ),
          )
        },
        quota=true,
      ),
    )
    assert_eq(@runtime.list_variables(pool, alice, protocol_repo).length(), 500)
    ignore(@db_test.delete_variables(pool))
    ignore(
      race_writes(
        pool,
        hold,
        i => {
          ignore(
            @runtime.save_variable(
              pool,
              alice,
              protocol_repo,
              "BIG_" + i.to_string(),
              "\u{0001}".repeat(24000),
              0L,
            ),
          )
        },
        quota=true,
      ),
    )
    assert_eq(@runtime.list_variables(pool, alice, protocol_repo).length(), 1)
  })
}

///|
async test "two providers cannot register the same worker credential" {
  @db_test.with_ssh_test_db(pool => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let c = test_services(pool).runtime
    let tokens = ["b".repeat(64), "d".repeat(64)]
    for i, token in tokens {
      let registration = ["a", "c"][i].repeat(64)
      let name = "managed" + i.to_string()
      ignore(
        c.create_provider(admin, name, registration, ["self-hosted", "linux"], []),
      )
      ignore(
        c.register_runner(registration, {
          ..control_registration(),
          name,
          provider_token: token,
        }),
      )
    }
    let token = "e".repeat(64)
    let request : @protocol.WorkerRegistration = {
      version: 1,
      key: "worker",
      token,
    }
    let winner = race_writes(
      pool,
      tx => tx.lock(RunnerCredential(@identity.hash_token(token))),
      i => ignore(c.register_worker(tokens[i], request)),
    )
    ignore(c.register_worker(tokens[winner], request))
    try
      c.create_provider(admin, "duplicate", token, ["self-hosted", "linux"], [])
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("worker token reused by provider")
    }
  })
}

///|
async test "concurrent runner group edits replace grants only once" {
  @db_test.with_ssh_test_db(pool => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let c = test_services(pool).runtime
    c.save_runner_group(admin, "trusted", 0L, [], [])
    let winner = race_writes(
      pool,
      tx => @db_test.hold_runner_group(tx, "trusted"),
      i => {
        c.save_runner_group(
          admin,
          "trusted",
          1L,
          [],
          if i == 0 {
            [protocol_repo]
          } else {
            []
          },
        )
      },
    )
    let saved = c.runner_groups(admin)[0]
    assert_eq(saved.revision, 2L)
    assert_eq(saved.repositories.length(), 1 - winner)
  })
}

///|
async test "worker registration and claim contend across credential tables" {
  with_protocol_fixture((c, pool, _, _, _, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let registration = "c".repeat(64)
    let controller = "d".repeat(64)
    ignore(
      c.runtime.create_provider(
        admin,
        "managed",
        registration,
        ["self-hosted", "linux"],
        [],
      ),
    )
    ignore(
      c.runtime.register_runner(registration, {
        ..control_registration(),
        provider_token: controller,
      }),
    )
    let winner = race_writes(
      pool,
      tx => tx.lock(RunnerCredential(@identity.hash_token(attempt_secret))),
      i => {
        if i == 0 {
          assert_true(
            c.runtime.claim(provider_secret, claim_request()) is Some(_),
          )
        } else {
          ignore(
            c.runtime.register_worker(controller, {
              version: 1,
              key: "worker",
              token: attempt_secret,
            }),
          )
        }
      },
    )
    assert_eq(@db_test.attempt_count(pool), 1 - winner)
    if winner == 0 {
      assert_true(c.runtime.claim(provider_secret, claim_request()) is Some(_))
    }
  })
}

///|
async test "deployment claims skip policy changes and deletion while another repository runs" {
  for delete in [false, true] {
    with_deployment_fixture((c, pool, root, _, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let admin = @identity.active_user_by_name(pool, "admin")
      let other : @domain.RepoId = { owner: "alice", name: "public", }
      let provider = c.runtime.list_providers(admin)[0]
      c.runtime.set_provider_scope(
        admin,
        provider.id,
        @runtime.ProviderScope::parse("selected"),
        [protocol_repo, other],
      )
      let build = c.runtime.claim(provider_secret, claim_request()).unwrap()
      ignore(complete_output_job(c, build, attempt_secret, Map([])))
      let (code, output) = @process.collect_output_merged("git", [
        "clone",
        "--bare",
        "--no-hardlinks",
        "--quiet",
        protocol_repo.git_dir(root),
        other.git_dir(root),
      ])
      assert_eq(code, 0, msg=output.text())
      ignore(
        @test_support.workflow_commit(
          other.git_dir(root),
          @test_support.single_job_workflow,
        ),
      )
      ignore(
        create_run(
          pool, root, actor, other, "pipeline", ".github/workflows/build.yml",
        ),
      )
      @async.with_task_group(group => {
        let writer = pool.with_transaction(tx => {
          // The policy writer holds Schedule while waiting for PipelineConfig.
          tx.lock(PipelineConfig(1L))
          let writer = group.spawn(() => {
            if delete {
              c.runtime.delete_deployment_environment(
                actor, protocol_repo, "staging", 1L,
              )
            } else {
              c.runtime.save_deployment_environment(
                actor,
                protocol_repo,
                "staging",
                1L,
                [actor.id.0],
              )
            }
          })
          @async.with_timeout(4000, () => {
            while @db_test.blocked_writers(tx) == 0L {
              @async.pause()
            }
          })
          let other_job = c.runtime
            .claim(
              provider_secret,
              claim_request(id="2", secret="c".repeat(64)),
            )
            .unwrap()
          assert_eq(other_job.job.id, "build")
          writer
        })
        writer.wait()
      })
      assert_eq(@db_test.attempt_count(pool), 2)
    })
  }
}

///|
async test "PostgreSQL rejected runner polls leave scheduling and expired leases alone" {
  with_deployment_fixture((c, pool, _, _, clock) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let controller = "b".repeat(64)
    let worker = "c".repeat(64)
    let registration = "e".repeat(64)
    let managed = c.runtime.create_provider(
      admin,
      "managed",
      registration,
      ["self-hosted", "linux"],
      [protocol_repo],
    )
    ignore(c.runtime.register_runner(registration, control_registration()))
    let sync = environment_sync(1L)
    ignore(c.runtime.sync_provider(controller, sync))
    ignore(
      c.runtime.register_worker(controller, {
        version: 1,
        key: "worker",
        token: worker,
      }),
    )
    let claim = claim_request(secret="d".repeat(64))
    assert_true(c.runtime.claim(provider_secret, claim) is Some(_))
    clock.val += 600000L
    @db_test.mark_reconciliation_page(pool)
    let before = @db_test.scheduling_state(pool)
    assert_eq(before, (1L, 2L, 1L))
    let unknown = "f".repeat(64)
    for token in [unknown, controller] {
      try c.runtime.claim(token, claim) catch {
        @domain.Forbidden(..) if token == controller => ()
        @domain.Unauthorized(..) if token == unknown => ()
        err => raise err
      } noraise {
        _ => fail("invalid claim accepted")
      }
    }
    for token in [unknown, provider_secret, worker] {
      try c.runtime.sync_provider(token, sync) catch {
        @domain.BadRequest(..) if token == provider_secret => ()
        @domain.Unauthorized(..) if token != provider_secret => ()
        err => raise err
      } noraise {
        _ => fail("invalid sync accepted")
      }
    }
    assert_eq(@db_test.scheduling_state(pool), before)
    c.runtime.revoke_provider(admin, managed.id)
    for token in [controller, worker] {
      try c.runtime.claim(token, claim) catch {
        @domain.Unauthorized(..) => ()
        err => raise err
      } noraise {
        _ => fail("revoked claim accepted")
      }
    }
    try c.runtime.sync_provider(controller, sync) catch {
      @domain.Unauthorized(..) => ()
      err => raise err
    } noraise {
      _ => fail("revoked sync accepted")
    }
    assert_eq(@db_test.scheduling_state(pool), before)
    ignore(
      c.runtime.claim(
        provider_secret,
        claim_request(id="2", secret="9".repeat(64)),
      ),
    )
    assert_true(@db_test.scheduling_state(pool) is (0L, _, 0L))
  })
}

///|
async test "PostgreSQL deployment commits survive scheduling failure but roll back on audit failure" {
  with_deployment_fixture((c, pool, _, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @runtime.require_run_author(pool, actor, protocol_repo)
    let before = @db_test.audit_entries(pool, scope.id).length()
    @db_test.mark_reconciliation_page(pool)
    @db_test.block_policy_reconciliation(pool)
    c.runtime.save_deployment_environment(actor, protocol_repo, "preview", 0L, [])
    let config = @runtime.list_deployment_environments(
      pool, actor, protocol_repo,
    )
    let preview = config.filter(e => e.name == "preview")[0]
    c.runtime.delete_deployment_environment(
      actor,
      protocol_repo,
      "preview",
      preview.version,
    )
    let audit = @db_test.audit_entries(pool, scope.id)
    assert_eq(audit.length(), before + 2)
    assert_eq(audit[before].kind, "deployment_environment_saved")
    assert_eq(audit[before + 1].kind, "deployment_environment_deleted")
    assert_true(@db_test.scheduling_state(pool) is (1L, _, _))
    @db_test.restore_reconciliation_and_block_audit(pool)
    try
      c.runtime.save_deployment_environment(
        actor,
        protocol_repo,
        "preview",
        0L,
        [],
      )
    catch {
      err =>
        assert_eq(@db_test.server_error_details(err).sqlstate, Some("23514"))
    } noraise {
      _ => fail("audit failure ignored")
    }
    assert_eq(@db_test.audit_entries(pool, scope.id).length(), before + 2)
    assert_true(
      @runtime.list_deployment_environments(pool, actor, protocol_repo).all(e => {
        e.name != "preview"
      }),
    )
    ignore(c.runtime.claim(provider_secret, claim_request()))
    assert_true(@db_test.scheduling_state(pool) is (0L, _, _))
  })
}

///|
async fn reject_stale_config_write(
  pool : @database.Database,
  change : String,
  write : async () -> Unit,
) -> Unit {
  @async.with_task_group(group => {
    let task = pool.with_transaction(tx => {
      @db_test.change_config_access(tx, change)
      let task = group.spawn(() => {
        try write() catch {
          @domain.NotFound(_) | @domain.Forbidden(_) => ()
          err => raise err
        } noraise {
          _ => fail("configuration committed after " + change)
        }
      })
      @async.with_timeout(4000, () => {
        while @db_test.blocked_writers(tx) == 0L {
          @async.pause()
        }
      })
      task
    })
    task.wait()
  })
}

///|
async test "PostgreSQL configuration writes reject repository and permission changes before commit" {
  for change in ["transfer", "reuse", "demote", "disable"] {
    @db_test.with_ssh_test_db(pool => {
      let alice = @identity.active_user_by_name(pool, "alice")
      let original = @runtime.save_variable(
        pool, alice, protocol_repo, "MESSAGE", "original", 0L,
      )
      let version = original.version.0
      reject_stale_config_write(pool, change, () => {
        if change == "demote" {
          @runtime.delete_variable(
            pool, alice, protocol_repo, "MESSAGE", version,
          )
        } else {
          ignore(
            @runtime.save_variable(
              pool, alice, protocol_repo, "MESSAGE", "changed", version,
            ),
          )
        }
      })
      let (value, current) = @db_test.demo_variable(pool)
      assert_eq(value, "original")
      assert_eq(current, version)
      assert_eq(@db_test.variable_audit(pool).length(), 1)
    })
  }
}

///|
async test "PostgreSQL grants require current site admin and source repository identity" {
  for change in ["revoke_admin", "move_source"] {
    @db_test.with_ssh_test_db(pool => {
      let admin = @identity.active_user_by_name(pool, "admin")
      ignore(@db_test.grant_team_membership(pool, 1L, admin.id))
      @db_test.set_team_role(pool, 1L, admin.id, "admin")
      reject_stale_config_write(pool, change, () => {
        @runtime.save_dependency_grant(
          pool,
          admin,
          protocol_repo,
          "moonhub",
          "alice/public",
          "refs/heads/main",
          None,
          0L,
        )
      })
      assert_eq(@db_test.dependency_grant_count(pool), 0L)
    })
  }
}

///|
async test "PostgreSQL configuration authorization holds membership until commit" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    @async.with_task_group(group => {
      let (writer, demotion) = pool.with_transaction(tx => {
        tx.lock(PipelineConfig(1L))
        let writer = group.spawn(() => {
          @runtime.save_variable(
            pool, alice, protocol_repo, "MESSAGE", "allowed", 0L,
          )
        })
        @async.with_timeout(4000, () => {
          while @db_test.blocked_writers(tx) == 0L {
            @async.pause()
          }
          let demotion = group.spawn(() => {
            @db_test.set_team_role(pool, 1L, alice.id, "member")
          })
          while @db_test.blocked_writers(tx) < 2L {
            @async.pause()
          }
          (writer, demotion)
        })
      })
      let saved = writer.wait()
      demotion.wait()
      let (value, version) = @db_test.demo_variable(pool)
      assert_eq(value, "allowed")
      assert_eq(version, saved.version.0)
      assert_eq(@db_test.variable_audit(pool).length(), 1)
    })
  })
}
