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
    // Valid provider sync and claim polls must also leave expired leases and
    // global reconciliation to the background lease worker.
    ignore(c.runtime.sync_provider(controller, sync))
    assert_true(
      c.runtime.claim(
        provider_secret,
        claim_request(id="2", secret="9".repeat(64)),
      )
      is None,
    )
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
    assert_eq(c.runtime.expire_attempts(), 1)
    c.runtime.reconcile_runs()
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
    assert_true(@db_test.scheduling_state(pool) is (1L, _, _))
    c.runtime.reconcile_runs()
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
      let repo : @domain.RepoId = if change == "demote" {
        @db_test.move_repository_to_workshop(pool)
        { owner: "workshop", name: "demo", }
      } else {
        protocol_repo
      }
      let alice = @identity.active_user_by_name(pool, "alice")
      let original = @runtime.save_variable(
        pool, alice, repo, "MESSAGE", "original", 0L,
      )
      let version = original.version.0
      reject_stale_config_write(pool, change, () => {
        if change == "demote" {
          @runtime.delete_variable(pool, alice, repo, "MESSAGE", version)
        } else {
          ignore(
            @runtime.save_variable(
              pool, alice, repo, "MESSAGE", "changed", version,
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
      @db_test.move_repository_to_workshop(pool)
      let repo : @domain.RepoId = { owner: "workshop", name: "demo", }
      let admin = @identity.active_user_by_name(pool, "admin")
      @db_test.add_team_member(pool, 3L, admin.id.0, "admin")
      reject_stale_config_write(pool, change, () => {
        @runtime.save_dependency_grant(
          pool,
          admin,
          repo,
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
    @db_test.move_repository_to_workshop(pool)
    let repo : @domain.RepoId = { owner: "workshop", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    @async.with_task_group(group => {
      let (writer, demotion) = pool.with_transaction(tx => {
        tx.lock(PipelineConfig(1L))
        let writer = group.spawn(() => {
          @runtime.save_variable(pool, alice, repo, "MESSAGE", "allowed", 0L)
        })
        @async.with_timeout(4000, () => {
          while @db_test.blocked_writers(tx) == 0L {
            @async.pause()
          }
          let demotion = group.spawn(() => {
            @db_test.set_team_role(pool, 3L, alice.id, "member")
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

///|
// Queue the first operation in PostgreSQL before starting the second. The
// second can wait on the holder directly or on a lock acquired by the first.
async fn[A, B] ordered_writes(
  pool : @database.Database,
  hold : async (@database.DbTransaction) -> Unit,
  first : async () -> A,
  second : async () -> B,
  while_blocked? : async () -> Unit,
) -> (A, B) {
  @async.with_task_group(group => {
    let (one, two) = pool.with_transaction(tx => {
      hold(tx)
      @async.with_timeout(4000, () => {
        let one = group.spawn(first)
        while @db_test.blocked_writers(tx) < 1L {
          @async.pause()
        }
        let two = group.spawn(second)
        while @db_test.blocked_writers(tx) < 2L {
          @async.pause()
        }
        if while_blocked is Some(check) {
          check()
        }
        (one, two)
      })
    })
    (one.wait(), two.wait())
  })
}

///|
async test "PostgreSQL secret delivery waits for policy changes and deletion before locking the attempt" {
  for delete in [false, true] {
    with_secret_fixture((pool, root, c, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let scope = @repository.repository_scope(pool, actor, protocol_repo)
      let secret = @runtime.list_secrets(pool, actor, protocol_repo)[0]
      let (assignment, lease) = claim_dag_attempt(c, provider_secret)
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      let request : @protocol.SecretRequest = {
        version: 1,
        execution_id: "c".repeat(32),
        step_id: "check",
      }
      ignore(c.runtime.start(id, lease, 1, execution_id=request.execution_id))
      ignore(
        c.runtime.update_step(id, lease, {
          version: 1,
          step_id: request.step_id,
          report: Running,
        }),
      )
      if delete {
        assert_true(
          c.runtime.step_secrets(id, lease, request).env.get("CREDENTIALS") ==
          Some(credentials_fixture),
        )
      }
      ignore(
        ordered_writes(
          pool,
          tx => tx.lock(PipelineConfig(scope.id.0)),
          () => {
            if delete {
              @runtime.delete_secret(
                pool,
                actor,
                protocol_repo,
                secret.name,
                secret.version,
              )
            } else {
              ignore(
                @runtime.save_secret(
                  pool,
                  root,
                  actor,
                  scope,
                  secret.name,
                  Some("replacement-token"),
                  secret.branch,
                  ".github/workflows/other.yml",
                  secret.version,
                ),
              )
            }
          },
          () => {
            try c.runtime.step_secrets(id, lease, request) catch {
              @domain.Forbidden(..) => ()
              err => raise err
            } noraise {
              _ => fail("revoked secret delivered")
            }
          },
          // A blocked config reader must leave the attempt available.
          while_blocked=() => ignore(c.runtime.heartbeat(id, lease, 1)),
        ),
      )
      assert_eq(
        @db_test.secret_delivery_count(pool),
        if delete {
          1
        } else {
          0
        },
      )
    })
  }
}

///|
async test "PostgreSQL check writes and completion serialize authorization, masking and cleanup" {
  for mode in ["create", "update", "write-first"] {
    with_protocol_fixture(
      (c, pool, _, _, _, _) => {
        let (assignment, lease) = claim_dag_attempt(c, provider_secret)
        let id = @runtime.parse_attempt_id(assignment.attempt_id)
        let execution_id = "e".repeat(32)
        ignore(c.runtime.start(id, lease, 1, execution_id~))
        let token = c.runtime.api_runtime(id, lease, {
            version: 1,
            execution_id,
          }).token
        let original = c.runtime.write_check_run(
          token,
          protocol_repo,
          @runtime.CheckRunWrite::new(
            name="coverage",
            head_sha=assignment.commit_sha,
          ),
        )
        let complete = () => {
          c.runtime.complete(id, lease, completion(conclusion="failure"))
        }
        let write = () => {
          let check_id = if mode == "create" { None } else { Some(original.id) }
          c.runtime.write_check_run(
            token,
            protocol_repo,
            @runtime.CheckRunWrite::new(
              name=if mode == "create" { "another" } else { "coverage" },
              head_sha=assignment.commit_sha,
              conclusion="success",
              output={
                title: token,
                summary: "credential=" + token,
                text: Some(token),
              },
            ),
            id?=check_id,
          )
        }
        if mode == "write-first" {
          // Pause the UPDATE after masking, while it still owns the attempt.
          let (saved, _) = ordered_writes(
            pool,
            tx => @db_test.hold_check_run(tx, original.id),
            write,
            complete,
            while_blocked=() => {
              assert_eq(@db_test.secret_delivery_count(pool), 1)
            },
          )
          assert_true(
            saved.output
            is Some(
              { title: "***", summary: "credential=***", text: Some("***"), },
            ),
          )
        } else {
          ignore(
            ordered_writes(
              pool,
              tx => @db_test.hold_attempt(tx, id),
              complete,
              () => {
                try write() catch {
                  @domain.Unauthorized(..) => ()
                  err => raise err
                } noraise {
                  _ => fail("completed attempt wrote a check")
                }
              },
            ),
          )
        }
        assert_eq(@db_test.secret_delivery_count(pool), 0)
        let page = @runtime.check_runs(
          pool,
          @identity.active_user_by_name(pool, "alice"),
          protocol_repo,
          assignment.commit_sha,
        )
        assert_eq(page.total_count, 1L)
        let check = page.check_runs[0]
        if mode == "write-first" {
          assert_eq(check.conclusion, Some("success"))
          assert_true(
            check.output
            is Some(
              { title: "***", summary: "credential=***", text: Some("***"), },
            ),
          )
        } else {
          assert_true(check == original)
        }
      },
      workflow="permissions: {checks: write}\n" +
        @test_support.single_job_workflow,
    )
  }
}

///|
async test "PostgreSQL concurrent Git source requests issue one credential per attempt independently" {
  let workflow =
    #|on: workflow_dispatch
    #|permissions: {contents: read}
    #|jobs:
    #|  first:
    #|    runs-on: self-hosted
    #|    steps: [{run: echo first}]
    #|  second:
    #|    runs-on: self-hosted
    #|    steps: [{run: echo second}]
  with_protocol_fixture(
    (c, pool, _, _, _, _) => {
      let (a, lease) = claim_dag_attempt(c, provider_secret)
      let provider = second_merge_check_provider(
        c,
        @identity.active_user_by_name(pool, "admin"),
      )
      let (b, other_lease) = claim_dag_attempt(c, provider)
      let id = @runtime.parse_attempt_id(a.attempt_id)
      let other = @runtime.parse_attempt_id(b.attempt_id)
      let request : @protocol.ExecutionRequest = {
        version: 1,
        execution_id: "a".repeat(32),
      }
      ignore(c.runtime.start(id, lease, 1, execution_id=request.execution_id))
      ignore(
        c.runtime.start(
          other,
          other_lease,
          1,
          execution_id=request.execution_id,
        ),
      )
      let issue = () => c.runtime.source_runtime(id, lease, request).token
      let (one, two) = ordered_writes(
        pool,
        tx => @db_test.hold_attempt(tx, id),
        issue,
        issue,
        while_blocked=() => {
          ignore(c.runtime.source_runtime(other, other_lease, request))
          assert_eq(@db_test.secret_delivery_count(pool), 1)
        },
      )
      assert_true(!one.is_empty() && one == two)
      assert_eq(@db_test.secret_delivery_count(pool), 2)
    },
    workflow~,
  )
}

///|
async test "PostgreSQL Job API issuance serializes quota, completion and independent attempts" {
  let workflow =
    #|on: workflow_dispatch
    #|permissions: {contents: read}
    #|jobs:
    #|  first:
    #|    runs-on: self-hosted
    #|    steps: [{run: echo first}]
    #|  second:
    #|    runs-on: self-hosted
    #|    steps: [{run: echo second}]
  with_protocol_fixture(
    (c, pool, _, _, _, clock) => {
      let (a, lease) = claim_dag_attempt(c, provider_secret)
      let provider = second_merge_check_provider(
        c,
        @identity.active_user_by_name(pool, "admin"),
      )
      let (b, other_lease) = claim_dag_attempt(c, provider)
      let id = @runtime.parse_attempt_id(a.attempt_id)
      let other = @runtime.parse_attempt_id(b.attempt_id)
      let request : @protocol.ExecutionRequest = {
        version: 1,
        execution_id: "a".repeat(32),
      }
      ignore(c.runtime.start(id, lease, 1, execution_id=request.execution_id))
      ignore(
        c.runtime.start(
          other,
          other_lease,
          1,
          execution_id=request.execution_id,
        ),
      )
      @db_test.seed_api_grants(
        pool,
        id,
        request.execution_id,
        clock.val + 3600000L,
        127,
      )
      let issue_result = async fn() -> Bool {
        try {
          ignore(c.runtime.api_runtime(id, lease, request))
          true
        } catch {
          @domain.BadRequest(_) => false
          err => raise err
        }
      }
      let (one, two) = ordered_writes(
        pool,
        tx => @db_test.hold_attempt(tx, id),
        issue_result,
        issue_result,
        while_blocked=() => {
          ignore(c.runtime.api_runtime(other, other_lease, request))
          assert_eq(@db_test.api_grant_count(pool, other), 1L)
        },
      )
      assert_true(one != two)
      assert_eq(@db_test.api_grant_count(pool, id), 128L)
    },
    workflow~,
  )
  for mode in ["complete-first", "issue-first"] {
    with_protocol_fixture(
      (c, pool, _, _, _, _) => {
        let (a, lease) = claim_dag_attempt(c, provider_secret)
        let id = @runtime.parse_attempt_id(a.attempt_id)
        let request : @protocol.ExecutionRequest = {
          version: 1,
          execution_id: "b".repeat(32),
        }
        ignore(c.runtime.start(id, lease, 1, execution_id=request.execution_id))
        let complete = () => {
          c.runtime.complete(id, lease, completion(conclusion="failure"))
        }
        if mode == "complete-first" {
          ignore(
            ordered_writes(
              pool,
              tx => @db_test.hold_attempt(tx, id),
              complete,
              () => {
                try ignore(c.runtime.api_runtime(id, lease, request)) catch {
                  @domain.Unauthorized(_) => ()
                  err => raise err
                } noraise {
                  _ => fail("completed attempt issued Job API grant")
                }
              },
            ),
          )
          assert_eq(@db_test.api_grant_count(pool, id), 0L)
          assert_eq(@db_test.secret_delivery_count(pool), 0)
        } else {
          let (issued, _) = ordered_writes(
            pool,
            tx => @db_test.hold_attempt(tx, id),
            () => c.runtime.api_runtime(id, lease, request),
            complete,
          )
          assert_true(!issued.token.is_empty())
          assert_eq(@db_test.api_grant_count(pool, id), 1L)
          assert_eq(@db_test.secret_delivery_count(pool), 0)
        }
      },
      workflow="permissions: {contents: read}\n" +
        @test_support.single_job_workflow,
    )
  }
}

///|
async test "PostgreSQL dependency issuance and cross-credential budget serialize with completion" {
  let workflow =
    #|on: workflow_dispatch
    #|permissions: {contents: read}
    #|jobs:
    #|  first:
    #|    runs-on: [self-hosted, linux]
    #|    steps: [{uses: actions/checkout@v4, with: {fetch-depth: 0}}]
    #|  second:
    #|    runs-on: [self-hosted, linux]
    #|    steps: [{uses: actions/checkout@v4, with: {fetch-depth: 0}}]
  with_protocol_fixture(
    (c, pool, root, _, _, clock) => {
      let (a, lease) = claim_dag_attempt(c, provider_secret)
      let provider = second_merge_check_provider(
        c,
        @identity.active_user_by_name(pool, "admin"),
      )
      let (b, other_lease) = claim_dag_attempt(c, provider)
      let id = @runtime.parse_attempt_id(a.attempt_id)
      let other = @runtime.parse_attempt_id(b.attempt_id)
      let request : @protocol.ExecutionRequest = {
        version: 1,
        execution_id: "c".repeat(32),
      }
      ignore(c.runtime.start(id, lease, 1, execution_id=request.execution_id))
      ignore(
        c.runtime.start(
          other,
          other_lease,
          1,
          execution_id=request.execution_id,
        ),
      )
      // Issue two real credentials on attempt A, then seed 125 more to leave 1 slot.
      let grant1 = c.runtime.dependency_runtime(id, lease, request)
      let grant2 = c.runtime.dependency_runtime(id, lease, request)
      @db_test.seed_dependency_grants(
        pool,
        id,
        request.execution_id,
        clock.val + 3600000L,
        125,
      )
      let issue_result = async fn() -> Bool {
        try {
          ignore(c.runtime.dependency_runtime(id, lease, request))
          true
        } catch {
          @domain.BadRequest(_) => false
          err => raise err
        }
      }
      let (one, two) = ordered_writes(
        pool,
        tx => @db_test.hold_attempt(tx, id),
        issue_result,
        issue_result,
        while_blocked=() => {
          ignore(c.runtime.dependency_runtime(other, other_lease, request))
          assert_eq(@db_test.dependency_runtime_count(pool, other), 1L)
        },
      )
      assert_true(one != two)
      assert_eq(@db_test.dependency_runtime_count(pool, id), 128L)

      // Leave 1 request in the 4,096 per-attempt budget and race two different credentials.
      assert_eq(
        @db_test.set_dependency_requests(
          pool,
          @identity.hash_token(grant1.token),
          4095L,
        ),
        1,
      )
      let use_token = async fn(token : String) -> Bool {
        try {
          ignore(
            c.runtime.resolve_private_action(token, "private/action", "v1"),
          )
          true
        } catch {
          @domain.BadRequest(_) => false
          err => raise err
        }
      }
      let (r1, r2) = ordered_writes(
        pool,
        tx => @db_test.hold_attempt(tx, id),
        () => use_token(grant1.token),
        () => use_token(grant2.token),
      )
      assert_true(r1 != r2)
      assert_eq(@db_test.dependency_request_sum(pool, id), 4096L)
      ignore(root)
    },
    workflow~,
  )
  for mode in ["complete-first", "issue-first"] {
    with_protocol_fixture(
      (c, pool, _, _, _, _) => {
        let (a, lease) = claim_dag_attempt(c, provider_secret)
        let id = @runtime.parse_attempt_id(a.attempt_id)
        let request : @protocol.ExecutionRequest = {
          version: 1,
          execution_id: "d".repeat(32),
        }
        ignore(c.runtime.start(id, lease, 1, execution_id=request.execution_id))
        let complete = () => {
          c.runtime.complete(id, lease, completion(conclusion="failure"))
        }
        if mode == "complete-first" {
          ignore(
            ordered_writes(
              pool,
              tx => @db_test.hold_attempt(tx, id),
              complete,
              () => {
                try
                  ignore(c.runtime.dependency_runtime(id, lease, request))
                catch {
                  @domain.Unauthorized(_) => ()
                  err => raise err
                } noraise {
                  _ => fail("completed attempt issued dependency grant")
                }
              },
            ),
          )
          assert_eq(@db_test.dependency_runtime_count(pool, id), 0L)
          assert_eq(@db_test.secret_delivery_count(pool), 0)
        } else {
          let (issued, _) = ordered_writes(
            pool,
            tx => @db_test.hold_attempt(tx, id),
            () => c.runtime.dependency_runtime(id, lease, request),
            complete,
          )
          assert_true(!issued.token.is_empty())
          assert_eq(@db_test.dependency_runtime_count(pool, id), 1L)
          assert_eq(@db_test.secret_delivery_count(pool), 0)
        }
      },
      workflow=dependency_workflow,
    )
  }
}

///|
async test "PostgreSQL artifact runtime and shared artifact/cache capabilities enforce attempt quotas" {
  let workflow =
    #|on: workflow_dispatch
    #|jobs:
    #|  first:
    #|    runs-on: self-hosted
    #|    steps: [{run: echo first}]
    #|  second:
    #|    runs-on: self-hosted
    #|    steps: [{run: echo second}]
  with_protocol_fixture(
    (c, pool, _, _, _, clock) => {
      let (a, lease) = claim_dag_attempt(c, provider_secret)
      let provider = second_merge_check_provider(
        c,
        @identity.active_user_by_name(pool, "admin"),
      )
      let (b, other_lease) = claim_dag_attempt(c, provider)
      let id = @runtime.parse_attempt_id(a.attempt_id)
      let other = @runtime.parse_attempt_id(b.attempt_id)
      let req : @protocol.ArtifactRuntimeRequest = {
        version: 1,
        execution_id: "e".repeat(32),
        origin: "https://moonhub.example",
      }
      ignore(c.runtime.start(id, lease, 1, execution_id=req.execution_id))
      ignore(
        c.runtime.start(other, other_lease, 1, execution_id=req.execution_id),
      )
      let runtime = c.results.artifact_runtime(id, lease, req)
      @db_test.seed_artifact_grants(
        pool,
        id,
        req.execution_id,
        clock.val + 3600000L,
        126,
      )
      let issue_result = async fn() -> Bool {
        try {
          ignore(c.results.artifact_runtime(id, lease, req))
          true
        } catch {
          @domain.BadRequest(_) => false
          err => raise err
        }
      }
      let (one, two) = ordered_writes(
        pool,
        tx => @db_test.hold_attempt(tx, id),
        issue_result,
        issue_result,
        while_blocked=() => {
          ignore(c.results.artifact_runtime(other, other_lease, req))
          assert_eq(@db_test.attempt_artifact_runtime_count(pool, other), 1L)
        },
      )
      assert_true(one != two)
      assert_eq(@db_test.attempt_artifact_runtime_count(pool, id), 128L)

      // Create one artifact (consumes 1 capability), then seed 4,094 more to leave 1 slot.
      let created = c.results.artifact_rpc(
        runtime.token,
        "CreateArtifact",
        artifact_test_request(a, { "name": "seed-artifact", "version": 4 }),
      )
      let (artifact_id, _) = artifact_test_url(created, "signed_upload_url")
      @db_test.seed_artifact_capabilities(
        pool,
        @identity.hash_token(runtime.token),
        artifact_id,
        clock.val + 3600000L,
        4094,
      )
      let artifact_create = async fn() -> Bool {
        try {
          ignore(
            c.results.artifact_rpc(
              runtime.token,
              "CreateArtifact",
              artifact_test_request(a, { "name": "race-artifact", "version": 4 }),
            ),
          )
          true
        } catch {
          @domain.BadRequest(_) => false
          err => raise err
        }
      }
      let cache_create = async fn() -> Bool {
        try {
          ignore(
            c.results.cache_rpc(runtime.token, "CreateCacheEntry", {
              "key": "race-cache",
              "version": "v1",
            }),
          )
          true
        } catch {
          @domain.BadRequest(_) => false
          err => raise err
        }
      }
      let (c1, c2) = ordered_writes(
        pool,
        tx => @db_test.hold_attempt(tx, id),
        artifact_create,
        cache_create,
      )
      assert_true(c1 != c2)
      assert_eq(@db_test.attempt_artifact_capability_count(pool, id), 4096L)

      // Completion first blocks subsequent artifact_runtime issuance.
      ignore(
        ordered_writes(
          pool,
          tx => @db_test.hold_attempt(tx, other),
          () => {
            c.runtime.complete(
              other,
              other_lease,
              completion(conclusion="failure"),
            )
          },
          () => {
            try
              ignore(c.results.artifact_runtime(other, other_lease, req))
            catch {
              @domain.Unauthorized(_) => ()
              err => raise err
            } noraise {
              _ => fail("completed attempt issued artifact runtime")
            }
          },
        ),
      )
      assert_eq(@db_test.attempt_artifact_runtime_count(pool, other), 1L)
    },
    workflow~,
  )
}

///|
let download_workflow : String =
  #|on: workflow_dispatch
  #|permissions: {actions: read}
  #|jobs:
  #|  first:
  #|    runs-on: self-hosted
  #|    steps: [{run: echo first}]
  #|  second:
  #|    runs-on: self-hosted
  #|    steps: [{run: echo second}]

///|
async test "PostgreSQL artifact API downloads serialize quota, completion and independent attempts" {
  with_protocol_fixture(
    (c, pool, root, _, _, clock) => {
      let (a, lease) = claim_dag_attempt(c, provider_secret)
      let provider = second_merge_check_provider(
        c,
        @identity.active_user_by_name(pool, "admin"),
      )
      let (b, other_lease) = claim_dag_attempt(c, provider)
      let id = @runtime.parse_attempt_id(a.attempt_id)
      let other = @runtime.parse_attempt_id(b.attempt_id)
      let exec = "f".repeat(32)
      ignore(c.runtime.start(id, lease, 1, execution_id=exec))
      ignore(c.runtime.start(other, other_lease, 1, execution_id=exec))
      // Produce a ready artifact in the run.
      let art_grant = c.results.artifact_runtime(id, lease, {
        version: 1,
        execution_id: exec,
        origin: "https://moonhub.example",
      })
      let created = c.results.artifact_rpc(
        art_grant.token,
        "CreateArtifact",
        artifact_test_request(a, { "name": "bin-linux", "version": 4 }),
      )
      let (artifact_id, sig) = artifact_test_url(created, "signed_upload_url")
      c.results.stage_artifact_block(root, artifact_id, sig, "YQ==", b"abc")
      c.results.commit_artifact_blocks(root, artifact_id, sig, ["YQ=="])
      let hash = "sha256:" + @crypto.bytes_to_hex_string(@crypto.sha256(b"abc"))
      ignore(
        c.results.artifact_rpc(
          art_grant.token,
          "FinalizeArtifact",
          artifact_test_request(a, {
            "name": "bin-linux",
            "size": "3",
            "hash": hash,
          }),
        ),
      )
      let api1 = c.runtime.api_runtime(id, lease, {
        version: 1,
        execution_id: exec,
      })
      let api2 = c.runtime.api_runtime(id, lease, {
        version: 1,
        execution_id: exec,
      })
      let other_api = c.runtime.api_runtime(other, other_lease, {
        version: 1,
        execution_id: exec,
      })
      @db_test.seed_api_downloads(
        pool,
        @identity.hash_token(api1.token),
        artifact_id,
        clock.val + 600000L,
        4095,
      )
      let download = async fn(token : String) -> Bool {
        try {
          ignore(
            c.results.artifact_api_download(
              c.runtime,
              token,
              protocol_repo,
              artifact_id,
            ),
          )
          true
        } catch {
          @domain.BadRequest(_) => false
          err => raise err
        }
      }
      let (d1, d2) = ordered_writes(
        pool,
        tx => @db_test.hold_attempt(tx, id),
        () => download(api1.token),
        () => download(api2.token),
        while_blocked=() => {
          assert_true(download(other_api.token))
          assert_eq(@db_test.attempt_api_download_count(pool, other), 1L)
        },
      )
      assert_true(d1 != d2)
      assert_eq(@db_test.attempt_api_download_count(pool, id), 4096L)
    },
    workflow=download_workflow,
  )
  for mode in ["complete-first", "download-first"] {
    with_protocol_fixture(
      (c, pool, root, _, _, _) => {
        let (a, lease) = claim_dag_attempt(c, provider_secret)
        let id = @runtime.parse_attempt_id(a.attempt_id)
        let exec = "9".repeat(32)
        ignore(c.runtime.start(id, lease, 1, execution_id=exec))
        let art_grant = c.results.artifact_runtime(id, lease, {
          version: 1,
          execution_id: exec,
          origin: "https://moonhub.example",
        })
        let created = c.results.artifact_rpc(
          art_grant.token,
          "CreateArtifact",
          artifact_test_request(a, { "name": "bin-linux", "version": 4 }),
        )
        let (artifact_id, sig) = artifact_test_url(created, "signed_upload_url")
        c.results.stage_artifact_block(root, artifact_id, sig, "YQ==", b"abc")
        c.results.commit_artifact_blocks(root, artifact_id, sig, ["YQ=="])
        let hash = "sha256:" +
          @crypto.bytes_to_hex_string(@crypto.sha256(b"abc"))
        ignore(
          c.results.artifact_rpc(
            art_grant.token,
            "FinalizeArtifact",
            artifact_test_request(a, {
              "name": "bin-linux",
              "size": "3",
              "hash": hash,
            }),
          ),
        )
        let api = c.runtime.api_runtime(id, lease, {
          version: 1,
          execution_id: exec,
        })
        let complete = () => {
          c.runtime.complete(id, lease, completion(conclusion="failure"))
        }
        if mode == "complete-first" {
          ignore(
            ordered_writes(
              pool,
              tx => @db_test.hold_attempt(tx, id),
              complete,
              () => {
                try
                  ignore(
                    c.results.artifact_api_download(
                      c.runtime,
                      api.token,
                      protocol_repo,
                      artifact_id,
                    ),
                  )
                catch {
                  @domain.Unauthorized(_) => ()
                  err => raise err
                } noraise {
                  _ => fail("completed attempt issued artifact download")
                }
              },
            ),
          )
          assert_eq(@db_test.attempt_api_download_count(pool, id), 0L)
          assert_eq(@db_test.secret_delivery_count(pool), 0)
        } else {
          let (cap, _) = ordered_writes(
            pool,
            tx => @db_test.hold_attempt(tx, id),
            () => {
              c.results.artifact_api_download(
                c.runtime,
                api.token,
                protocol_repo,
                artifact_id,
              )
            },
            complete,
          )
          assert_true(!cap.is_empty())
          assert_eq(@db_test.attempt_api_download_count(pool, id), 1L)
          assert_eq(@db_test.secret_delivery_count(pool), 0)
        }
      },
      workflow="permissions: {actions: read}\n" +
        @test_support.single_job_workflow,
    )
  }
}

///|
async test "PostgreSQL artifact expiry frees quota while cleanup skips locked capabilities in bounded batches" {
  with_protocol_fixture(
    (c, pool, root, _, _, clock) => {
      let (a, lease) = claim_dag_attempt(c, provider_secret)
      let provider = second_merge_check_provider(
        c,
        @identity.active_user_by_name(pool, "admin"),
      )
      let (b, other_lease) = claim_dag_attempt(c, provider)
      let id = @runtime.parse_attempt_id(a.attempt_id)
      let other = @runtime.parse_attempt_id(b.attempt_id)
      let exec = "f".repeat(32)
      ignore(c.runtime.start(id, lease, 1, execution_id=exec))
      ignore(c.runtime.start(other, other_lease, 1, execution_id=exec))
      let runtime = c.results.artifact_runtime(id, lease, {
        version: 1,
        execution_id: exec,
        origin: "https://moonhub.example",
      })
      let other_runtime = c.results.artifact_runtime(other, other_lease, {
        version: 1,
        execution_id: exec,
        origin: "https://moonhub.example",
      })
      let artifact = upload_rerun_fixture_artifact(
        c, root, a, runtime, "expiry", b"abc",
      )
      let api = c.runtime.api_runtime(id, lease, {
        version: 1,
        execution_id: exec,
      })
      let other_api = c.runtime.api_runtime(other, other_lease, {
        version: 1,
        execution_id: exec,
      })
      @db_test.seed_artifact_capabilities(
        pool,
        @identity.hash_token(runtime.token),
        artifact,
        clock.val - 1L,
        8194,
      )
      @db_test.seed_api_downloads(
        pool,
        @identity.hash_token(api.token),
        artifact,
        clock.val,
        8194,
      )
      let issue = async fn(token : String, api_token : String, key : String) {
        ignore(
          c.results.cache_rpc(token, "CreateCacheEntry", {
            "key": key,
            "version": "v1",
          }),
        )
        ignore(
          c.results.artifact_api_download(
            c.runtime,
            api_token,
            protocol_repo,
            artifact,
          ),
        )
      }
      issue(runtime.token, api.token, "same")
      let check_remaining = async fn(expired : Int64) {
        // The upload, cache and API capabilities remain live.
        assert_eq(
          @db_test.attempt_artifact_capability_count(pool, id),
          expired + 2L,
        )
        assert_eq(@db_test.attempt_api_download_count(pool, id), expired + 1L)
      }
      check_remaining(8194L)
      pool.with_transaction(tx => {
        @db_test.hold_expired_capabilities(tx, clock.val)
        @async.with_timeout(10000, () => {
          issue(other_runtime.token, other_api.token, "other")
          let masks = @db_test.secret_delivery_count(pool)
          c.results.cleanup_artifacts(root)
          check_remaining(4098L)
          @async.with_task_group(group => {
            let worker = group.spawn(() => c.results.cleanup_artifacts(root))
            c.results.cleanup_artifacts(root)
            worker.wait()
          })
          check_remaining(1L)
          assert_eq(@db_test.secret_delivery_count(pool), masks)
        })
      })
      c.results.cleanup_artifacts(root)
      check_remaining(0L)
      assert_eq(@db_test.attempt_artifact_capability_count(pool, other), 1L)
      assert_eq(@db_test.attempt_api_download_count(pool, other), 1L)
    },
    workflow=download_workflow,
  )
}

///|
async fn expect_rejected_upload(upload : async () -> Unit) -> Unit {
  try upload() catch {
    @domain.Unauthorized(_) => ()
    err => raise err
  } noraise {
    _ => fail("inactive attempt authorized an upload")
  }
}

///|
async test "PostgreSQL blob upload waits for completion while another job in the run uploads" {
  with_protocol_fixture(
    (c, pool, root, _, _, _) => {
      let create = async fn(provider : String) {
        let (a, lease) = claim_dag_attempt(c, provider)
        let id = @runtime.parse_attempt_id(a.attempt_id)
        let exec = "f".repeat(32)
        ignore(c.runtime.start(id, lease, 1, execution_id=exec))
        let grant = c.results.artifact_runtime(id, lease, {
          version: 1,
          execution_id: exec,
          origin: "https://moonhub.example",
        })
        let created = c.results.artifact_rpc(
          grant.token,
          "CreateArtifact",
          artifact_test_request(a, { "name": a.job.id, "version": 4 }),
        )
        (id, lease, artifact_test_url(created, "signed_upload_url"))
      }
      let (id, lease, (artifact, sig)) = create(provider_secret)
      let provider = second_merge_check_provider(
        c,
        @identity.active_user_by_name(pool, "admin"),
      )
      let (_, _, (other, other_sig)) = create(provider)
      ignore(
        ordered_writes(
          pool,
          tx => @db_test.hold_attempt(tx, id),
          () => c.runtime.complete(id, lease, completion(conclusion="failure")),
          () => {
            expect_rejected_upload(() => {
              c.results.stage_artifact_block(
                root, artifact, sig, "YQ==", b"late",
              )
            })
          },
          while_blocked=() => {
            c.results.stage_artifact_block(
              root, other, other_sig, "YQ==", b"live",
            )
          },
        ),
      )
      assert_eq(@db_test.artifact_block_count(pool, artifact), 0L)
      assert_eq(@db_test.artifact_block_count(pool, other), 1L)
    },
    workflow=download_workflow,
  )
}

///|
async test "PostgreSQL blob upload rejects archive commit after cancellation" {
  with_protocol_fixture((c, pool, root, run, _, _) => {
    let (a, grant) = artifact_test_start(c)
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let created = c.results.artifact_rpc(
      grant.token,
      "CreateArtifact",
      artifact_test_request(a, { "name": "archive", "version": 4 }),
    )
    let (artifact, sig) = artifact_test_url(created, "signed_upload_url")
    c.results.stage_artifact_block(root, artifact, sig, "YQ==", b"data")
    let actor = @identity.active_user_by_name(pool, "alice")
    ignore(
      ordered_writes(
        pool,
        tx => @db_test.hold_attempt(tx, id),
        () => c.runtime.cancel_run(actor, protocol_repo, run.number),
        () => {
          expect_rejected_upload(() => {
            c.results.commit_artifact_blocks(root, artifact, sig, ["YQ=="])
          })
        },
      ),
    )
    assert_eq(@db_test.artifact_state(pool, artifact), "pending")
  })
}

///|
async test "PostgreSQL blob upload holds the attempt until block replacement commits" {
  with_protocol_fixture((c, pool, root, _, _, _) => {
    let (a, grant) = artifact_test_start(c)
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let created = c.results.artifact_rpc(
      grant.token,
      "CreateArtifact",
      artifact_test_request(a, { "name": "replace", "version": 4 }),
    )
    let (artifact, sig) = artifact_test_url(created, "signed_upload_url")
    c.results.stage_artifact_block(root, artifact, sig, "YQ==", b"old")
    // The upsert waits on the existing block only after storage I/O.
    ignore(
      ordered_writes(
        pool,
        tx => @db_test.hold_artifact_block(tx, artifact, "YQ=="),
        () => {
          c.results.stage_artifact_block(
            root, artifact, sig, "YQ==", b"replacement",
          )
        },
        () => {
          c.runtime.complete(
            id,
            attempt_secret,
            completion(conclusion="failure"),
          )
        },
      ),
    )
    assert_eq(@db_test.artifact_total_size(pool, artifact).total, 11L)
  })
}

///|
async test "PostgreSQL blob upload cannot evict a cache after completion" {
  with_protocol_fixture((c, pool, root, _, _, _) => {
    let (a, grant) = artifact_test_start(c)
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let old = cache_test_save(c, root, grant.token, "old", b"old")
    let created = c.results.cache_rpc(
      grant.token,
      "CreateCacheEntry",
      cache_test_request("new"),
    )
    let (cache, sig) = artifact_test_url(created, "signed_upload_url")
    ignore(@db_test.set_block_size(pool, 10737418240L, old))
    ignore(
      ordered_writes(
        pool,
        tx => @db_test.hold_attempt(tx, id),
        () => {
          c.runtime.complete(
            id,
            attempt_secret,
            completion(conclusion="failure"),
          )
        },
        () => {
          expect_rejected_upload(() => {
            c.results.stage_artifact_block(root, cache, sig, "YQ==", b"new")
          })
        },
      ),
    )
    assert_eq(@db_test.cache_state(pool, old), "ready")
    assert_eq(@db_test.artifact_block_count(pool, cache), 0L)
  })
}
