///|
async test "REST never refreshes stale reviews or redirects merge intent after a retarget" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let merge = @identity.create_access_token(pool, actor, "merge", "merge", 1)
    let write = @identity.create_access_token(
      pool, reviewer, "review", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/release", base]))
    let source = @test_support.merge_test_commit(dir, "topic", base, "topic")
    let issue = @collaboration.create_issue(
      pool,
      scope,
      actor,
      "Still open",
      "",
      None,
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Review", "", "topic", "master", false,
    )
    let path = "/repos/alice/demo/mrs/\{mr.number}"
    let prefix = "/-/api/v1"
    let (_, detail) = @http_test.api_request(port, path, merge, None, prefix~)
    guard detail
      is {
        "mr": {
          "head": { "sha": head, .. },
          "base": { "ref": target, .. },
          "merge_base_sha": ancestor,
          "check_generation": generation,
          "edit_version": edit,
          ..
        },
        ..
      } else {
      fail("missing observed coordinates")
    }
    let review : Map[String, Json] = {
      "commit_id": head,
      "target": target,
      "merge_base_sha": ancestor,
      "check_generation": generation,
      "decision": "approved",
    }
    let confirm : Map[String, Json] = {
      "sha": head,
      "target": target,
      "merge_base_sha": ancestor,
      "check_generation": generation,
      "edit_version": edit,
    }
    async fn reject(
      action : String,
      fields : Map[String, Json],
      code : String,
    ) -> Unit {
      let token = if action == "review" { write } else { merge }
      let (status, data) = @http_test.api_request(
        port,
        path + "/" + action,
        token,
        Some(Json::object(fields)),
        prefix~,
      )
      assert_eq(
        status,
        if code == "invalid_request" {
          400
        } else {
          409
        },
        msg=data.stringify(),
      )
      assert_true(
        data is { "error": { "code": String(actual), .. }, .. } &&
        actual == code,
        msg=data.stringify(),
      )
    }
    for
      (action, fields) in [
        ("review", review),
        ("merge", confirm),
        ("jump-queue", confirm),
      ] {
      for key, _ in fields {
        let partial = fields.copy()
        partial.remove(key)
        reject(action, partial, "invalid_request")
      }
    }
    let (status, _) = @http_test.api_request(
      port,
      path + "/edit",
      merge,
      Some({ "edit_version": edit, "description": "Closes #\{issue}" }),
      prefix~,
    )
    assert_eq(status, 200)
    assert_eq(
      @http_test.api_request(
        port,
        path + "/review",
        write,
        Some(Json::object(review)),
        prefix~,
      ).0,
      200,
    )
    assert_eq(@collaboration.merge_review_counts(pool, scope, mr), (1L, 0L))
    reject("merge", confirm, "stale_edit_version")
    assert_eq(@collaboration.require_issue(pool, scope, issue).status, "open")
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).job_status,
      "",
    )
    for
      (version, branch, code) in [
        ("2", "release", "stale_target"),
        ("3", "master", "stale_generation"),
      ] {
      let (status, _) = @http_test.api_request(
        port,
        path + "/edit",
        merge,
        Some({ "edit_version": version, "target": branch }),
        prefix~,
      )
      assert_eq(status, 200)
      let current = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(current.head_sha, Some(source))
      assert_eq(current.merge_base_sha, Some(base))
      let count = @collaboration.list_merge_activity(pool, current, 1L).length()
      for decision in ["approved", "changes_requested", "withdrawn", "comment"] {
        let fields = review.copy()
        fields["decision"] = Json(decision)
        fields["body"] = "stale review"
        reject("review", fields, code)
      }
      reject("merge", confirm, code)
      reject("jump-queue", confirm, code)
      assert_eq(
        @collaboration.list_merge_activity(pool, current, 1L).length(),
        count,
      )
      assert_eq(
        @collaboration.merge_review_counts(pool, scope, current),
        (0L, 0L),
      )
      assert_eq(
        @collaboration.require_merge_request(pool, scope, mr.number).job_status,
        "",
      )
      assert_true(
        @collaboration.merge_queue_items(pool, scope, Some(actor), branch).is_empty(),
      )
      assert_false(@collaboration.run_next_merge_job(pool, root))
      assert_eq(@collaboration.require_issue(pool, scope, issue).status, "open")
      assert_eq(@gitops.branch_sha(dir, "master"), base)
      assert_eq(@gitops.branch_sha(dir, "release"), base)
    }
    let wrong_base = confirm.copy()
    wrong_base["merge_base_sha"] = head
    reject("merge", wrong_base, "stale_base")
    wrong_base["sha"] = ancestor
    reject("merge", wrong_base, "stale_head")
  })
}
