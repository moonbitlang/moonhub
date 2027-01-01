///|
async test "webhook authorization subscriptions snapshots and stale configuration" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let policy = Policy::new()
    let id = save_hook(
      pool,
      actor,
      repo,
      0L,
      0L,
      "https://example.com/hook",
      "0123456789abcdef",
      [Issue],
      true,
      policy,
    )
    try ignore(list_hooks(pool, bob, repo)) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("outsider listed hooks")
    }
    @db_test.seed_webhook_membership(pool)
    try ignore(list_hooks(pool, bob, repo)) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("contributor managed hooks")
    }
    let rows = deliveries(pool, actor, repo, id)
    assert_eq(rows.length(), 1)
    ignore(@db_test.rename_issue(pool))
    try delivery_detail(pool, actor, repo, id, 0L) catch {
      @domain.NotFound(message~) => assert_eq(message, "delivery not found")
      err => raise err
    } noraise {
      _ => fail("expected delivery not found")
    }
    let detail = delivery_detail(pool, actor, repo, id, rows[0].id)
    assert_true(
      detail is { payload: value, .. } &&
      value.contains("Before") &&
      value.contains("Hello 世界"),
    )
    assert_false(
      ToJson::to_json(detail).stringify().contains("0123456789abcdef"),
    )
    ignore(
      save_hook(
        pool,
        actor,
        repo,
        id,
        1L,
        "https://example.com/new",
        "",
        [Push],
        true,
        policy,
      ),
    )
    assert_eq(deliveries(pool, actor, repo, id)[0].status, "cancelled")
    try
      ignore(
        save_hook(
          pool,
          actor,
          repo,
          id,
          1L,
          "https://example.com/new",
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
      _ => fail("stale edit accepted")
    }
    ping(pool, actor, repo, id)
    assert_eq(deliveries(pool, actor, repo, id)[0].kind, "ping")
  })
}

///|
test "HMAC SHA256 uses exact bytes and standard signature format" {
  assert_eq(
    signature("key", "The quick brown fox jumps over the lazy dog"),
    "sha256=f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8",
  )
  assert_true(signature("key", "世界") != signature("key", "世"))
}

///|
test "destination URL and private network policy" {
  for
    url in [
      "http://example.com/hook", "https://user@example.com/hook", "https://example.com/#fragment",
      "https://example.com/\r\ninjected", "https://example.com:0/hook", "https://example.com\\@127.0.0.1/hook",
      "https://[::1]/hook",
    ] {
    try ignore(parse_target(url, Policy::new())) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("unsafe URL accepted: " + url)
    }
  }
  assert_eq(
    parse_target("https://example.com/hook?x=1", Policy::new()).path,
    "/hook?x=1",
  )
  let policy = Policy::new(allowed_origins=["http://127.0.0.1:9000"])
  assert_true(
    parse_target("http://127.0.0.1:9000/hook", policy).private_allowed,
  )
  for
    ip in [
      "127.0.0.1", "10.0.0.1", "172.16.0.1", "192.168.0.1", "169.254.169.254", "0.0.0.0",
      "100.64.0.1", "224.0.0.1", "198.18.0.1",
    ] {
    assert_false(public_address(@socket.Addr::parse(ip + ":443")))
  }
  assert_true(public_address(@socket.Addr::parse("8.8.8.8:443")))
}

