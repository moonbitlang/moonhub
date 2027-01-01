///|
async test "organization webhook worker delivers pending team deliveries with signature" {
  @db_test.with_ssh_test_db(pool => {
    @async.with_task_group(group => {
      let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      defer server.close()
      let origin = "http://127.0.0.1:\{server.addr.port()}"
      let received : Ref[String] = { val: "", }
      group.spawn_bg(no_wait=true, () => {
        let (conn, _) = server.accept()
        defer conn.close()
        let buf = conn.read_some(max_len=8192)
        if buf is Some(bytes) {
          received.val = @utf8.decode_lossy(bytes)
        }
        @io.Writer::write(
          conn, "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n",
        )
      })
      let alice = @identity.active_user_by_name(pool, "alice")
      assert_true(@identity.create_team(pool, alice, "acme", "Acme Org"))
      let team = @identity.get_team_by_name_key(pool, "acme").unwrap()
      let policy = Policy::new(allowed_origins=[origin])
      let hook = create_org_hook(
        pool,
        alice,
        team,
        origin + "/org-hook",
        "0123456789abcdef",
        [OrganizationMembership],
        true,
        policy,
      )
      // Trigger a real organization_membership webhook event via SQL trigger.
      let bob = @identity.active_user_by_name(pool, "bob")
      @db_test.add_team_member(pool, team.id, bob.id.0, "member")
      let before = list_org_deliveries(pool, alice, team, hook.id)
      assert_eq(before.length(), 1)
      assert_eq(before[0].status, "pending")
      assert_true(deliver_next(pool, policy))
      let after = list_org_deliveries(pool, alice, team, hook.id)
      assert_eq(after[0].status, "succeeded")
      assert_eq(after[0].response_code, 204L)
      assert_eq(after[0].attempts, 1L)
      assert_true(
        received.val.contains("X-MoonHub-Event: organization_membership"),
      )
      assert_true(received.val.contains("X-MoonHub-Signature-256: sha256="))
      assert_false(deliver_next(pool, policy))
    })
  })
}

///|
async test "organization webhook worker retries HTTP 500 and cancels revoked creator deliveries" {
  @db_test.with_ssh_test_db(pool => {
    @async.with_task_group(group => {
      let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      defer server.close()
      let origin = "http://127.0.0.1:\{server.addr.port()}"
      group.spawn_bg(no_wait=true, () => {
        let (conn, _) = server.accept()
        defer conn.close()
        ignore(conn.read_some(max_len=8192))
        @io.Writer::write(
          conn, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n",
        )
      })
      let alice = @identity.active_user_by_name(pool, "alice")
      let bob = @identity.active_user_by_name(pool, "bob")
      assert_true(@identity.create_team(pool, alice, "beta", "Beta Org"))
      let team = @identity.get_team_by_name_key(pool, "beta").unwrap()
      @db_test.add_team_member(pool, team.id, bob.id.0, "admin")
      let policy = Policy::new(allowed_origins=[origin])
      let hook = create_org_hook(
        pool,
        bob,
        team,
        origin + "/org-retry",
        "fedcba9876543210",
        [OrganizationMembership],
        true,
        policy,
      )
      // Trigger a real organization_membership webhook event via role change.
      @identity.update_team_member_role(pool, alice, team, bob.id, "owner")
      assert_true(deliver_next(pool, policy))
      let retried = list_org_deliveries(pool, alice, team, hook.id)
      assert_eq(retried[0].status, "pending")
      assert_eq(retried[0].response_code, 500L)
      assert_eq(retried[0].attempts, 1L)
      // Demote creator bob from owner to member; pending deliveries must be cancelled without sending.
      @identity.update_team_member_role(pool, alice, team, bob.id, "member")
      assert_false(deliver_next(pool, policy))
      let cancelled = list_org_deliveries(pool, alice, team, hook.id)
      assert_true(cancelled.iter().all(d => d.status == "cancelled"))
    })
  })
}

