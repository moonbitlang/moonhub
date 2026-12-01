///|
async test "checkout requires a live authorized attempt and denies stale source credentials" {
  for
    reason in [
      "leased", "expired", "completed", "cancelled", "revoked", "grant", "actor",
    ] {
    with_protocol_fixture((coordinator, pool, root, run, provider, clock) => {
      let id = @protocol.parse_decimal(
        coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
      ).unwrap()
      if reason != "leased" {
        ignore(coordinator.runtime.start(id, attempt_secret, 1))
        let archive = coordinator.runtime.read_source(root, id, attempt_secret)
        assert_true(archive.length() > 1024)
        assert_true(
          coordinator.runtime
          .read_source_bundle(root, id, attempt_secret)
          .length() >
          100,
        )
      }
      let admin = @identity.active_user_by_name(pool, "admin")
      match reason {
        "expired" => clock.val += @protocol.lease_ms
        "completed" =>
          ignore(coordinator.runtime.complete(id, attempt_secret, completion()))
        "cancelled" =>
          coordinator.runtime.cancel_run(admin, protocol_repo, run.number)
        "revoked" => coordinator.runtime.revoke_provider(admin, provider.id)
        "grant" =>
          coordinator.runtime.set_provider_scope(
            admin,
            provider.id,
            @runtime.ProviderScope::parse("selected"),
            [],
          )
        "actor" =>
          pool.with_client(client => {
            ignore(
              client.execute(
                "UPDATE team_member SET role = 'member' WHERE team_id = 1 AND user_id = 1",
              ),
            )
          })
        _ => ()
      }
      try
        ignore(coordinator.runtime.read_source(root, id, attempt_secret))
      catch {
        @runtime.Conflict(_) => ()
        err => raise err
      } noraise {
        _ => fail("stale attempt retrieved source")
      }
      try
        ignore(coordinator.runtime.read_source_bundle(root, id, attempt_secret))
      catch {
        @runtime.Conflict(_) => ()
        err => raise err
      } noraise {
        _ => fail("stale attempt retrieved git bundle")
      }
      try
        ignore(
          coordinator.runtime.read_source_bundle(root, id, provider_secret),
        )
      catch {
        @domain.Unauthorized(_) => ()
        err => raise err
      } noraise {
        _ => fail("provider retrieved git bundle")
      }
      try
        ignore(coordinator.runtime.read_source(root, id, provider_secret))
      catch {
        @domain.Unauthorized(_) => ()
        err => raise err
      } noraise {
        _ => fail("provider credential retrieved source")
      }
    })
  }
}