///|
async test "signed HTTP delivery retry redelivery and redirect rejection" {
  @db_test.with_ssh_test_db(pool => {
    @async.with_task_group(group => {
      let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      defer server.close()
      let port = server.addr.port()
      let origin = "http://127.0.0.1:\{port}"
      let policy = Policy::new(allowed_origins=[origin])
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let id = save_hook(
        pool,
        actor,
        repo,
        0L,
        0L,
        origin + "/hook",
        "0123456789abcdef",
        [Push],
        true,
        policy,
      )
      let seen : Array[String] = []
      let requests : Array[String] = []
      let mut response = 503
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((req, body, conn) => {
          assert_eq(req.path, "/hook")
          let body = body.read_all().text()
          assert_eq(
            req.headers.get("X-MoonHub-Signature-256"),
            Some(signature("0123456789abcdef", body)),
          )
          assert_eq(req.headers.get("X-MoonHub-Event"), Some("ping"))
          assert_true(req.headers.get("X-MoonHub-Event-ID") is Some(_))
          seen.push(req.headers.get("X-MoonHub-Delivery").unwrap())
          requests.push(body)
          conn.send_response(response, "Fixture", extra_headers={
            "Content-Length": "0",
            "Location": "http://127.0.0.1:1/private",
          })
          conn.end_response()
        })
      })
      ping(pool, actor, repo, id)
      assert_true(deliver_next(pool, policy))
      assert_eq(deliveries(pool, actor, repo, id)[0].status, "pending")
      assert_eq(deliveries(pool, actor, repo, id)[0].response_code, 503L)
      assert_false(deliver_next(pool, policy))
      ignore(@db_test.retry_failed_delivery(pool))
      response = 204
      assert_true(deliver_next(pool, policy))
      let delivery = deliveries(pool, actor, repo, id)[0]
      assert_eq(delivery.status, "succeeded")
      assert_eq(delivery.attempts, 2L)
      assert_eq(seen[0], seen[1])
      assert_eq(requests[0], requests[1])
      redeliver(pool, actor, repo, id, delivery.id)
      response = 302
      assert_true(deliver_next(pool, policy))
      assert_eq(deliveries(pool, actor, repo, id)[0].response_code, 302L)
      assert_eq(seen.length(), 3)
      let detail = delivery_detail(pool, actor, repo, id, delivery.id)
      assert_true(detail is { attempts: items, .. } && items.length() == 3)
    })
  })
}

///|
async test "expired leases retry and revoked owners cancel without network" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let id = save_hook(
      pool,
      actor,
      repo,
      0L,
      0L,
      "https://example.com/hook",
      "0123456789abcdef",
      [Push],
      true,
      Policy::new(),
    )
    ping(pool, actor, repo, id)
    let first = claim(pool).unwrap()
    assert_true(claim(pool) is None)
    ignore(@db_test.expire_delivery_claim(pool))
    let second = claim(pool).unwrap()
    assert_eq(first.id, second.id)
    assert_eq(second.attempt, 2L)
    assert_true(first.lease != second.lease)
    pool.with_transaction(tx => {
      @queries.finish_delivery(tx, first, true, 200, "")
    })
    assert_true(@queries.is_current(pool, second))
    {
      let row = @db_test.first_attempt_error(pool)
      assert_eq((row.error : String), "Delivery lease expired")
      ignore(@db_test.expire_delivery_claim(pool))
      @db_test.set_user_status(pool, @db_test.alice_id, "disabled")
    }
    assert_true(claim(pool) is None)
    assert_eq((@db_test.delivery_status(pool) : String), "cancelled")
  })
}

///|
async test "push events include contributors tags deletes and crash recovery independently of CI" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let id = save_hook(
      pool,
      actor,
      repo,
      0L,
      0L,
      "https://example.com/hook",
      "0123456789abcdef",
      [Push],
      true,
      Policy::new(),
    )
    ignore(@db_test.add_bob_to_alice(pool))
    let bob = @identity.active_user_by_name(pool, "bob")
    let sha = @gitops.branch_sha(repo.git_dir(root), "master")
    let zero = "0".repeat(40)
    for
      (index, reference, before, after) in [
        ("a", "refs/heads/new", zero, sha),
        ("b", "refs/tags/v1", zero, sha),
        ("c", "refs/heads/removed", sha, zero),
      ] {
      let updates = "\{before} \{after} \{reference}"
      @repository.record_received_transaction(
        pool,
        bob,
        repo,
        index.repeat(32),
        "prepared",
        updates,
      )
      @repository.record_received_transaction(
        pool,
        bob,
        repo,
        index.repeat(32),
        "committed",
        updates,
      )
      @repository.record_received_transaction(
        pool,
        bob,
        repo,
        index.repeat(32),
        "committed",
        updates,
      )
    }
    assert_eq(deliveries(pool, actor, repo, id).length(), 3)
    assert_true(
      @db_test.ref_events(
        pool,
        @repository.repository_scope(pool, actor, repo).id,
      ).is_empty(),
    )
    @repository.record_received_transaction(
      pool,
      bob,
      repo,
      "d".repeat(32),
      "prepared",
      "\{zero} \{sha} refs/tags/recovered",
    )
    ignore(
      @gitops.merge_git(repo.git_dir(root), [
        "update-ref", "refs/tags/recovered", sha,
      ]),
    )
    @repository.with_repository_write(
      pool,
      root,
      actor,
      @repository.repository_scope(pool, actor, repo),
      (_, _) => (),
    )
    assert_eq(deliveries(pool, actor, repo, id).length(), 4)
    @repository.record_received_transaction(
      pool,
      bob,
      repo,
      "e".repeat(32),
      "prepared",
      "\{zero} \{sha} refs/tags/aborted",
    )
    @repository.record_received_transaction(
      pool,
      bob,
      repo,
      "e".repeat(32),
      "aborted",
      "\{zero} \{sha} refs/tags/aborted",
    )
    assert_eq(deliveries(pool, actor, repo, id).length(), 4)
  })
}