///|
async test "schema 98 triggers fan out issue, merge_request, review, merge-push, and workflow_run to org webhooks without repo webhooks" {
  @db_test.with_ssh_test_db(pool => {
    @async.with_task_group(group => {
      let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      defer server.close()
      let origin = "http://127.0.0.1:\{server.addr.port()}"
      let received_events : Array[String] = []
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((req, body, conn) => {
          let payload = body.read_all().text()
          assert_eq(
            req.headers.get("X-MoonHub-Signature-256"),
            Some(signature("0123456789abcdef", payload)),
          )
          received_events.push(req.headers.get("X-MoonHub-Event").unwrap_or(""))
          conn.send_response(204, "No Content", extra_headers={
            "Content-Length": "0",
          })
          conn.end_response()
        })
      })
      let alice = @identity.active_user_by_name(pool, "alice")
      let bob = @identity.active_user_by_name(pool, "bob")
      assert_true(
        @identity.create_team(pool, alice, "acme-triggers", "Acme Triggers"),
      )
      let team = @identity.get_team_by_name_key(pool, "acme-triggers").unwrap()
      @db_test.add_team_member(pool, team.id, bob.id.0, "member")
      let repo_id = @db_test.create_org_repository(pool, team.id, "app")
      let policy = Policy::new(allowed_origins=[origin])
      // Note: ZERO repository_webhook rows exist on acme-triggers/app.
      let hook = create_org_hook(
        pool,
        alice,
        team,
        origin + "/org-all",
        "0123456789abcdef",
        [Issue, MergeRequest, Review, Push, WorkflowRun],
        true,
        policy,
      )
      @db_test.trigger_org_repo_issue_activity(pool, repo_id, alice.id.0, 1L)
      @db_test.trigger_org_repo_merge_review_and_pipeline(
        pool,
        repo_id,
        alice.id.0,
        bob.id.0,
      )
      let pending = list_org_deliveries(pool, alice, team, hook.id)
      // 1 issue + 2 merge_request (opened, merged) + 3 review (req gen1, req gen2, approved) + 1 push (merge-push) + 2 workflow_run (queued, completed) = 9
      assert_eq(pending.length(), 9)
      let mut delivered = 0
      while deliver_next(pool, policy) {
        delivered += 1
      }
      assert_eq(delivered, 9)
      let after = list_org_deliveries(pool, alice, team, hook.id)
      assert_true(after.iter().all(d => d.status == "succeeded"))
      let count_kind = fn(kind : String) -> Int32 {
        received_events.filter(e => e == kind).length()
      }
      assert_eq(count_kind("issue"), 1)
      assert_eq(count_kind("merge_request"), 2)
      assert_eq(count_kind("review"), 3)
      assert_eq(count_kind("push"), 1)
      assert_eq(count_kind("workflow_run"), 2)
      // Negative check: an org webhook subscribed only to push must not emit orphan issue events.
      assert_true(
        @identity.create_team(pool, alice, "acme-push-only", "Acme Push Only"),
      )
      let push_team = @identity.get_team_by_name_key(pool, "acme-push-only").unwrap()
      let quiet_repo_id = @db_test.create_org_repository(
        pool,
        push_team.id,
        "quiet",
      )
      let _ = create_org_hook(
        pool,
        alice,
        push_team,
        origin + "/org-push",
        "0123456789abcdef",
        [Push],
        true,
        policy,
      )
      @db_test.trigger_org_repo_issue_activity(
        pool,
        quiet_repo_id,
        alice.id.0,
        1L,
      )
      assert_eq(@db_test.repo_webhook_event_count(pool, quiet_repo_id), 0L)
      assert_eq(@db_test.team_webhook_event_count(pool, push_team.id), 0L)
    })
  })
}

///|
async test "organization webhook update, ping, and redeliver preserve secret and enforce version and active state" {
  @db_test.with_ssh_test_db(pool => {
    @async.with_task_group(group => {
      let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      defer server.close()
      let origin = "http://127.0.0.1:\{server.addr.port()}"
      let seen_events : Array[(String, String)] = []
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((req, body, conn) => {
          let payload = body.read_all().text()
          let sig = req.headers.get("X-MoonHub-Signature-256").unwrap_or("")
          assert_eq(sig, signature("0123456789abcdef", payload))
          seen_events.push(
            (req.path, req.headers.get("X-MoonHub-Event").unwrap_or("")),
          )
          conn.send_response(204, "No Content", extra_headers={
            "Content-Length": "0",
          })
          conn.end_response()
        })
      })
      let alice = @identity.active_user_by_name(pool, "alice")
      assert_true(
        @identity.create_team(pool, alice, "acme-hookops", "Acme HookOps"),
      )
      let team = @identity.get_team_by_name_key(pool, "acme-hookops").unwrap()
      let policy = Policy::new(allowed_origins=[origin])
      let hook1 = create_org_hook(
        pool,
        alice,
        team,
        origin + "/v1",
        "0123456789abcdef",
        [Push],
        true,
        policy,
      )
      let hook2 = create_org_hook(
        pool,
        alice,
        team,
        origin + "/other",
        "fedcba9876543210",
        [Ping],
        true,
        policy,
      )
      // Ping addresses ONLY hook1 even though hook2 subscribes to ping
      ping_org_hook(pool, alice, team, hook1.id)
      assert_eq(list_org_deliveries(pool, alice, team, hook1.id).length(), 1)
      assert_eq(list_org_deliveries(pool, alice, team, hook2.id).length(), 0)
      // Update hook1 URL without passing secret -> preserves signing secret, bumps version, cancels pending ping
      let updated = update_org_hook(
        pool,
        alice,
        team,
        hook1.id,
        hook1.version,
        origin + "/v2",
        "",
        [Push, Issue],
        true,
        policy,
      )
      assert_eq(updated.version, 2L)
      assert_eq(updated.url, origin + "/v2")
      let cancelled_id = list_org_deliveries(pool, alice, team, hook1.id)[0].id
      assert_eq(
        list_org_deliveries(pool, alice, team, hook1.id)[0].status,
        "cancelled",
      )
      // Stale version update is rejected
      try
        ignore(
          update_org_hook(
            pool,
            alice,
            team,
            hook1.id,
            1L,
            origin + "/stale",
            "",
            [Push],
            true,
            policy,
          ),
        )
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("expected stale update rejection")
      }
      // Redeliver the cancelled ping -> sends to /v2 with preserved secret
      redeliver_org_delivery(pool, alice, team, hook1.id, cancelled_id)
      assert_true(deliver_next(pool, policy))
      assert_eq(
        list_org_deliveries(pool, alice, team, hook1.id)[0].status,
        "succeeded",
      )
      assert_eq(seen_events, [("/v2", "ping")])
    })
  })
}

