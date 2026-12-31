///|
async test "runner LFS transfer reads only pinned repository objects" {
  @repo_test.with_repository_test_app(runner_test_module, (port, pool, root, _) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let oid = "e496992690d3de8d9db6e3551e06399a74788b30ae6d40a7ceb844892c4c5ee3"
    let content = b"binary\x00LFS fixture\xff" + Bytes::make(65536, b'x')
    let size = content.length()
    let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\{oid}\nsize \{size}\n"
    let workflow = @test_support.single_job_workflow.replace_all(
      old="steps:\n",
      new="steps:\n      - uses: actions/checkout@v6\n        with: {lfs: true}\n",
    )
    let base = @test_support.workflow_commit(git_dir, workflow)
    let github = @gitops.merge_git(git_dir, ["rev-parse", base + ":.github"])
      .trim()
      .to_owned()
    let attributes = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="*.bin filter=lfs diff=lfs merge=lfs -text\n",
      )
      .trim()
      .to_owned()
    let blob = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input=pointer,
      )
      .trim()
      .to_owned()
    let config = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="[lfs]\n  url = https://lfs.invalid/override\n",
      )
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{github}\t.github\n100644 blob \{attributes}\t.gitattributes\n100644 blob \{config}\t.lfsconfig\n100644 blob \{blob}\tsample.bin\n",
      )
      .trim()
      .to_owned()
    let sha = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-p", base, "-m", "LFS fixture",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/pipeline", sha]),
    )
    ignore(@gitops.run_git(git_dir, ["replace", sha, base]))
    let coordinator = @runtime.Coordinator::new(pool)
    let actor = @identity.active_user_by_name(pool, "alice")
    let provider_token = @identity.random_hex(32)
    let attempt_token = @identity.random_hex(32)
    ignore(
      coordinator.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "source-lfs",
        provider_token,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let run = @pipeline.create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let assignment = coordinator
      .claim(provider_token, {
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: @identity.random_hex(16),
        attempt_token,
        runner_os: None,
        environments: None,
      })
      .unwrap()
    let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
    let execution = @identity.random_hex(16)
    ignore(coordinator.start(attempt, attempt_token, 1, execution_id=execution))
    let grant = coordinator.dependency_runtime(attempt, attempt_token, {
      version: 1,
      execution_id: execution,
    })
    let endpoint = "/dependencies/source-lfs"
    let request : Json = { "repository": repo.path(), "ref": run.commit_sha }
    let (missing, error) = @http_test.runner_post_json(
      port,
      endpoint,
      request.stringify(),
      token=grant.token,
    )
    assert_eq(missing, 404, msg=error.stringify())
    assert_true(error.stringify().contains("populate the repository LFS store"))
    let denied_requests : Array[Json] = [
      { "repository": repo.path(), "ref": base },
      { "repository": "bob/other", "ref": sha },
    ]
    for request in denied_requests {
      assert_eq(
        @http_test.runner_post_json(
          port,
          endpoint,
          request.stringify(),
          token=grant.token,
        ).0,
        403,
      )
    }
    assert_eq(
      @http_test.runner_post_json(port, endpoint, request.stringify()).0,
      401,
    )
    for
      suffix in [
        "/lfs", "/lfs/objects", "/lfs/objects/e4", "/lfs/objects/e4/96",
      ] {
      if !@fs.exists(git_dir + suffix) {
        @fs.mkdir(git_dir + suffix)
      }
    }
    @fs.write_file(git_dir + "/lfs/objects/e4/96/" + oid, content)
    // The active run must continue to read its captured snapshot after a ref move.
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/pipeline", base]),
    )
    let server = "http://127.0.0.1:\{port}"
    let client = @http.Client(server)
    defer client.close()
    let response = client.post(
      "/-/runner-api/v1" + endpoint,
      request.stringify(),
      extra_headers={
        "Authorization": "Bearer " + grant.token,
        "Content-Type": "application/json",
      },
    )
    assert_eq(response.code, 200)
    assert_eq(response.headers.get("x-moonhub-commit"), Some(sha))
    assert_eq(response.headers.get("cache-control"), Some("no-store"))
    let manifest = @utf8.encode("[{\"oid\":\"\{oid}\",\"size\":\{size}}]\n")
    assert_eq(client.read_all().binary(), manifest + content)
    if @env.get_env_var("MOONHUB_LFS_UPSTREAM") == Some("1") {
      let directory = @fs.tmpdir(prefix="moonhub-lfs-acceptance-")
      defer @fs.rmdir(directory, recursive=true)
      let config : Json = {
        "directory": directory,
        "repository": repo.path(),
        "sha": sha,
        "server": server,
        "token": grant.token,
        "oid": oid,
      }
      @fs.write_file(
        directory + "/config.json",
        config.stringify(),
        permission=0o600,
      )
      let (code, output) = @async.with_task_group(group => {
        let heartbeat : @async.Task[Unit] = group.spawn(() => {
          for ;; {
            @async.sleep(5000)
            ignore(coordinator.heartbeat(attempt, attempt_token, 1))
          }
        })
        defer heartbeat.cancel()
        @async.with_timeout(90000, () => {
          @process.collect_output_merged("node", [
            "../scripts/lfs-upstream-smoke.mjs",
            directory + "/config.json",
          ])
        })
      })
      assert_eq(code, 0, msg=output.text())
      assert_false(output.text().contains(grant.token))
    }
    {
      let connection = pool

      ignore(
        @db_test.exhaust_dependency_requests(
          connection,
          @identity.hash_token(grant.token),
        ),
      )
    }
    let mut sent = 0
    try
      coordinator.stream_dependency_lfs(root, grant.token, repo.path(), sha, (
        _,
        _,
        stream,
      ) => {
        // The transfer has admitted a reader. A writer must be able to run
        // while the runner is receiving a large object.
        let writer = @async.with_timeout(1000, () => {
          @repository.repository_write_lock(root, repo)
        })
        writer.close()
        stream(bytes => {
          sent += bytes.length()
          if sent > manifest.length() {
            coordinator.cancel_run(actor, repo, run.number)
          }
        })
      })
    catch {
      @domain.Unauthorized(_) => assert_eq(sent, manifest.length() + 65536)
      err => raise err
    } noraise {
      _ => fail("streamed an LFS object after its attempt was cancelled")
    }
    assert_eq(
      @http_test.runner_post_json(
        port,
        endpoint,
        request.stringify(),
        token=grant.token,
      ).0,
      401,
    )
  })
}