///|
async test "source bundle preserves symlinks and gitlinks without fetching submodules or history" {
  with_protocol_fixture((coordinator, pool, root, original, _, _) => {
    let dir = protocol_repo.git_dir(root)
    let github = @gitops.merge_git(dir, [
        "rev-parse",
        original.commit_sha + ":.github",
      ])
      .trim()
      .to_owned()
    let target = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input=".github/workflows/build.yml",
      )
      .trim()
      .to_owned()
    let loop_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="loop",
      )
      .trim()
      .to_owned()
    let dangling = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="missing",
      )
      .trim()
      .to_owned()
    let modules = "[submodule \"parser\"]\n\tpath = src/parser\n\turl = https://example.invalid/parser.git\n"
    let modules_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input=modules,
      )
      .trim()
      .to_owned()
    // This commit deliberately does not exist in the parent repository.
    let submodule_sha = "b".repeat(40)
    let source_tree = @gitops.merge_git(
        dir,
        ["mktree"],
        input="160000 commit \{submodule_sha}\tparser\n",
      )
      .trim()
      .to_owned()
    let attributes = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="version.txt export-subst\n",
      )
      .trim()
      .to_owned()
    let version = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="$Format:%(describe:tags)$\n$Format:%h$\n",
      )
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        dir,
        ["mktree"],
        input="040000 tree \{github}\t.github\n100644 blob \{attributes}\t.gitattributes\n100644 blob \{modules_blob}\t.gitmodules\n120000 blob \{target}\tREADME.md\n120000 blob \{loop_blob}\tloop\n120000 blob \{dangling}\tdangling\n040000 tree \{source_tree}\tsrc\n100644 blob \{version}\tversion.txt\n",
      )
      .trim()
      .to_owned()
    let sha = @gitops.merge_git(dir, [
        "commit-tree",
        tree,
        "-p",
        original.commit_sha,
        "-m",
        "Symlink fixture",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/pipeline", sha]))
    ignore(
      @gitops.merge_git(dir, ["tag", "-am", "Version 1.2.3", "v1.2.3", sha]),
    )
    ignore(@gitops.merge_git(dir, ["tag", "v1.2.2", original.commit_sha]))
    let unrelated = @gitops.merge_git(dir, [
        "commit-tree", tree, "-m", "Unrelated tagged history",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(dir, ["tag", "-am", "Unrelated", "unrelated", unrelated]),
    )
    let unrelated_tag = @gitops.merge_git(dir, [
        "rev-parse", "refs/tags/unrelated",
      ])
      .trim()
      .to_owned()
    let actor = @identity.active_user_by_name(pool, "alice")
    coordinator.runtime.cancel_run(actor, protocol_repo, original.number)
    let run = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let (unrelated_pin, _) = @gitops.merge_git_command(dir, [
      "show-ref",
      "--verify",
      "--quiet",
      "refs/moonhub/archive-tag-objects/" + unrelated_tag,
    ])
    assert_true(unrelated_pin != 0)
    let (ancestor_pin, _) = @gitops.merge_git_command(dir, [
      "show-ref",
      "--verify",
      "--quiet",
      "refs/moonhub/archive-tag-objects/" + original.commit_sha,
    ])
    assert_eq(ancestor_pin, 0)
    ignore(@gitops.merge_git(dir, ["tag", "-d", "v1.2.3"]))
    ignore(@gitops.merge_git(dir, ["tag", "v2.0.0", sha]))
    let id = @protocol.parse_decimal(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    ).unwrap()
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    try
      ignore(coordinator.runtime.read_source(root, id, attempt_secret))
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("tar source accepted symlinks")
    }
    let bundle = coordinator.runtime.read_source_bundle(
      root, id, attempt_secret,
    )
    let scratch = @fs.tmpdir(prefix="moonhub-bundle-test-")
    defer @fs.rmdir(scratch, recursive=true)
    let archive_path = scratch + "/source.tar.gz"
    let file = @fs.open(archive_path, mode=WriteOnly, create_mode=CreateNew)
    defer file.close()
    coordinator.runtime.stream_source_archive(root, id, attempt_secret, bytes => {
      file.write(bytes)
    })
    let (code, content, _) = @process.collect_output("tar", [
      "-xOf", archive_path, "version.txt",
    ])
    assert_eq(code, 0)
    assert_eq(content.text(), "v1.2.3\n\{sha}\n")
    ignore(
      coordinator.runtime.complete(
        id,
        attempt_secret,
        completion(conclusion="failure"),
      ),
    )
    let rerun = rerun_run(pool, root, actor, protocol_repo, run.number)
    assert_eq(rerun.commit_sha, run.commit_sha)
    let retry_secret = "c".repeat(64)
    let id = @protocol.parse_decimal(
      coordinator.runtime
      .claim(provider_secret, claim_request(id="2", secret=retry_secret))
      .unwrap().attempt_id,
    ).unwrap()
    ignore(coordinator.runtime.start(id, retry_secret, 1))
    let output : Array[Byte] = []
    coordinator.runtime.stream_source_archive(root, id, retry_secret, bytes => {
      output.push_iter(bytes.iter())
    })
    assert_eq(Bytes::from_array(output), @fs.read_file(archive_path).binary())
    @fs.write_file(scratch + "/source.bundle", bundle)
    assert_eq(
      @process.run("git", [
        "init",
        "--bare",
        "--quiet",
        scratch + "/restored.git",
      ]),
      0,
    )
    assert_eq(
      @process.run(
        "git",
        [
          "--git-dir",
          scratch + "/restored.git",
          "bundle",
          "unbundle",
          scratch + "/source.bundle",
        ],
        stdout=@process.redirect_to_file("/dev/null"),
      ),
      0,
    )
    @fs.write_file(scratch + "/restored.git/shallow", run.commit_sha + "\n")
    let (code, content) = @process.collect_output_merged("git", [
      "--git-dir",
      scratch + "/restored.git",
      "show",
      run.commit_sha + ":.github/workflows/build.yml",
    ])
    assert_eq(code, 0)
    assert_eq(content.text(), run.workflow_source)
    for
      (path, target) in [
        ("README.md", ".github/workflows/build.yml"),
        ("loop", "loop"),
        ("dangling", "missing"),
      ] {
      let (code, content) = @process.collect_output_merged("git", [
        "--git-dir",
        scratch + "/restored.git",
        "show",
        run.commit_sha + ":" + path,
      ])
      assert_eq(code, 0)
      assert_eq(content.text(), target)
      let (code, mode) = @process.collect_output_merged("git", [
        "--git-dir",
        scratch + "/restored.git",
        "ls-tree",
        run.commit_sha,
        path,
      ])
      assert_eq(code, 0)
      assert_true(mode.text().has_prefix("120000 blob "))
    }
    let (code, parents) = @process.collect_output_merged("git", [
      "--git-dir",
      scratch + "/restored.git",
      "rev-list",
      run.commit_sha,
    ])
    assert_eq(code, 0)
    assert_eq(parents.text().trim(), run.commit_sha)
    let (code, restored_modules) = @process.collect_output_merged("git", [
      "--git-dir",
      scratch + "/restored.git",
      "show",
      run.commit_sha + ":.gitmodules",
    ])
    assert_eq(code, 0)
    assert_eq(restored_modules.text(), modules)
    let (code, gitlink) = @process.collect_output_merged("git", [
      "--git-dir",
      scratch + "/restored.git",
      "ls-tree",
      run.commit_sha,
      "src/parser",
    ])
    assert_eq(code, 0)
    assert_eq(gitlink.text(), "160000 commit \{submodule_sha}\tsrc/parser\n")
    let (code, _) = @process.collect_output_merged("git", [
      "--git-dir",
      scratch + "/restored.git",
      "cat-file",
      "-e",
      submodule_sha,
    ])
    assert_true(code != 0)
  })
}

