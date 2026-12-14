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
        input="version.txt export-subst\ndecorations.txt export-subst\n",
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
    let decorations = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="$Format:%D$\n",
      )
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        dir,
        ["mktree"],
        input="040000 tree \{github}\t.github\n100644 blob \{attributes}\t.gitattributes\n100644 blob \{modules_blob}\t.gitmodules\n120000 blob \{target}\tREADME.md\n120000 blob \{loop_blob}\tloop\n120000 blob \{dangling}\tdangling\n040000 tree \{source_tree}\tsrc\n100644 blob \{version}\tversion.txt\n100644 blob \{decorations}\tdecorations.txt\n",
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
    ignore(
      @gitops.merge_git(dir, [
        "update-ref", "refs/moonhub/internal-fixture", sha,
      ]),
    )
    let actor = @identity.active_user_by_name(pool, "alice")
    coordinator.runtime.cancel_run(actor, protocol_repo, original.number)
    let run = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let archived = run.source_ref.replace_all(
      old="/pipelines/",
      new="/source-archives/",
    )
    assert_eq(
      @gitops.merge_git(dir, ["cat-file", "-t", archived]).trim().to_owned(),
      "blob",
    )
    assert_eq(
      @gitops.merge_git(dir, [
        "for-each-ref", "refs/moonhub/archive-tag-objects/",
      ]),
      "",
    )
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
    let (code, decorated, _) = @process.collect_output("tar", [
      "-xOf", archive_path, "decorations.txt",
    ])
    assert_eq(code, 0)
    assert_true(decorated.text().contains("tag: v1.2.3"))
    assert_true(decorated.text().contains("pipeline"))
    assert_true(!decorated.text().contains("internal-fixture"))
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
    for commit in [original.commit_sha, unrelated] {
      let (code, _) = @process.collect_output_merged("git", [
        "--git-dir",
        scratch + "/restored.git",
        "cat-file",
        "-e",
        commit,
      ])
      assert_true(code != 0)
    }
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
async test "implicit checkout without substitutions queues with thousands of branches" {
  with_protocol_fixture((_, pool, root, original, _, _) => {
    let dir = protocol_repo.git_dir(root)
    let sha = original.commit_sha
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
      run.source_ref.replace_all(old="/pipelines/", new="/source-archives/"),
    ])
    assert_true(code != 0)
  })
}

///|
async fn tree_with_source_version(
  dir : String,
  original : String,
  content : String,
) -> String {
  let github = @gitops.merge_git(dir, ["ls-tree", original, ".github"])
  let attributes = @gitops.merge_git(
      dir,
      ["hash-object", "-w", "--stdin"],
      input="version export-subst\n",
    )
    .trim()
    .to_owned()
  let version = @gitops.merge_git(
      dir,
      ["hash-object", "-w", "--stdin"],
      input=content,
    )
    .trim()
    .to_owned()
  let nested = @gitops.merge_git(
      dir,
      ["mktree"],
      input="100644 blob \{attributes}\t.gitattributes\n100644 blob \{version}\tversion\n",
    )
    .trim()
    .to_owned()
  @gitops.merge_git(
    dir,
    ["mktree"],
    input=github + "040000 tree \{nested}\tnested\n",
  )
  .trim()
  .to_owned()
}

///|
async test "failed dispatch rolls back archive and source pins" {
  with_protocol_fixture((_, pool, root, _, _, _) => {
    let dir = protocol_repo.git_dir(root)
    let workflow = "run-name: '" +
      "x".repeat(513) +
      "'\n" +
      @test_support.single_job_workflow
    let original = @test_support.workflow_commit(dir, workflow)
    let tree = tree_with_source_version(dir, original, "$Format:%H$\n")
    let sha = @gitops.merge_git(dir, ["commit-tree", tree, "-m", "Rejected run"])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/pipeline", sha]))
    ignore(@gitops.merge_git(dir, ["tag", "-am", "Fixture", "fixture", sha]))
    let pins = ["for-each-ref", "refs/moonhub/"]
    let before = @gitops.merge_git(dir, pins)
    let actor = @identity.active_user_by_name(pool, "alice")
    for _ in 0..<2 {
      try
        ignore(
          create_run(
            pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
          ),
        )
      catch {
        @domain.BadRequest(message~) =>
          assert_eq(message, "run-name requires 1 to 512 UTF-8 bytes")
        err => raise err
      } noraise {
        _ => fail("accepted an oversized run name")
      }
      assert_eq(@gitops.merge_git(dir, pins), before)
    }
  })
}