///|
async test "MR discussion reviews merge pushes and pipeline completion emit transaction-local events" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let id = save_hook(
      pool,
      actor,
      repo,
      0L,
      0L,
      "https://example.com/hook",
      "0123456789abcdef",
      [Push, MergeRequest, Review, WorkflowRun],
      true,
      Policy::new(),
    )
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(
      dir, "feature", base, "webhook\n",
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Webhook MR", "Body", "feature", "master", false,
    )
    let opened = deliveries(pool, actor, repo, id)[0]
    assert_true(
      delivery_detail(pool, actor, repo, id, opened.id)
      is { payload: value, .. } &&
      value.contains(head) &&
      value.contains("opened"),
    )
    @collaboration.submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      mr.number,
      {
        head_sha: mr.head_sha.unwrap(),
        target: mr.target,
        merge_base_sha: mr.merge_base_sha.unwrap(),
        check_generation: mr.check_generation,
      },
      Approve("Reviewed"),
    )
    assert_eq(deliveries(pool, actor, repo, id)[0].kind, "review")
    let prepared = @collaboration.prepare_anchored_merge_discussion(
      pool,
      scope,
      actor,
      mr,
      dir,
      Activity(1L),
      None,
      "README.md",
      "new",
      1L,
      1L,
      "Inline body",
    )
    let discussion = @collaboration.create_prepared_merge_discussion(
      pool, scope, actor, mr, prepared,
    )
    ignore(
      @collaboration.reply_merge_discussion(
        pool, scope, actor, mr, discussion, "Reply body",
      ),
    )
    assert_true(
      delivery_detail(
        pool,
        actor,
        repo,
        id,
        deliveries(pool, actor, repo, id)[0].id,
      )
      is { payload: value, .. } &&
      value.contains("Reply body") &&
      value.contains("discussion_id"),
    )
    @collaboration.enqueue_merge(pool, scope, dir, actor, mr.number, {
      range: {
        head_sha: mr.head_sha.unwrap(),
        target: mr.target,
        merge_base_sha: mr.merge_base_sha.unwrap(),
        check_generation: mr.check_generation,
      },
      edit_version: mr.edit_version,
    })
    assert_true(@collaboration.run_next_merge_job(pool, root))
    let merged = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(merged.status, "merged")
    let pushes = deliveries(pool, actor, repo, id).filter(d => d.kind == "push")
    assert_eq(pushes.length(), 1)
    assert_true(
      delivery_detail(pool, actor, repo, id, pushes[0].id)
      is { payload: value, .. } &&
      value.contains(merged.merged_sha) &&
      value.contains(base),
    )
    let sha = @test_support.workflow_commit(
      dir, @test_support.single_job_workflow,
    )
    let run = @pipeline.create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    @runtime.Coordinator::new(pool).cancel_run(actor, repo, run.number)
    let events = deliveries(pool, actor, repo, id).filter(d => {
      d.kind == "workflow_run"
    })
    assert_eq(events.length(), 2)
    assert_true(
      delivery_detail(pool, actor, repo, id, events[0].id)
      is { payload: value, .. } &&
      value.contains("completed") &&
      value.contains("cancelled") &&
      value.contains(sha),
    )
  })
}