///|
async test "explicit checkout queues without capturing archive refs" {
  with_protocol_fixture((_, pool, root, original, _, _) => {
    let dir = protocol_repo.git_dir(root)
    let workflow = @test_support.single_job_workflow.replace_all(
      old="steps:\n",
      new="steps:\n      - uses: moonhub/checkout@v1\n",
    )
    ignore(@test_support.workflow_commit(dir, workflow))
    let sha = @gitops.commit_at_ref(dir, "pipeline").unwrap()
    let refs = StringBuilder()
    let prefix = "refs/heads/fixture-" + "a".repeat(180)
    for i in 0..<5000 {
      refs.write_string("create \{prefix}-\{i} \{sha}\n")
    }
    ignore(
      @gitops.merge_git(dir, ["update-ref", "--stdin"], input=refs.to_string()),
    )
    let actor = @identity.active_user_by_name(pool, "alice")
    let run = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    assert_true(run.id != original.id)
    let (code, _) = @gitops.merge_git_command(dir, [
      "show-ref",
      "--verify",
      "--quiet",
      run.source_ref.replace_all(old="/pipelines/", new="/archive-metadata/"),
    ])
    assert_true(code != 0)
  })
}

///|
async test "implicit archive streams repeated files beyond the bundle download limit" {
  with_protocol_fixture((coordinator, pool, root, original, _, _) => {
    let dir = protocol_repo.git_dir(root)
    let scratch = @fs.tmpdir(prefix="moonhub-large-source-test-")
    defer @fs.rmdir(scratch, recursive=true)
    let asset = scratch + "/asset"
    assert_eq(
      @process.run(
        "head",
        ["-c", "1048576", "/dev/urandom"],
        stdout=@process.redirect_to_file(asset),
      ),
      0,
    )
    let blob = @gitops.merge_git(dir, ["hash-object", "-w", asset])
      .trim()
      .to_owned()
    let tree_input = @gitops.merge_git(dir, ["ls-tree", original.commit_sha])
    let assets = StringBuilder()
    assets.write_string(tree_input)
    for i in 0..<65 {
      assets.write_string("100644 blob \{blob}\tasset-\{i}.dat\n")
    }
    let tree = @gitops.merge_git(dir, ["mktree"], input=assets.to_string())
      .trim()
      .to_owned()
    let sha = @gitops.merge_git(dir, [
        "commit-tree",
        tree,
        "-p",
        original.commit_sha,
        "-m",
        "Repeated assets",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/pipeline", sha]))
    let actor = @identity.active_user_by_name(pool, "alice")
    coordinator.runtime.cancel_run(actor, protocol_repo, original.number)
    ignore(
      create_run(
        pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
      ),
    )
    let id = @protocol.parse_decimal(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    ).unwrap()
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    let bundle = coordinator.runtime.read_source_bundle(
      root, id, attempt_secret,
    )
    assert_true(bundle.length().to_int64() < @protocol.max_source_bytes)
    let mut size = 0L
    coordinator.runtime.stream_source_archive(root, id, attempt_secret, bytes => {
      size += bytes.length().to_int64()
    })
    assert_true(size > @protocol.max_source_bytes)
  })
}

///|
async test "contents none is enforced on both source formats even with a live token" {
  with_protocol_fixture(
    (coordinator, _, root, _, _, _) => {
      let assignment = coordinator.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      assert_false(assignment.job.contents_read)
      let id = @protocol.parse_decimal(assignment.attempt_id).unwrap()
      ignore(coordinator.runtime.start(id, attempt_secret, 1))
      try
        ignore(coordinator.runtime.read_source(root, id, attempt_secret))
      catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("permissions-none job received archive")
      }
      try
        ignore(coordinator.runtime.read_source_bundle(root, id, attempt_secret))
      catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("permissions-none job received bundle")
      }
    },
    workflow="permissions: {}\n" + @test_support.single_job_workflow,
  )
}