///|
async test "dispatch skips archive storage for source trees checkout rejects" {
  with_protocol_fixture((coordinator, pool, root, original, _, _) => {
    let dir = protocol_repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    coordinator.runtime.cancel_run(actor, protocol_repo, original.number)
    let tree = tree_with_source_version(
      dir,
      original.commit_sha,
      "$Format:%H$\n",
    )
    let entries = @gitops.merge_git(dir, ["ls-tree", tree])
    let blob = @gitops.merge_git(dir, ["rev-parse", tree + ":nested/version"])
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        dir,
        ["mktree"],
        input=entries + "100644 blob \{blob}\t.tmp\n",
      )
      .trim()
      .to_owned()
    let sha = @gitops.merge_git(dir, [
        "commit-tree", tree, "-m", "Reserved source path",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/pipeline", sha]))
    let run = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let archive = run.source_ref.replace_all(
      old="/pipelines/",
      new="/source-archives/",
    )
    assert_eq(@gitops.merge_git(dir, ["for-each-ref", archive]), "")
    let claim = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    let id = @protocol.parse_decimal(claim.attempt_id).unwrap()
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    try
      coordinator.runtime.stream_source_archive(root, id, attempt_secret, _ => {
        fail("streamed a tree with a reserved path")
      })
    catch {
      @domain.BadRequest(message~) =>
        assert_eq(
          message, "source contains unsupported file modes or reserved paths",
        )
      err => raise err
    } noraise {
      _ => fail("accepted a tree with a reserved path")
    }
  })
}

///|
async test "saved archive survives an explicit describe abbreviation collision" {
  with_protocol_fixture((coordinator, pool, root, original, _, _) => {
    let dir = protocol_repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    coordinator.runtime.cancel_run(actor, protocol_repo, original.number)
    let fixture = @test_support.workflow_commit(
      dir, @test_support.single_job_workflow,
    )
    let tree = tree_with_source_version(
      dir, fixture, "$Format:%(describe:tags,abbrev=7)$\n",
    )
    let identity = "Fixture <fixture@example.invalid> 1700000000 +0000"
    let headers = "author \{identity}\ncommitter \{identity}\n\n"
    let commit_args = ["hash-object", "-t", "commit", "-w", "--stdin"]
    let parent = @gitops.merge_git(
        dir,
        commit_args,
        input="tree \{tree}\n\{headers}Ancestor\n",
      )
      .trim()
      .to_owned()
    let sha = @gitops.merge_git(
        dir,
        commit_args,
        input="tree \{tree}\nparent \{parent}\n\{headers}Fixture 2822\n",
      )
      .trim()
      .to_owned()
    assert_true(sha.has_prefix("0396e424"))
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/pipeline", sha]))
    ignore(@gitops.merge_git(dir, ["tag", "v1", parent]))
    let run = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    // Only the archive saved at dispatch can still use the old prefix when
    // the runner makes its very first request after this object is added.
    let collision = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="Archive abbreviation collision 2749\n",
      )
      .trim()
      .to_owned()
    assert_true(collision.has_prefix("0396e428"))
    let claim = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    let id = @protocol.parse_decimal(claim.attempt_id).unwrap()
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    let scratch = @fs.tmpdir(prefix="moonhub-source-abbrev-test-")
    defer @fs.rmdir(scratch, recursive=true)
    let path = scratch + "/source.tar.gz"
    let file = @fs.open(path, mode=WriteOnly, create_mode=CreateNew)
    defer file.close()
    coordinator.runtime.stream_source_archive(root, id, attempt_secret, bytes => {
      file.write(bytes)
    })
    let (code, content, _) = @process.collect_output("tar", [
      "-xOf", path, "nested/version",
    ])
    assert_eq(code, 0)
    // Older Git releases leave describe options they do not recognize verbatim.
    if content.text().has_prefix("v1-") {
      assert_eq(content.text(), "v1-1-g0396e42\n")
    } else {
      assert_eq(content.text(), "%(describe:tags,abbrev=7)\n")
    }
    assert_eq(claim.commit_sha, run.commit_sha)
  })
}

///|
async test "first implicit checkout uses legacy archive metadata" {
  with_protocol_fixture((coordinator, pool, root, original, _, _) => {
    let dir = protocol_repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    coordinator.runtime.cancel_run(actor, protocol_repo, original.number)
    let tree = tree_with_source_version(
      dir,
      original.commit_sha,
      "$Format:%(describe:tags)$\n",
    )
    let sha = @gitops.merge_git(dir, ["commit-tree", tree, "-m", "Legacy run"])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/pipeline", sha]))
    let run = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let archive = run.source_ref.replace_all(
      old="/pipelines/",
      new="/source-archives/",
    )
    let metadata = run.source_ref.replace_all(
      old="/pipelines/",
      new="/archive-metadata/",
    )
    let manifest = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="ref: refs/moonhub/archive-head\n\{sha} refs/tags/legacy\n",
      )
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(
        dir,
        ["update-ref", "--stdin"],
        input="delete \{archive}\ncreate \{metadata} \{manifest}\n",
      ),
    )
    ignore(@gitops.merge_git(dir, ["tag", "current", sha]))
    let claim = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    let id = @protocol.parse_decimal(claim.attempt_id).unwrap()
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    let scratch = @fs.tmpdir(prefix="moonhub-source-legacy-test-")
    defer @fs.rmdir(scratch, recursive=true)
    let path = scratch + "/source.tar.gz"
    let file = @fs.open(path, mode=WriteOnly, create_mode=CreateNew)
    defer file.close()
    coordinator.runtime.stream_source_archive(root, id, attempt_secret, bytes => {
      file.write(bytes)
    })
    let (code, content, _) = @process.collect_output("tar", [
      "-xOf", path, "nested/version",
    ])
    assert_eq(code, 0)
    assert_eq(content.text(), "legacy\n")
    assert_eq(
      @gitops.merge_git(dir, ["cat-file", "-t", archive]).trim().to_owned(),
      "blob",
    )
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
