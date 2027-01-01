///|
async fn org_api_call(
  port : Int32,
  http_method : @http.RequestMethod,
  path : String,
  token : String,
  body : Json?,
) -> (Int32, Json) {
  let client = @http.Client("http://127.0.0.1:\{port}")
  defer client.close()
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "Authorization": "Bearer " + token,
  }
  if body is Some(_) {
    headers["Content-Type"] = "application/json"
  }
  client.request(http_method, "/-/api/v1" + path, extra_headers=headers)
  if body is Some(payload) {
    client.write(payload.stringify())
  }
  let response = client.end_request()
  let raw = client.read_all().text()
  let json = @json.parse(raw) catch { _ => Json::string(raw) }
  (response.code, json)
}

///|
async test "native org API exposes org metadata, members, repos, secrets, and webhooks with role and SSRF checks" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    assert_true(@identity.create_team(pool, alice, "acme-api", "Acme API Org"))
    let org = @identity.get_team_by_name_key(pool, "acme-api").unwrap()
    let org_repo : @domain.RepoId = { owner: "acme-api", name: "service", }
    @repository.create_managed_repository(
      pool, root, org_repo, "private", false,
    )
    let alice_read = @identity.create_access_token(
      pool, alice, "org-read", "read", 1,
    )
    let alice_write = @identity.create_access_token(
      pool, alice, "org-write", "write", 1,
    )
    let bob_read = @identity.create_access_token(
      pool, bob, "bob-read", "read", 1,
    )
    let bob_write = @identity.create_access_token(
      pool, bob, "bob-write", "write", 1,
    )
    // Personal namespace is not an organization
    assert_eq(org_api_call(port, Get, "/orgs/alice", alice_read, None).0, 404)
    // Non-member is denied
    assert_eq(org_api_call(port, Get, "/orgs/acme-api", bob_read, None).0, 403)
    // Add bob as regular member
    @db_test.add_team_member(pool, org.id, bob.id.0, "member")
    // Member can read org summary, members, and repos
    let (status, summary) = org_api_call(
      port,
      Get,
      "/orgs/acme-api",
      bob_read,
      None,
    )
    assert_eq(status, 200)
    assert_true(
      summary
      is {
        "name_key": String("acme-api"),
        "display_name": String("Acme API Org"),
        "kind": String("org"),
        "member_count": String("2"),
        "repository_count": String("1"),
        "role": String("member"),
        ..
      },
      msg=summary.stringify(),
    )
    let (m_status, members_json) = org_api_call(
      port,
      Get,
      "/orgs/acme-api/members",
      bob_read,
      None,
    )
    assert_eq(m_status, 200)
    assert_true(members_json.stringify().contains("\"bob\""))
    let (r_status, repos_json) = org_api_call(
      port,
      Get,
      "/orgs/acme-api/repos",
      bob_read,
      None,
    )
    assert_eq(r_status, 200)
    assert_true(repos_json.stringify().contains("acme-api/service"))
    // Regular member cannot read or mutate org secrets or org webhooks
    assert_eq(
      org_api_call(port, Get, "/orgs/acme-api/secrets", bob_read, None).0,
      403,
    )
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-api/secrets/CI_TOKEN",
        bob_write,
        Some({ "value": "nope" }),
      ).0,
      403,
    )
    assert_eq(
      org_api_call(port, Get, "/orgs/acme-api/webhooks", bob_read, None).0,
      403,
    )
    // Owner CRUDs org secrets (values never returned; stale version rejected)
    let (put_status, created_secret) = org_api_call(
      port,
      Put,
      "/orgs/acme-api/secrets/ci_token",
      alice_write,
      Some({ "value": "super-secret-org-value" }),
    )
    assert_eq(put_status, 200)
    assert_true(created_secret is { "name": String("CI_TOKEN"), .. })
    assert_false(created_secret.stringify().contains("super-secret-org-value"))
    guard created_secret is { "version": String(v1), .. } else {
      fail("missing secret version")
    }
    // Duplicate create without version returns 409
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-api/secrets/CI_TOKEN",
        alice_write,
        Some({ "value": "conflict" }),
      ).0,
      409,
    )
    // Update with current version succeeds
    let (rot_status, rotated) = org_api_call(
      port,
      Put,
      "/orgs/acme-api/secrets/CI_TOKEN",
      alice_write,
      Some({ "value": "rotated-org-secret", "version": v1 }),
    )
    assert_eq(rot_status, 200)
    assert_false(rotated.stringify().contains("rotated-org-secret"))
    guard rotated is { "version": String(v2), .. } else {
      fail("missing rotated secret version")
    }
    let (list_status, secrets_list) = org_api_call(
      port,
      Get,
      "/orgs/acme-api/secrets",
      alice_read,
      None,
    )
    assert_eq(list_status, 200)
    assert_true(secrets_list.stringify().contains("CI_TOKEN"))
    assert_false(secrets_list.stringify().contains("rotated-org-secret"))
    // Stale delete returns 409; current delete returns 200
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-api/secrets/CI_TOKEN?version=" + v1,
        alice_write,
        None,
      ).0,
      409,
    )
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-api/secrets/CI_TOKEN?version=" + v2,
        alice_write,
        None,
      ).0,
      200,
    )
    // Org webhooks enforce SSRF policy (reject loopback) and support new RFC 0002 events
    assert_eq(
      org_api_call(
        port,
        Post,
        "/orgs/acme-api/webhooks",
        alice_write,
        Some({
          "url": "http://127.0.0.1:9999/hook",
          "secret": "signing-secret-123456",
          "events": ["check_run", "deployment_status", "team_membership"],
        }),
      ).0,
      400,
    )
    let (wh_status, created_hook) = org_api_call(
      port,
      Post,
      "/orgs/acme-api/webhooks",
      alice_write,
      Some({
        "url": "https://hooks.example.com/org",
        "secret": "signing-secret-123456",
        "events": ["check_run", "deployment_status", "team_membership"],
      }),
    )
    assert_eq(wh_status, 200)
    assert_false(created_hook.stringify().contains("signing-secret-123456"))
    guard created_hook is { "id": String(hook_id), "version": String(hv), .. } else {
      fail("missing hook id/version")
    }
    let (wh_list_status, wh_list) = org_api_call(
      port,
      Get,
      "/orgs/acme-api/webhooks",
      alice_read,
      None,
    )
    assert_eq(wh_list_status, 200)
    assert_true(wh_list.stringify().contains("team_membership"))
    assert_true(wh_list.stringify().contains("deployment_status"))
    assert_true(wh_list.stringify().contains("check_run"))
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-api/webhooks/" + hook_id + "?version=" + hv,
        alice_write,
        None,
      ).0,
      200,
    )
  })
}

