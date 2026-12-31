///|
async test "CI Git fetch retrieves the pinned MR commit with an attempt-scoped credential" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, _) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let workflow = @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new="on: pull_request",
    )
    let base = @test_support.workflow_commit(dir, workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    let head = @test_support.merge_test_commit(
      dir,
      "feature",
      base,
      "pinned source\n",
      preserve_files=true,
    )
    let scope = @repository.repository_scope(pool, alice, repo)
    ignore(
      @collaboration.create_merge_request(
        pool, scope, dir, alice, "Pinned checkout", "", "feature", "master", false,
      ),
    )
    assert_true(@pipeline.run_next_merge_check(pool, root))
    let c = @runtime.Coordinator::new(pool)
    let provider = @identity.random_hex(32)
    let attempt = @identity.random_hex(32)
    let execution = @identity.random_hex(16)
    ignore(
      c.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "ci-git",
        provider,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let assignment = c
      .claim(provider, {
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: @identity.random_hex(16),
        attempt_token: attempt,
        runner_os: None,
        environments: None,
      })
      .unwrap()
    let sha = assignment.commit_sha
    assert_true(sha != head && sha != base)
    let id = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(c.start(id, attempt, 1, execution_id=execution))
    let origin = "http://127.0.0.1:\{port}"
    let (grant, body) = @http.post_json(
      origin + "/-/runner-api/v1/attempts/\{id}/source-runtime",
      ({ "version": 1, "execution_id": execution } : Json),
      headers={
        "Authorization": "Bearer " + attempt,
        "Content-Type": "application/json",
      },
    )
    assert_eq(grant.code, 200, msg=body.text())
    guard @json.parse(body.text()) is { "token": String(token), .. } else {
      fail("missing source grant")
    }
    let auth = "Basic " +
      @base64.encode(@utf8.encode("x-access-token:" + token))
    let url = origin + "/-/ci-source/\{id}/alice/demo.git"
    let advertisement = "/info/refs?service=git-upload-pack"
    let (request, refs) = @http.get(url + advertisement, headers={
      "Authorization": auth,
    })
    assert_eq(request.code, 200, msg=refs.text())
    assert_true(refs.text().contains(sha))
    assert_false(refs.text().contains(head))
    let (denied, _) = @http.get(url + "/info/refs?service=git-receive-pack", headers={
      "Authorization": auth,
    })
    assert_eq(denied.code, 403)
    let (denied, _) = @http.get(
      origin + "/-/ci-source/\{id}/alice/other.git" + advertisement,
      headers={ "Authorization": auth },
    )
    assert_eq(denied.code, 403)
    let checkout = @fs.tmpdir(prefix="moonhub-pinned-fetch-")
    defer @fs.remove(checkout, recursive=true)
    assert_eq(@process.run("git", ["init", "--quiet", checkout]).exit_code, 0)
    let output_result = @process.run(
      "git",
      [
        "-C", checkout, "-c", "protocol.version=2", "fetch", "--depth=1", "--no-tags",
        url, sha,
      ],
      extra_env={
        "GIT_CONFIG_COUNT": "1",
        "GIT_CONFIG_KEY_0": "http.extraHeader",
        "GIT_CONFIG_VALUE_0": "Authorization: " + auth,
      },
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = output_result.exit_code
    assert_eq(code, 0, msg=output_result.stdout_text())
    assert_eq(
      @gitops.merge_git(checkout + "/.git", ["rev-list", "FETCH_HEAD"])
      .trim()
      .to_owned(),
      sha,
    )
    let code = @process.run(
        "git",
        ["-C", checkout, "cat-file", "-e", base],
        stdout=Collect,
        stderr=DuplicateStdout,
      ).exit_code
    assert_true(code != 0)
    let (head_refs, advertised) = @http.get(url + advertisement, headers={
      "Authorization": auth,
      "X-MoonHub-Source-Commit": head,
    })
    assert_eq(head_refs.code, 200, msg=advertised.text())
    assert_true(advertised.text().contains(head))
    assert_false(advertised.text().contains(sha))
    assert_eq(
      @process.run("git", ["-C", checkout, "checkout", "--detach", "FETCH_HEAD"]).exit_code,
      0,
    )
    let head_output_result = @process.run(
      "git",
      ["-C", checkout, "fetch", "--depth=1", "--no-tags", url, head],
      extra_env={
        "GIT_CONFIG_COUNT": "2",
        "GIT_CONFIG_KEY_0": "http.extraHeader",
        "GIT_CONFIG_VALUE_0": "Authorization: " + auth,
        "GIT_CONFIG_KEY_1": "http.extraHeader",
        "GIT_CONFIG_VALUE_1": "X-MoonHub-Source-Commit: " + head,
      },
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let head_code = head_output_result.exit_code
    assert_eq(head_code, 0, msg=head_output_result.stdout_text())
    assert_eq(
      @gitops.merge_git(checkout + "/.git", ["rev-parse", "FETCH_HEAD"]).trim(),
      head[:],
    )
    let (other_commit, _) = @http.get(url + advertisement, headers={
      "Authorization": auth,
      "X-MoonHub-Source-Commit": base,
    })
    assert_eq(other_commit.code, 403)
    ignore(
      c.complete(id, attempt, {
        version: 1,
        conclusion: "failure",
        last_log_sequence: "0",
        outputs: Map([]),
      }),
    )
    let (denied, _) = @http.get(url + advertisement, headers={
      "Authorization": auth,
    })
    assert_eq(denied.code, 401)
  })
}