///|
async test "deploy key pushes retain machine identity and never authorize CI" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let id = save_hook(
      pool,
      actor,
      repo,
      0L,
      0L,
      "https://example.com/hook",
      "0123456789abcdef",
      [Push],
      true,
      Policy::new(),
    )
    let key = @ssh.add_repository_deploy_key(
      pool,
      actor,
      repo,
      "Machine",
      @ssh.parse_ssh_public_key(@test_support.test_ssh_public_key),
      write_access=true,
    )
    let sha = @gitops.branch_sha(repo.git_dir(root), "master")
    let update = "\{"0".repeat(40)} \{sha} refs/tags/machine"
    @repository.record_deploy_key_webhook_transaction(
      pool,
      scope,
      key,
      "f".repeat(32),
      "prepared",
      update,
    )
    @repository.record_deploy_key_webhook_transaction(
      pool,
      scope,
      key,
      "f".repeat(32),
      "committed",
      update,
    )
    let rows = deliveries(pool, actor, repo, id)
    assert_eq(rows.length(), 1)
    assert_true(
      delivery_detail(pool, actor, repo, id, rows[0].id)
      is { payload: value, .. } &&
      value.contains("deploy_key") &&
      !value.contains("username"),
    )
    assert_true(
      @db_test.ref_events(
        pool,
        @repository.repository_scope(pool, actor, repo).id,
      ).is_empty(),
    )
  })
}

///|
async test "rolled back business events never escape and changed hooks invalidate claimed work" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let policy = Policy::new()
    let id = save_hook(
      pool,
      actor,
      repo,
      0L,
      0L,
      "https://example.com/hook",
      "0123456789abcdef",
      [Issue],
      true,
      policy,
    )
    ignore(@db_test.seed_webhook_issue(pool))
    try
      pool.with_transaction(async fn(tx) -> Unit {
        ignore(@db_test.add_webhook_comment(tx))
        raise @domain.BadRequest(message="rollback")
      })
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("rollback fixture did not fail")
    }
    assert_true(deliveries(pool, actor, repo, id).is_empty())
    ping(pool, actor, repo, id)
    let assignment = claim(pool).unwrap()
    ensure_current_delivery(pool, assignment)
    ignore(
      save_hook(
        pool,
        actor,
        repo,
        id,
        1L,
        "https://example.com/changed",
        "",
        [Issue],
        false,
        policy,
      ),
    )
    try ensure_current_delivery(pool, assignment) catch {
      Rejected => ()
      err => raise err
    } noraise {
      _ => fail("changed webhook retained sending authority")
    }
    assert_eq(deliveries(pool, actor, repo, id)[0].status, "cancelled")
  })
}

///|
test "subscription order is canonical and duplicate choices collapse" {
  let events = parse_events(["ping", "push", "review", "push"])
  assert_eq(events.map(e => e.name()).join(" "), "push review ping")
  assert_eq(
    event_kinds.map(e => e.name()).join(" "),
    "push issue merge_request merge_group review workflow_run check_run deployment_status organization_membership team_membership team_repository ping",
  )
}

///|
test "unsupported and excessive webhook subscriptions are rejected" {
  for names in [["future"], Array::make(event_kinds.length() + 1, "push")] {
    try parse_events(names) catch {
      @domain.BadRequest(message~) =>
        assert_eq(message, "select at least one supported webhook event")
      err => raise err
    } noraise {
      _ => fail("accepted invalid webhook subscriptions")
    }
  }
}

///|
async test "a busy delivery does not block the next delivery on its hook" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let id = save_hook(
      pool,
      actor,
      repo,
      0L,
      0L,
      "https://example.com/hook",
      "0123456789abcdef",
      [Issue],
      true,
      Policy::new(),
    )
    ping(pool, actor, repo, id)
    ping(pool, actor, repo, id)
    pool.with_transaction(tx => {
      let first = @queries.claim_delivery(tx, "first").unwrap()
      let second = @async.with_timeout(3000, () => claim(pool)).unwrap()
      assert_true(second.id > first.id)
      assert_true(claim(pool) is None)
      assert_true(@queries.is_current(pool, second))
    })
    assert_eq(
      deliveries(pool, actor, repo, id)
      .filter(d => d.status == "sending")
      .length(),
      2,
    )
  })
}