///|
async test "transactional webhook triggers emit team_membership, check_run, and deployment_status events with org fanout" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    assert_true(@identity.create_team(pool, alice, "acme-hooks", "Acme Hooks"))
    let org = @identity.get_team_by_name_key(pool, "acme-hooks").unwrap()
    let org_repo : @domain.RepoId = { owner: "acme-hooks", name: "app", }
    @repository.create_managed_repository(
      pool, root, org_repo, "private", false,
    )
    let alice_read = @identity.create_access_token(
      pool, alice, "read", "read", 1,
    )
    let alice_write = @identity.create_access_token(
      pool, alice, "write", "write", 1,
    )
    // Register org webhook for organization_membership, check_run, and deployment_status events
    let (wh_status, hook_json) = org_api_call(
      port,
      Post,
      "/orgs/acme-hooks/webhooks",
      alice_write,
      Some({
        "url": "https://hooks.example.com/events",
        "secret": "signing-secret-abcdef123",
        "events": ["check_run", "deployment_status", "organization_membership"],
      }),
    )
    assert_eq(wh_status, 200)
    guard hook_json is { "id": String(hook_id), .. } else {
      fail("missing hook id")
    }
    // Verify rolled-back transaction emits zero webhook events
    @db_test.rolled_back_team_member_insert(pool, org.id, bob.id.0)
    assert_eq(@db_test.team_webhook_event_count(pool, org.id), 0L)
    // Commit add -> promote -> remove team member -> 3 team_membership events
    @db_test.add_team_member(pool, org.id, bob.id.0, "member")
    @identity.update_team_member_role(pool, alice, org, bob.id, "admin")
    @identity.remove_team_member(pool, alice, org, bob.id)
    // Create a workflow run with a deployment environment so pipeline_job_deployment fires deployment_status
    let scope = @repository.repository_scope(pool, alice, org_repo)
    let env_id = @db_test.insert_pipeline_environment(
      pool,
      scope.id.0,
      "preview",
    )
    let workflow = @test_support.single_job_workflow.replace_all(
      old="    runs-on:",
      new="    environment:\n      name: preview\n      url: https://preview.example.com/run\n    runs-on:",
    )
    let sha = @test_support.workflow_commit(org_repo.git_dir(root), workflow)
    let run = @pipeline.create_run(
      pool, root, alice, org_repo, "pipeline", ".github/workflows/build.yml",
    )
    @db_test.ensure_run_deployment_and_check_run(
      pool,
      scope.id.0,
      run.id.0,
      alice.id.0,
      sha,
      env_id,
      "https://preview.example.com/run",
    )
    // Inspect deliveries via Native Org API
    let (del_status, del_json) = org_api_call(
      port,
      Get,
      "/orgs/acme-hooks/webhooks/" + hook_id + "/deliveries",
      alice_read,
      None,
    )
    assert_eq(del_status, 200)
    let del_text = del_json.stringify()
    assert_true(del_text.contains("\"organization_membership\""), msg=del_text)
    assert_true(del_text.contains("\"deployment_status\""), msg=del_text)
    assert_true(del_text.contains("\"check_run\""), msg=del_text)
  })
}

