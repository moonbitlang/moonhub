///|
// Bob authors the pull request without a manager push or prior CI approval.
async fn activation_fixture(
  pool : @database.Database,
  root : String,
  draft~ : Bool = true,
) -> (@repository.RepositoryScope, String, @collaboration.MergeRequest) {
  let repo : @domain.RepoId = { owner: "alice", name: "demo", }
  let dir = repo.git_dir(root)
  let owner = @identity.active_user_by_name(pool, "alice")
  let scope = @repository.repository_scope(pool, owner, repo)
  ignore(@db_test.add_bob_to_alice(pool))
  let author = @identity.active_user_by_name(pool, "bob")
  let base = @test_support.workflow_commit(
    dir, @test_support.single_job_workflow,
  )
  ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
  ignore(
    @test_support.merge_test_commit(
      dir,
      "topic",
      base,
      "first\n",
      preserve_files=true,
    ),
  )
  @collaboration.save_branch_rule(
    pool,
    scope,
    dir,
    owner,
    "master",
    Protect({
      approvals: 0L,
      checks: [
        @collaboration.parse_required_check(".github/workflows/build.yml"),
      ],
      allow_self_approval: false,
      merge_queue: Clear,
    }),
  )
  let mr = @collaboration.create_merge_request(
    pool, scope, dir, author, "Activation", "", "topic", "master", draft,
  )
  if !draft {
    @collaboration.edit_merge_request(pool, scope, author, mr, Close(dir))
  }
  (scope, dir, @collaboration.require_merge_request(pool, scope, mr.number))
}

///|
let activation_path = "/alice/demo/merge-requests/1"

///|
// Read only this action's form. Other forms on the page may show different SHAs.
fn activation_fields(html : String, action : String) -> String {
  let start = html.find("action=\"\{activation_path}/\{action}\"").unwrap()
  let end = start + html[start:].find("</form>").unwrap()
  let form = html[start:end].to_owned()
  let fields = [
    "csrf_token", "head_sha", "base_sha", "target", "check_generation", "edit_version",
  ]
  if form.contains("name=\"target_sha\"") {
    fields.push("target_sha")
  }
  fields
  .map(key => {
    let value = @http_test.extract_attr(form, "name=\"\{key}\"", "value=\"")
    "\{key}=\{value}"
  })
  .join("&")
}

///|
async test "Ready rejects incomplete forms and unobserved Git changes before refresh" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let (scope, dir, draft) = activation_fixture(pool, root)
    let (_, html) = @http_test.http_get_path_with_cookie(
      port, activation_path, alice,
    )
    let fields = activation_fields(html, "ready")
    assert_false(fields.contains("target_sha="))
    let url = activation_path + "/ready"
    let missing = fields.replace_all(
      old="&base_sha=\{draft.merge_base_sha.unwrap()}",
      new="",
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(port, url, missing, alice).0.code,
      400,
    )
    ignore(
      @test_support.merge_test_commit(
        dir,
        "topic",
        draft.head_sha.unwrap(),
        "second\n",
        preserve_files=true,
      ),
    )
    let (response, page) = @http_test.http_post_path_with_cookie(
      port, url, fields, alice,
    )
    assert_eq(response.code, 409)
    assert_true(page.contains("reload and review"))
    let current = @collaboration.require_merge_request(
      pool,
      scope,
      draft.number,
    )
    assert_true(current.draft)
    assert_eq(current.edit_version, draft.edit_version)
    assert_eq(@db_test.execution_approval_count(pool), 0)
    assert_false(
      @collaboration.list_merge_activity(pool, current, 1L).any(a => {
        a.kind == "ready"
      }),
    )
    assert_false(@pipeline.run_next_workflow_event(pool, root))
  })
}

///|
async test "Ready expires when a branch returns to its original SHA" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let (scope, dir, draft) = activation_fixture(pool, root)
    let (coords, _) = review_fixture(pool, scope)
    let (_, html) = @http_test.http_get_path_with_cookie(
      port,
      activation_path + "?" + coords,
      alice,
    )
    let fields = activation_fields(html, "ready")
    assert_true(fields.contains("target_sha=\{draft.target_sha.unwrap()}"))
    let head = draft.head_sha.unwrap()
    let next = @test_support.merge_test_commit(
      dir,
      "topic",
      head,
      "second\n",
      preserve_files=true,
    )
    reconcile_direct_branch_change(pool, root, draft.id)
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/topic", head, next]),
    )
    reconcile_direct_branch_change(pool, root, draft.id)
    let restored = @collaboration.require_merge_request(
      pool,
      scope,
      draft.number,
    )
    assert_eq(restored.head_sha, draft.head_sha)
    assert_eq(restored.edit_version, draft.edit_version)
    assert_true(restored.check_generation > draft.check_generation)
    let (response, page) = @http_test.http_post_path_with_cookie(
      port,
      activation_path + "/ready",
      fields,
      alice,
    )
    assert_eq(response.code, 409)
    assert_true(page.contains("check generation changed"))
    assert_true(
      @collaboration.require_merge_request(pool, scope, draft.number).draft,
    )
    assert_eq(@db_test.execution_approval_count(pool), 0)
    assert_false(@pipeline.run_next_workflow_event(pool, root))
  })
}