///|
async test "hook edits close only outstanding attempts and fence late receipts across redelivery" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let policy = Policy::new()
    let id = save_hook(
      pool,
      actor,
      repo,
      0L,
      0L,
      "https://example.com/hook",
      "0123456789abcdef",
      [Issue],
      true,
      policy,
    )
    ping(pool, actor, repo, id)
    let first = claim(pool).unwrap()
    pool.with_transaction(tx => {
      @queries.finish_delivery(tx, first, false, 503, "unavailable")
    })
    ignore(@db_test.retry_delivery(pool, first.id))
    let retry = claim(pool).unwrap()
    ping(pool, actor, repo, id)
    let other = claim(pool).unwrap()
    ping(pool, actor, repo, id)
    try
      pool.with_transaction(async fn(tx) -> Unit {
        @queries.cancel_deliveries(tx, id)
        raise @domain.BadRequest(message="rollback")
      })
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("cancellation committed")
    }
    assert_true(@queries.is_current(pool, retry))
    assert_true(@queries.is_current(pool, other))
    assert_true(
      delivery_detail(pool, actor, repo, id, retry.id).attempts[1].completed_at.0
      is None,
    )
    ignore(
      save_hook(
        pool,
        actor,
        repo,
        id,
        1L,
        "https://example.com/changed",
        "",
        [Issue],
        true,
        policy,
      ),
    )
    pool.with_transaction(tx => {
      @queries.finish_delivery(tx, other, true, 200, "")
    })
    let rows = deliveries(pool, actor, repo, id)
    assert_eq(rows.length(), 3)
    assert_true(rows.all(d => d.status == "cancelled"))
    assert_eq(rows[0].attempts, 0L)
    assert_true(
      delivery_detail(pool, actor, repo, id, rows[0].id).attempts.is_empty(),
    )
    assert_eq(rows[2].attempts, 2L)
    assert_eq(rows[2].response_code, 503L)
    assert_eq(@db_test.cancelled_webhook_attempts(pool, id), 2L)
    redeliver(pool, actor, repo, id, retry.id)
    let fresh = claim(pool).unwrap()
    assert_eq(fresh.attempt, 3L)
    pool.with_transaction(tx => {
      @queries.finish_delivery(tx, retry, true, 200, "")
    })
    assert_true(@queries.is_current(pool, fresh))
    pool.with_transaction(tx => {
      @queries.finish_delivery(tx, fresh, true, 204, "")
    })
    let history = delivery_detail(pool, actor, repo, id, first.id).attempts
    assert_eq(history.length(), 3)
    assert_eq(history[0].error, "unavailable")
    assert_true(history[0].response_code.0 is Some(code) && code.0 == 503L)
    assert_eq(history[1].error, "Webhook configuration changed")
    assert_true(history[1].response_code.0 is None)
    assert_true(history[2].response_code.0 is Some(code) && code.0 == 204L)
    assert_true(history.all(a => a.completed_at.0 is Some(_)))
    // A second edit before a manual redelivery starts must leave any
    // pre-upgrade gap in attempt history unchanged.
    assert_eq(@db_test.simulate_legacy_cancellation(pool, other.id), 1)
    redeliver(pool, actor, repo, id, other.id)
    pool.with_transaction(tx => @queries.cancel_deliveries(tx, id))
    assert_true(
      delivery_detail(pool, actor, repo, id, other.id).attempts[0].completed_at.0
      is None,
    )
  })
}