///|
async test "MR checks surface candidate-bound HTTPS deployment links and clear stale links on new push" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let head1 = @test_support.merge_test_commit(dir, "preview-mr", base, "v1")
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "Preview link MR", "", "preview-mr", "master", false,
    )
    let candidate = mr.test_merge_sha.unwrap_or(head1)
    // Create a pipeline_run, two jobs (one HTTPS deployment, one non-HTTPS), and bind merge_check to current MR comparison
    @db_test.seed_mr_deployment_check(
      pool,
      scope.id.0,
      alice.id.0,
      mr.id,
      candidate,
      "https://preview.example.com/mr-1",
      "http://insecure.example.com/mr-1",
    )
    // Current comparison exposes ONLY the https:// deployment link
    let (status1, checks1) = org_api_call(
      port,
      Get,
      "/repos/alice/demo/mrs/\{mr.number}/checks",
      read,
      None,
    )
    assert_eq(status1, 200)
    let parsed1 : @v1.MergeChecksResponse = @json.from_json(checks1)
    guard parsed1.deployments is Some(links1) else {
      fail(
        "expected candidate-bound deployment link, got: " + checks1.stringify(),
      )
    }
    assert_eq(links1.length(), 1)
    assert_eq(links1[0].environment, "preview")
    assert_eq(links1[0].url, "https://preview.example.com/mr-1")
    assert_eq(links1[0].state, "approved")
    assert_eq(links1[0].job_key, "deploy-preview")
    assert_eq(links1[0].candidate_sha.0.0, candidate)
    // Push a new commit to the MR head branch -> stale deployment link MUST disappear
    let head2 = @test_support.merge_test_commit(dir, "preview-mr", head1, "v2")
    assert_true(head2 != head1)
    ignore(@collaboration.refresh_merge_request(pool, scope, dir, mr))
    let (status2, checks2) = org_api_call(
      port,
      Get,
      "/repos/alice/demo/mrs/\{mr.number}/checks",
      read,
      None,
    )
    assert_eq(status2, 200)
    let parsed2 : @v1.MergeChecksResponse = @json.from_json(checks2)
    assert_eq(parsed2.deployments, None)
  })
}