///|
async test "Reopen refreshes a changed head and waits for explicit CI approval" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let (scope, dir, closed) = activation_fixture(pool, root, draft=false)
    let (_, html) = @http_test.http_get_path_with_cookie(
      port, activation_path, alice,
    )
    let fields = activation_fields(html, "reopen")
    let next = @test_support.merge_test_commit(
      dir,
      "topic",
      closed.head_sha.unwrap(),
      "while closed\n",
      preserve_files=true,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        activation_path + "/reopen",
        fields,
        alice,
      ).0.code,
      303,
    )
    let reopened = @collaboration.require_merge_request(
      pool,
      scope,
      closed.number,
    )
    assert_eq(reopened.status, "open")
    assert_eq(reopened.head_sha, Some(next))
    assert_eq(@db_test.execution_approval_count(pool), 0)
    assert_eq(
      @collaboration.merge_checks(pool, reopened)[0].state,
      "awaiting_approval",
    )
    let (_, posted) = review_fixture(pool, scope)
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        activation_path + "/approve-checks",
        "csrf_token=\{csrf}&\{posted}",
        alice,
      ).0.code,
      303,
    )
    assert_eq(@db_test.execution_approval_count(pool), 1)
    assert_true(@pipeline.run_next_merge_check(pool, root))
    assert_eq(@collaboration.merge_checks(pool, reopened)[0].state, "queued")
  })
}

///|
async test "Historical and incomplete Reopen forms confer no execution approval" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let (scope, dir, closed) = activation_fixture(pool, root, draft=false)
    let owner = @identity.active_user_by_name(pool, "alice")
    let (coords, _) = review_fixture(pool, scope)
    let path = activation_path + "/reopen"
    let (_, html) = @http_test.http_get_path_with_cookie(
      port, activation_path, alice,
    )
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let legacy = "csrf_token=\{csrf}&edit_version=\{closed.edit_version}"
    assert_eq(
      @http_test.http_post_path_with_cookie(port, path, legacy, alice).0.code,
      303,
    )
    assert_eq(@db_test.execution_approval_count(pool), 0)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "topic",
        closed.head_sha.unwrap(),
        "new head\n",
        preserve_files=true,
      ),
    )
    reconcile_direct_branch_change(pool, root, closed.id)
    let updated = @collaboration.require_merge_request(
      pool,
      scope,
      closed.number,
    )
    @collaboration.edit_merge_request(pool, scope, owner, updated, Close(dir))
    let (_, archived) = @http_test.http_get_path_with_cookie(
      port,
      activation_path + "?" + coords,
      alice,
    )
    let fields = activation_fields(archived, "reopen")
    assert_true(fields.contains("head_sha=\{closed.head_sha.unwrap()}"))
    assert_eq(
      @http_test.http_post_path_with_cookie(port, path, fields, alice).0.code,
      303,
    )
    let reopened = @collaboration.require_merge_request(
      pool,
      scope,
      closed.number,
    )
    assert_eq(reopened.head_sha, updated.head_sha)
    assert_eq(
      @collaboration.merge_checks(pool, reopened)[0].state,
      "awaiting_approval",
    )
    assert_eq(@db_test.execution_approval_count(pool), 0)
  })
}

///|
async test "Only managers authorize checks on unchanged Ready and Reopen forms" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let (scope, dir, draft) = activation_fixture(pool, root)
    let owner = @identity.active_user_by_name(pool, "alice")
    let mut approvals = 0
    for (cookie, manager) in [(bob, false), (alice, true)] {
      for action in ["ready", "reopen"] {
        let (_, html) = @http_test.http_get_path_with_cookie(
          port, activation_path, cookie,
        )
        let fields = activation_fields(html, action)
        assert_eq(
          @http_test.http_post_path_with_cookie(
            port,
            activation_path + "/" + action,
            fields,
            cookie,
          ).0.code,
          303,
        )
        let active = @collaboration.require_merge_request(
          pool,
          scope,
          draft.number,
        )
        assert_eq(active.status, "open")
        assert_false(active.draft)
        let check = @collaboration.merge_checks(pool, active)[0]
        if manager {
          approvals += 1
          assert_eq(check.state, "pending")
        } else {
          assert_eq(check.state, "awaiting_approval")
        }
        assert_eq(@db_test.execution_approval_count(pool), approvals)
        if action == "ready" {
          @collaboration.edit_merge_request(
            pool,
            scope,
            owner,
            active,
            Close(dir),
          )
        } else if !manager {
          @collaboration.edit_merge_request(
            pool,
            scope,
            owner,
            active,
            Draft(dir),
          )
        }
      }
    }
  })
}
