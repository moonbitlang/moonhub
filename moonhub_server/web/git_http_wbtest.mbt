///|
async test "native Git clones and pushes over TLS with repository authorization and receive hooks" {
  let binary = @fs.realpath(
    "../_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe",
  )
  @repo_test.with_repository_test_app(
    app_module,
    (port, pool, root, sessions) => {
      let alice_cookie = sessions.alice
      let alice = @identity.active_user_by_name(pool, "alice")
      let bob = @identity.active_user_by_name(pool, "bob")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, alice, repo)
      let git_dir = repo.git_dir(root)
      @repository.create_managed_repository(
        pool,
        root,
        { owner: "alice", name: "empty-https", },
        "private",
        false,
      )
      let out_result = @process.run(
        "git",
        [
          "clone",
          "--bare",
          "--no-hardlinks",
          "--quiet",
          git_dir,
          root + "/alice/public.git",
        ],
        stdout=Collect,
        stderr=DuplicateStdout,
      )
      let clone_code = out_result.exit_code
      assert_eq(clone_code, 0, msg=out_result.stdout_text())
      let out_result = @process.run(
        "git",
        ["-C", git_dir, "update-ref", "refs/moonhub/private", "HEAD"],
        stdout=Collect,
        stderr=DuplicateStdout,
      )
      let ref_code = out_result.exit_code
      assert_eq(ref_code, 0, msg=out_result.stdout_text())
      @repository.set_pipeline_push_enabled(pool, root, alice, repo, true)
      @collaboration.save_branch_rule(
        pool,
        scope,
        git_dir,
        alice,
        "master",
        Protect({
          approvals: 0L,
          checks: [],
          allow_self_approval: false,
          merge_queue: Clear,
        }),
      )
      let read = @identity.create_access_token(pool, alice, "Clone", "read", 1)
      let write = @identity.create_access_token(
        pool, alice, "HTTPS push", "git:write", 1,
      )
      let collaboration = @identity.create_access_token(
        pool, alice, "CLI", "write", 1,
      )
      let outsider = @identity.create_access_token(
        pool, bob, "HTTPS push", "git:write", 1,
      )
      try
        ignore(@identity.authenticate_access_token(pool, write, "read"))
      catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("Git-only credential read the REST API")
      }
      @async.with_task_group(group => {
        let (stdin, writer) = @process.write_to_process()
        defer stdin.close()
        defer writer.close()
        group.spawn_bg(() => {
          writer.text.write(
            (
              {
                "port": port,
                "gitDir": @fs.realpath(git_dir),
                "read": read,
                "write": write,
                "collaboration": collaboration,
                "outsider": outsider,
              } : Json).stringify(),
          )
          writer.close()
        })
        let stdout_result = @process.run(
          "node",
          ["../scripts/git-http-smoke.mjs"],
          stdin=Shared(stdin),
          stdout=Collect,
          stderr=Collect,
        )
        let code = stdout_result.exit_code
        assert_eq(code, 0, msg=stdout_result.stderr_text())
        assert_eq(stdout_result.stdout_text().trim().to_owned(), "GIT_HTTP_OK")
      })
      let events = @db_test.ref_events(pool, scope.id)
      assert_eq(events.length(), 1)
      assert_eq(events[0].reference, "refs/heads/https-feature")
      assert_eq(events[0].state, "ready")

      let (page, html) = @http_test.http_get_path_with_cookie(
        port, "/alice/demo", alice_cookie,
      )
      assert_eq(page.code, 200)
      assert_true(html.contains("https://git.example.test:8443/alice/demo.git"))
      assert_true(html.contains("Copy HTTPS URL"))

      let id = @identity.access_tokens(pool, alice)
        .iter()
        .find_first(token => {
          token.permission is Some(permission) &&
          permission.encode() == "git:write"
        })
        .unwrap().id
      @identity.revoke_access_token(pool, alice, id)
      let auth = @base64.encode(@utf8.encode("alice:" + write))
      let server = "http://127.0.0.1:\{port}"
      let (response, _) = @http.get(
        server + "/alice/demo.git/info/refs?service=git-receive-pack",
        headers={ "Authorization": "Basic " + auth },
      )
      assert_eq(response.code, 401)
      assert_eq(
        response.headers.get("www-authenticate"),
        Some("Basic realm=\"MoonHub Git\""),
      )
    },
    job_git_binary=binary,
    git_https_origin=Some("https://git.example.test:8443"),
  )
}