///|
async test "org webhooks deliver signed HTTP events on push without repo hooks, retry, reclaim leases, and cancel revoked creators" {
  @test_support.with_repository_test_data((pool, root) => {
    @async.with_task_group(group => {
      let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      defer server.close()
      let port = server.addr.port()
      let origin = "http://127.0.0.1:\{port}"
      let policy = Policy::new(allowed_origins=[origin])
      let alice = @identity.active_user_by_name(pool, "alice")
      let bob = @identity.active_user_by_name(pool, "bob")
      assert_true(@identity.create_team(pool, alice, "acme-wh", "Acme WH"))
      let org = @identity.get_team_by_name_key(pool, "acme-wh").unwrap()
      let org_repo : @domain.RepoId = { owner: "acme-wh", name: "service", }
      @repository.create_managed_repository(
        pool, root, org_repo, "private", false,
      )
      // Configure ONLY an organization webhook (no repository_webhook on acme-wh/service).
      let hook = create_org_hook(
        pool,
        alice,
        org,
        origin + "/org-hook",
        "org-signing-secret-1234",
        [Push, OrganizationMembership],
        true,
        policy,
      )
      let events : Array[String] = []
      let payloads : Array[String] = []
      let mut response = 503
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((req, body, conn) => {
          assert_eq(req.path, "/org-hook")
          let text = body.read_all().text()
          assert_eq(
            req.headers.get("X-MoonHub-Signature-256"),
            Some(signature("org-signing-secret-1234", text)),
          )
          events.push(req.headers.get("X-MoonHub-Event").unwrap())
          payloads.push(text)
          conn.send_response(response, "Fixture", extra_headers={
            "Content-Length": "0",
          })
          conn.end_response()
        })
      })
      // 1) Push to org repo with ZERO repository_webhooks -> must fan out to team_webhook and deliver HTTP!
      let sha = @test_support.workflow_commit(
        org_repo.git_dir(root),
        @test_support.single_job_workflow,
      )
      let updates = "\{"0".repeat(40)} \{sha} refs/heads/org-push"
      @repository.record_received_transaction(
        pool,
        alice,
        org_repo,
        "e".repeat(32),
        "prepared",
        updates,
      )
      @repository.record_received_transaction(
        pool,
        alice,
        org_repo,
        "e".repeat(32),
        "committed",
        updates,
      )
      let before = list_org_deliveries(pool, alice, org, hook.id)
      assert_eq(before.length(), 1)
      assert_eq(before[0].kind, "push")
      assert_eq(before[0].status, "pending")
      // First attempt gets 503 -> backs off as pending
      assert_true(deliver_next(pool, policy))
      let after_503 = list_org_deliveries(pool, alice, org, hook.id)
      assert_eq(after_503[0].status, "pending")
      assert_eq(after_503[0].response_code, 503L)
      assert_eq(after_503[0].attempts, 1L)
      assert_false(deliver_next(pool, policy))
      // Advance retry schedule -> 204 succeeds
      assert_eq(@db_test.retry_team_delivery(pool, after_503[0].id), 1)
      response = 204
      assert_true(deliver_next(pool, policy))
      let after_204 = list_org_deliveries(pool, alice, org, hook.id)
      assert_eq(after_204[0].status, "succeeded")
      assert_eq(after_204[0].response_code, 204L)
      assert_eq(after_204[0].attempts, 2L)
      assert_eq(events, ["push", "push"])
      assert_true(payloads[1].contains("acme-wh/service"))
      // 2) Lease expiry reclaims stalled sending delivery and fences stale finisher.
      @db_test.add_team_member(pool, org.id, bob.id.0, "admin")
      let first_claim = claim_org(pool).unwrap()
      assert_eq(first_claim.kind, "organization_membership")
      assert_true(claim_org(pool) is None)
      assert_eq(@db_test.expire_team_delivery_claim(pool, first_claim.id), 1)
      let reclaimed = claim_org(pool).unwrap()
      assert_eq(reclaimed.id, first_claim.id)
      assert_eq(reclaimed.attempt, 2L)
      // Stale worker cannot finalize the reclaimed attempt.
      pool.with_transaction(tx => {
        @queries.finish_team_delivery(tx, first_claim, true, 200, "")
      })
      assert_true(@queries.is_current_team_delivery(pool, reclaimed))
      pool.with_transaction(tx => {
        @queries.finish_team_delivery(tx, reclaimed, true, 204, "")
      })
      // 3) Revoking the hook creator's org admin role cancels pending deliveries without HTTP.
      let bob_hook = create_org_hook(
        pool,
        bob,
        org,
        origin + "/org-hook",
        "org-signing-secret-1234",
        [OrganizationMembership],
        true,
        policy,
      )
      // Demote bob from admin -> member (triggers team_membership event on bob_hook and revokes bob's admin rights)
      @identity.update_team_member_role(pool, alice, org, bob.id, "member")
      // Drain alice's hook delivery first, then bob_hook's delivery must be cancelled without HTTP.
      let count_before = events.length()
      while deliver_next(pool, policy) {
        ()
      }
      assert_eq(events.length(), count_before + 1)
      let bob_deliveries = list_org_deliveries(pool, alice, org, bob_hook.id)
      assert_eq(bob_deliveries.length(), 1)
      assert_eq(bob_deliveries[0].status, "cancelled")
    })
  })
}