///|
async test "runner LFS transfer streams committed CAS objects without bare-repo lfs/objects files" {
  @repo_test.with_repository_test_app(runner_test_module, (_, pool, root, _) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let cas_service = @cas.Service::new(pool, root)
    let fixture_bytes = b"binary\x00LFS fixture\xff" + Bytes::make(65536, b'x')
    let fixture_oid = @crypto.bytes_to_hex_string(@crypto.sha256(fixture_bytes))
    let size = fixture_bytes.length()
    let plan = cas_service.plan_upload(scope, Some(actor), {
      oid: fixture_oid,
      size: size.to_int64(),
    })
    let done = Ref(false)
    ignore(
      cas_service.upload_stream(plan.session_token.unwrap(), () => {
        if !done.val {
          done.val = true
          Some(fixture_bytes)
        } else {
          None
        }
      }),
    )
    let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\{fixture_oid}\nsize \{size}\n"
    let workflow = @test_support.single_job_workflow.replace_all(
      old="steps:\n",
      new="steps:\n      - uses: actions/checkout@v6\n        with: {lfs: true}\n",
    )
    let base = @test_support.workflow_commit(git_dir, workflow)
    let github = @gitops.merge_git(git_dir, ["rev-parse", base + ":.github"])
      .trim()
      .to_owned()
    let attributes = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="*.bin filter=lfs diff=lfs merge=lfs -text\n",
      )
      .trim()
      .to_owned()
    let blob = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input=pointer,
      )
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{github}\t.github\n100644 blob \{attributes}\t.gitattributes\n100644 blob \{blob}\tcas.bin\n",
      )
      .trim()
      .to_owned()
    let sha = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-p", base, "-m", "CAS LFS fixture",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/pipeline", sha]),
    )
    // Confirm no legacy bare-repo lfs/objects file exists.
    assert_false(@fs.exists(git_dir + "/lfs/objects"))
    let coordinator = @runtime.Coordinator::new(pool)
    let provider_token = @identity.random_hex(32)
    let attempt_token = @identity.random_hex(32)
    ignore(
      coordinator.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "cas-source-lfs",
        provider_token,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    ignore(
      @pipeline.create_run(
        pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
      ),
    )
    let assignment = coordinator
      .claim(provider_token, {
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: @identity.random_hex(16),
        attempt_token,
        runner_os: None,
        environments: None,
      })
      .unwrap()
    let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
    let execution = @identity.random_hex(16)
    ignore(coordinator.start(attempt, attempt_token, 1, execution_id=execution))
    let grant = coordinator.dependency_runtime(attempt, attempt_token, {
      version: 1,
      execution_id: execution,
    })
    let received : Array[Byte] = []
    coordinator.stream_dependency_lfs(root, grant.token, repo.path(), sha, (
      got_sha,
      expected_len,
      stream,
    ) => {
      assert_eq(got_sha, sha)
      stream(chunk => received.append(chunk.to_array()))
      assert_eq(received.length().to_int64(), expected_len)
    })
    let expected_manifest = @utf8.encode(
      "[{\"oid\":\"\{fixture_oid}\",\"size\":\{size}}]\n",
    )
    assert_eq(
      Bytes::from_array(received),
      Bytes::from_array([..expected_manifest, ..fixture_bytes]),
    )
  })
}