///|
async test "native org lifecycle, member management, and invitation API endpoints enforce RBAC and invariants" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let alice_read = @identity.create_access_token(
      pool, alice, "lc-read", "read", 1,
    )
    let alice_write = @identity.create_access_token(
      pool, alice, "lc-write", "write", 1,
    )
    let bob_read = @identity.create_access_token(
      pool, bob, "bob-lc-read", "read", 1,
    )
    let bob_write = @identity.create_access_token(
      pool, bob, "bob-lc-write", "write", 1,
    )
    // Reserved namespace rejected (400)
    assert_eq(
      org_api_call(
        port,
        Post,
        "/orgs",
        alice_write,
        Some({ "name_key": "api", "display_name": "Reserved" }),
      ).0,
      400,
    )
    // Create org via POST /orgs
    let (created_status, created) = org_api_call(
      port,
      Post,
      "/orgs",
      alice_write,
      Some({ "name_key": "acme-lc", "display_name": "Acme Lifecycle" }),
    )
    assert_eq(created_status, 200)
    assert_true(
      created
      is {
        "name_key": String("acme-lc"),
        "display_name": String("Acme Lifecycle"),
        "role": String("owner"),
        ..
      },
      msg=created.stringify(),
    )
    // Duplicate org rejected (409)
    assert_eq(
      org_api_call(
        port,
        Post,
        "/orgs",
        alice_write,
        Some({ "name_key": "acme-lc", "display_name": "Dup" }),
      ).0,
      409,
    )
    // GET /orgs lists alice's orgs and hides it from non-member bob
    let (alice_orgs_status, alice_orgs) = org_api_call(
      port,
      Get,
      "/orgs",
      alice_read,
      None,
    )
    assert_eq(alice_orgs_status, 200)
    assert_true(alice_orgs.stringify().contains("\"acme-lc\""))
    let (bob_orgs_status, bob_orgs) = org_api_call(
      port,
      Get,
      "/orgs",
      bob_read,
      None,
    )
    assert_eq(bob_orgs_status, 200)
    assert_false(bob_orgs.stringify().contains("\"acme-lc\""))
    // Invite bob, list invitations, then revoke invitation
    let (inv_status, inv_json) = org_api_call(
      port,
      Post,
      "/orgs/acme-lc/invitations",
      alice_write,
      Some({ "recipient": "bob", "role": "admin" }),
    )
    assert_eq(inv_status, 200)
    guard inv_json is { "id": String(inv_id), "status": String("sent"), .. } else {
      fail("unexpected invitation response: " + inv_json.stringify())
    }
    let (list_inv_status, list_inv) = org_api_call(
      port,
      Get,
      "/orgs/acme-lc/invitations",
      alice_read,
      None,
    )
    assert_eq(list_inv_status, 200)
    assert_true(list_inv.stringify().contains("\"bob\""))
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-lc/invitations/\{inv_id}",
        alice_write,
        None,
      ).0,
      200,
    )
    // Add bob as member; member cannot PATCH org or view invitations
    let org = @identity.get_team_by_name_key(pool, "acme-lc").unwrap()
    @db_test.add_team_member(pool, org.id, bob.id.0, "member")
    assert_eq(
      org_api_call(
        port,
        Patch,
        "/orgs/acme-lc",
        bob_write,
        Some({ "display_name": "Nope" }),
      ).0,
      403,
    )
    assert_eq(
      org_api_call(port, Get, "/orgs/acme-lc/invitations", bob_read, None).0,
      403,
    )
    // Owner promotes bob to admin via PATCH /orgs/:org/members/:user
    let (promote_status, promoted) = org_api_call(
      port,
      Patch,
      "/orgs/acme-lc/members/bob",
      alice_write,
      Some({ "role": "admin" }),
    )
    assert_eq(promote_status, 200)
    assert_true(
      promoted is { "name_key": String("bob"), "role": String("admin"), .. },
      msg=promoted.stringify(),
    )
    // Admin bob can rename display_name, cannot demote owner alice, cannot delete org
    let (patch_status, patched) = org_api_call(
      port,
      Patch,
      "/orgs/acme-lc",
      bob_write,
      Some({ "display_name": "Acme Updated" }),
    )
    assert_eq(patch_status, 200)
    assert_true(patched is { "display_name": String("Acme Updated"), .. })
    assert_eq(
      org_api_call(
        port,
        Patch,
        "/orgs/acme-lc/members/alice",
        bob_write,
        Some({ "role": "member" }),
      ).0,
      403,
    )
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-lc?confirm=acme-lc",
        bob_write,
        None,
      ).0,
      403,
    )
    // Owner removes bob via DELETE /orgs/:org/members/:user
    assert_eq(
      org_api_call(port, Delete, "/orgs/acme-lc/members/bob", alice_write, None).0,
      200,
    )
    // Cannot delete non-empty org (has a repository)
    @repository.create_managed_repository(
      pool,
      root,
      { owner: "acme-lc", name: "blocker", },
      "private",
      false,
    )
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-lc?confirm=acme-lc",
        alice_write,
        None,
      ).0,
      400,
    )
    // Create a fresh empty org with secret + webhook, confirm missing ?confirm= fails 400 and matching ?confirm= succeeds 200
    assert_eq(
      org_api_call(
        port,
        Post,
        "/orgs",
        alice_write,
        Some({ "name_key": "acme-empty", "display_name": "Acme Empty" }),
      ).0,
      200,
    )
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-empty/secrets/SHARED_KEY",
        alice_write,
        Some({ "value": "cleanup-secret" }),
      ).0,
      200,
    )
    assert_eq(
      org_api_call(
        port,
        Post,
        "/orgs/acme-empty/webhooks",
        alice_write,
        Some({
          "url": "https://example.com/empty-org-hook",
          "secret": "0123456789abcdef",
          "events": ["team_membership"],
        }),
      ).0,
      200,
    )
    assert_eq(
      org_api_call(port, Delete, "/orgs/acme-empty", alice_write, None).0,
      400,
    )
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-empty?confirm=acme-empty",
        alice_write,
        None,
      ).0,
      200,
    )
    assert_eq(
      org_api_call(port, Get, "/orgs/acme-empty", alice_read, None).0,
      404,
    )
    // Org webhook PATCH, ping, and delivery redeliver via Native API
    let (h_status, h_json) = org_api_call(
      port,
      Post,
      "/orgs/acme-lc/webhooks",
      alice_write,
      Some({
        "url": "https://example.com/hook-v1",
        "secret": "0123456789abcdef",
        "events": ["push"],
      }),
    )
    assert_eq(h_status, 200)
    guard h_json is { "id": String(hook_id), "version": String(hook_ver), .. } else {
      fail("unexpected webhook create: " + h_json.stringify())
    }
    assert_eq(
      org_api_call(
        port,
        Post,
        "/orgs/acme-lc/webhooks/\{hook_id}/ping",
        alice_write,
        Some({}),
      ).0,
      200,
    )
    let (u_status, u_json) = org_api_call(
      port,
      Patch,
      "/orgs/acme-lc/webhooks/\{hook_id}",
      alice_write,
      Some({
        "version": hook_ver,
        "url": "https://example.com/hook-v2",
        "events": ["push", "issue"],
        "active": true,
      }),
    )
    assert_eq(u_status, 200)
    assert_true(
      u_json
      is {
        "url": String("https://example.com/hook-v2"),
        "version": String("2"),
        ..
      },
      msg=u_json.stringify(),
    )
    let (d_status, d_json) = org_api_call(
      port,
      Get,
      "/orgs/acme-lc/webhooks/\{hook_id}/deliveries",
      alice_read,
      None,
    )
    assert_eq(d_status, 200)
    guard d_json
      is {
        "items": [
          { "id": String(del_id), "status": String("cancelled"), .. },
          ..,
        ],
        ..
      } else {
      fail("expected cancelled delivery after update: " + d_json.stringify())
    }
    assert_eq(
      org_api_call(
        port,
        Post,
        "/orgs/acme-lc/webhooks/\{hook_id}/deliveries/\{del_id}/redeliver",
        alice_write,
        Some({}),
      ).0,
      200,
    )
  })
}