///|
async test "team_membership and team_repository triggers deliver signed payloads for flat org teams" {
  @db_test.with_ssh_test_db(pool => {
    @async.with_task_group(group => {
      let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      defer server.close()
      let origin = "http://127.0.0.1:\{server.addr.port()}"
      let received : Array[(String, String)] = []
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((req, body, conn) => {
          let payload = body.read_all().text()
          assert_eq(
            req.headers.get("X-MoonHub-Signature-256"),
            Some(signature("team-secret-01234567", payload)),
          )
          received.push(
            (req.headers.get("X-MoonHub-Event").unwrap_or(""), payload),
          )
          conn.send_response(204, "No Content", extra_headers={
            "Content-Length": "0",
          })
          conn.end_response()
        })
      })
      let alice = @identity.active_user_by_name(pool, "alice")
      let bob = @identity.active_user_by_name(pool, "bob")
      assert_true(
        @identity.create_team(pool, alice, "acme-flat-hooks", "Acme Flat Hooks"),
      )
      let org = @identity.get_team_by_name_key(pool, "acme-flat-hooks").unwrap()
      @db_test.add_team_member(pool, org.id, bob.id.0, "member")
      ignore(@db_test.create_org_repository(pool, org.id, "core"))
      let policy = Policy::new(allowed_origins=[origin])
      let hook = create_org_hook(
        pool,
        alice,
        org,
        origin + "/team-hook",
        "team-secret-01234567",
        [TeamMembership, TeamRepository],
        true,
        policy,
      )
      let flat_team = @identity.create_org_team(
        pool, alice, org, "backend", "Backend",
      )
      assert_eq(flat_team.slug, "backend")
      ignore(
        @identity.set_org_team_member(
          pool, alice, org, "backend", "bob", "member",
        ),
      )
      ignore(
        @identity.set_org_team_member(
          pool, alice, org, "backend", "bob", "maintainer",
        ),
      )
      ignore(
        @identity.set_org_team_repository(
          pool, alice, org, "backend", "core", "read",
        ),
      )
      ignore(
        @identity.set_org_team_repository(
          pool, alice, org, "backend", "core", "write",
        ),
      )
      @identity.remove_org_team_repository(pool, alice, org, "backend", "core")
      @identity.remove_org_team_member(pool, alice, org, "backend", "bob")
      let pending = list_org_deliveries(pool, alice, org, hook.id)
      assert_eq(pending.length(), 6)
      let mut delivered = 0
      while deliver_next(pool, policy) {
        delivered += 1
      }
      assert_eq(delivered, 6)
      let tm_events = received.filter(e => e.0 == "team_membership")
      let tr_events = received.filter(e => e.0 == "team_repository")
      assert_eq(tm_events.length(), 3)
      assert_eq(tr_events.length(), 3)
      assert_true(
        tm_events.any(e => {
          e.1.contains("\"event\": \"team_membership\"") &&
          e.1.contains("\"action\": \"added\"") &&
          e.1.contains("\"organization\": \"acme-flat-hooks\"") &&
          e.1.contains("\"slug\": \"backend\"") &&
          e.1.contains("\"username\": \"bob\"") &&
          e.1.contains("\"role\": \"member\"")
        }),
      )
      assert_true(
        tm_events.any(e => {
          e.1.contains("\"action\": \"role_updated\"") &&
          e.1.contains("\"role\": \"maintainer\"")
        }),
      )
      assert_true(
        tm_events.any(e => {
          e.1.contains("\"action\": \"removed\"") &&
          e.1.contains("\"slug\": \"backend\"")
        }),
      )
      assert_true(
        tr_events.any(e => {
          e.1.contains("\"event\": \"team_repository\"") &&
          e.1.contains("\"action\": \"added\"") &&
          e.1.contains("\"organization\": \"acme-flat-hooks\"") &&
          e.1.contains("\"slug\": \"backend\"") &&
          e.1.contains("\"name\": \"core\"") &&
          e.1.contains("\"role\": \"read\"")
        }),
      )
      assert_true(
        tr_events.any(e => {
          e.1.contains("\"action\": \"role_updated\"") &&
          e.1.contains("\"role\": \"write\"")
        }),
      )
      assert_true(
        tr_events.any(e => {
          e.1.contains("\"action\": \"removed\"") &&
          e.1.contains("\"name\": \"core\"")
        }),
      )
    })
  })
}
