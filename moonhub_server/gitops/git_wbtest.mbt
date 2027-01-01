///|
async test "list repository fixtures" {
  @test_support.with_git_test_repo(async fn(root, git_dir) {
    let repos = list_repositories(root)
    assert_eq(repos.length(), 1)
    assert_eq(repos[0].path(), "alice/demo")
    @fs.mkdir("\{root}/dii")
    @fs.symlink(target=git_dir, "\{root}/dii/ideas.git")
    let repos = list_repositories(root)
    assert_eq(repos.length(), 2)
    let paths = repos.map(repo => repo.path())
    assert_true(paths.contains("alice/demo"))
    assert_true(paths.contains("dii/ideas"))
  })
}

///|
async test "browse repository fixture" {
  let git_dir = "../testdata/repos/alice/demo.git"
  let entries = list_tree(git_dir, "master", "")
  assert_eq(entries.length(), 2)
  assert_eq(entries[0].name, "src")
  assert_eq(entries[0].kind, "tree")
  assert_eq(entries[1].name, "README.md")
  assert_eq(entries[1].kind, "blob")
  assert_eq(
    read_blob(git_dir, "master", "README.md"),
    "hello fixture moonhub\n",
  )
  let commits = list_commits(git_dir, "master")
  assert_eq(commits.length(), 1)
  assert_eq(commits[0].subject, "initial fixture commit")
  assert_eq(commits[0].author, "Test")
  assert_eq(commits[0].date, "2024-01-02")
}

///|
async test "browse paths prefer an existing full ref over a longer short branch name" {
  @test_support.with_git_test_repo((_, dir) => {
    let history = TreeHistory::new()
    ignore(
      run_git(dir, ["update-ref", "refs/heads/refs/tags/demo/src", "master"]),
    )
    let path = "tags/demo/src/file.mbt"
    let branch = history.revision(dir, Some("refs"), path~)
    assert_eq(branch.rev, "refs/tags/demo/src")
    assert_eq(branch.path, "file.mbt")
    ignore(run_git(dir, ["update-ref", "refs/tags/demo", "master"]))
    let tag = history.revision(dir, Some("refs"), path~)
    assert_eq(tag.rev, "refs/tags/demo")
    assert_eq(tag.path, "src/file.mbt")
    let direct = history.revision(dir, Some(branch.rev))
    assert_true(Some(direct.link_rev) == branch.sha)
  })
}

///|
async test "automatic browsing falls back without mutating a missing default branch" {
  @test_support.with_git_test_repo((_, git_dir) => {
    ignore(run_git(git_dir, ["symbolic-ref", "HEAD", "refs/heads/missing"]))
    assert_eq(default_ref(git_dir), "missing")
    assert_eq(resolve_ref(git_dir, None), "master")
    ignore(run_git(git_dir, ["update-ref", "refs/heads/main", "master"]))
    assert_eq(resolve_ref(git_dir, None), "main")
    ignore(run_git(git_dir, ["update-ref", "refs/heads/selfhost", "master"]))
    ignore(run_git(git_dir, ["symbolic-ref", "HEAD", "refs/heads/selfhost"]))
    assert_eq(resolve_ref(git_dir, None), "selfhost")
    ignore(run_git(git_dir, ["update-ref", "-d", "refs/heads/selfhost"]))
    assert_eq(resolve_ref(git_dir, None), "main")
    assert_eq(default_ref(git_dir), "selfhost")
    assert_eq(resolve_ref(git_dir, Some("missing")), "missing")
  })
}

///|
async test "fallback handles slash branches ambiguous tags and detached HEAD" {
  @test_support.with_git_test_repo((_, git_dir) => {
    let sha = run_git(git_dir, ["rev-parse", "master"]).trim().to_owned()
    ignore(run_git(git_dir, ["update-ref", "refs/heads/z-last", sha]))
    ignore(run_git(git_dir, ["update-ref", "refs/heads/feature/first", sha]))
    ignore(run_git(git_dir, ["update-ref", "-d", "refs/heads/master"]))
    assert_eq(resolve_ref(git_dir, None), "feature/first")
    let blob = run_git(git_dir, ["rev-parse", sha + ":README.md"])
      .trim()
      .to_owned()
    ignore(run_git(git_dir, ["update-ref", "refs/tags/feature/first", blob]))
    assert_eq(resolve_ref(git_dir, None), sha)
    ignore(
      run_git(git_dir, ["symbolic-ref", "HEAD", "refs/heads/feature/first"]),
    )
    assert_eq(resolve_ref(git_dir, None), sha)
    ignore(run_git(git_dir, ["update-ref", "refs/tags/HEAD", blob]))
    assert_eq(resolve_ref(git_dir, None), sha)
    ignore(run_git(git_dir, ["update-ref", "--no-deref", "HEAD", sha]))
    assert_eq(resolve_ref(git_dir, None), "HEAD")
  })
}

///|
async test "tag-only repositories remain browsable but private retention refs are not defaults" {
  @test_support.with_git_test_repo((_, git_dir) => {
    let sha = run_git(git_dir, ["rev-parse", "master"]).trim().to_owned()
    let blob = run_git(git_dir, ["rev-parse", "master:README.md"])
      .trim()
      .to_owned()
    let tag = @gitops.merge_git(
        git_dir,
        ["mktag"],
        input="object \{sha}\ntype commit\ntag release/v1\ntagger Test <test@example.invalid> 1704153600 +0000\n\nRelease\n",
      )
      .trim()
      .to_owned()
    ignore(run_git(git_dir, ["update-ref", "refs/tags/00-blob", blob]))
    ignore(run_git(git_dir, ["update-ref", "refs/tags/release/v1", tag]))
    ignore(
      run_git(git_dir, ["update-ref", "refs/moonhub/pipelines/private", sha]),
    )
    ignore(run_git(git_dir, ["update-ref", "-d", "refs/heads/master"]))
    assert_eq(resolve_ref(git_dir, None), "release/v1")
    assert_eq(list_commits(git_dir, resolve_ref(git_dir, None)).length(), 1)
    ignore(run_git(git_dir, ["update-ref", "-d", "refs/tags/release/v1"]))
    ignore(run_git(git_dir, ["update-ref", "-d", "refs/tags/00-blob"]))
    assert_eq(resolve_ref(git_dir, None), "master")
    assert_true(is_unborn_default_ref(git_dir, "master"))
  })
}

///|
async test "default fallback does not hide invalid repository errors" {
  @test_support.with_git_test_repo((root, _) => {
    try ignore(resolve_ref(root + "/missing.git", None)) catch {
      GitCommandFailed(code=128, ..) => ()
      err => raise err
    } noraise {
      _ => fail("invalid repository was treated as an empty repository")
    }
  })
}

///|
async test "git command failures raise" {
  try
    read_blob("../testdata/repos/alice/demo.git", "master", "missing.mbt")
  catch {
    GitCommandFailed(code~, output~) => {
      assert_eq(code, 128)
      assert_true(output.contains("missing.mbt"))
    }
    err => raise err
  } noraise {
    _ => fail("expected missing blob to raise")
  }
}

///|
test "tree metadata preserves whitespace and Unicode in filenames" {
  let file = parse_tree_entry(
    @utf8.encode("100644 blob abc123\t说明 with\tspaces\nand newline.mbt"),
  ).unwrap()
  assert_eq(file.name, "说明 with\tspaces\nand newline.mbt")
  assert_eq(file.kind, "blob")
  assert_true(file.path_is_utf8)
  let invalid = parse_tree_entry(b"100644 blob abc123\tbad-\xff").unwrap()
  assert_false(invalid.path_is_utf8)
  assert_eq(invalid.name, "\"bad-\\xff\"")
  assert_eq(file.mode, "100644")
  assert_false(file.is_symlink())
  let link = parse_tree_entry(b"120000 blob abc123\tREADME.md").unwrap()
  assert_eq(link.mode, "120000")
  assert_true(link.is_symlink())
  assert_eq(
    resolve_relative_symlink_path("README.md", "README.mbt.md"),
    Some("README.mbt.md"),
  )
  assert_eq(
    resolve_relative_symlink_path("docs/guide.md", "../README.mbt.md"),
    Some("README.mbt.md"),
  )
  assert_eq(resolve_relative_symlink_path("docs/root", ".."), Some(""))
  assert_eq(resolve_relative_symlink_path("README.md", "../escape"), None)
  assert_eq(resolve_relative_symlink_path("README.md", "/etc/passwd"), None)
  assert_eq(resolve_relative_symlink_path("README.md", ""), None)
}

///|
async test "trees group directories first and sort names within each group" {
  @test_support.with_git_test_repo((_, git_dir) => {
    let blob = run_git(git_dir, ["rev-parse", "master:README.md"])
      .trim()
      .to_owned()
    let subtree = run_git(git_dir, ["rev-parse", "master^{tree}"])
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{blob}\tz.txt\n040000 tree \{subtree}\tz-dir\n100644 blob \{blob}\tA-long-file.md\n040000 tree \{subtree}\talpha-dir\n",
      )
      .trim()
      .to_owned()
    assert_eq(list_tree(git_dir, tree, "").map(entry => entry.name), [
      "alpha-dir", "z-dir", "A-long-file.md", "z.txt",
    ])
    assert_eq(list_tree(git_dir, tree, "alpha-dir").map(entry => entry.name), [
      "src", "README.md",
    ])
  })
}

///|
async test "default_ref fast HEAD reader matches symbolic-ref across symrefs, detached HEAD, and fallback" {
  @test_support.with_git_test_repo((root, git_dir) => {
    assert_eq(read_head_default_ref(git_dir), Some("master"))
    assert_eq(default_ref(git_dir), "master")

    ignore(
      run_git(git_dir, ["symbolic-ref", "HEAD", "refs/heads/release/v1.0"]),
    )
    assert_eq(read_head_default_ref(git_dir), Some("release/v1.0"))
    assert_eq(default_ref(git_dir), "release/v1.0")

    let sha = run_git(git_dir, ["rev-parse", "master"]).trim().to_owned()
    ignore(run_git(git_dir, ["update-ref", "--no-deref", "HEAD", sha]))
    assert_eq(read_head_default_ref(git_dir), Some("HEAD"))
    assert_eq(default_ref(git_dir), "HEAD")

    ignore(run_git(git_dir, ["symbolic-ref", "HEAD", "refs/tags/v1"]))
    assert_eq(read_head_default_ref(git_dir), Some("HEAD"))
    assert_eq(default_ref(git_dir), "HEAD")

    // Reftable sentinel or missing repository must fall back cleanly.
    @fs.write_file(
      git_dir + "/HEAD",
      "ref: refs/heads/.invalid\n",
      create_mode=CreateOrTruncate,
    )
    assert_eq(read_head_default_ref(git_dir), None)
    assert_eq(read_head_default_ref(root + "/missing.git"), None)
  })
}

///|
async test "batch_read_utf8_blobs decodes valid blobs and isolates invalid UTF-8" {
  @test_support.with_git_test_repo((_, git_dir) => {
    let ok_blob = run_git(git_dir, ["rev-parse", "master:README.md"])
      .trim()
      .to_owned()
    let bad_path = git_dir + "/bad-utf8.bin"
    @fs.write_file(bad_path, b"bad-\xff-bytes", create_mode=CreateOrTruncate)
    let bad_blob = run_git(git_dir, ["hash-object", "-w", bad_path])
      .trim()
      .to_owned()
    let results = batch_read_utf8_blobs(
      git_dir,
      [ok_blob, bad_blob, ok_blob],
      max_blob_bytes=65536,
    )
    assert_eq(results.length(), 3)
    assert_true(results[0] is Ok(_))
    assert_true(results[1] is Err(_))
    assert_true(results[2] is Ok(_))
  })
}

///|
async test "test merge requires exact ordered parents and tree even with replacements" {
  @test_support.with_git_test_repo((_, dir) => {
    let target = branch_sha(dir, "master")
    let tree = run_git(dir, ["rev-parse", "master^{tree}"]).trim().to_owned()
    let commit = async fn(parents) {
      create_commit(
        dir,
        tree~,
        parents~,
        message="test\n",
        author=system_git_identity,
        committer=system_git_identity,
        failure_message="fixture commit failed",
      )
    }
    let head = commit([target])
    let comparison = compare_commits(dir, head, target, "master")
    let revision = { ..comparison, merge_tree: tree, }
    let candidate = commit([target, head])
    let reversed = commit([head, target])
    assert_true(matches_test_merge(dir, revision, candidate))
    assert_false(matches_test_merge(dir, revision, reversed))
    assert_false(matches_test_merge(dir, revision, head))
    assert_false(matches_test_merge(dir, revision, tree))
    assert_false(
      matches_test_merge(dir, revision, commit([target, head, reversed])),
    )
    assert_false(
      matches_test_merge(dir, { ..revision, merge_tree: head, }, candidate),
    )
    ignore(run_git(dir, ["update-ref", "refs/heads/feature", head]))
    let after : PullRefs = { head, merge: "", target, tree, }
    async fn publish(number : Int64) -> Unit {
      let before = read_pull_refs(dir, number)
      publish_pull_comparison(
        dir,
        number,
        "feature",
        Some(revision),
        number,
        before,
        after,
        retain_range=true,
      )
      recover_pull_comparison(dir, number, number, before, after, true)
    }
    publish(42L)
    assert_eq(
      run_git(dir, ["rev-parse", "refs/pull/42/head"]).trim().to_owned(),
      head,
    )
    ignore(run_git(dir, ["update-ref", "refs/pull/42/merge", candidate]))
    publish(43L)
    assert_eq(
      split_lines(run_git(dir, ["for-each-ref", "refs/moonhub/archive/"])).length(),
      3,
    )
    assert_eq(run_git(dir, ["for-each-ref", "refs/moonhub/mr/"]), "")
    publish(42L)
    assert_eq(run_git(dir, ["for-each-ref", "refs/pull/42/merge"]), "")
    ignore(run_git(dir, ["replace", reversed, candidate]))
    assert_false(matches_test_merge(dir, revision, reversed))
  })
}

///|
async test "PR archive reconciliation verifies owners and never changes live or unrelated refs" {
  @test_support.with_git_test_repo((_, dir) => {
    let head = branch_sha(dir, "master")
    let tree = run_git(dir, ["rev-parse", "master^{tree}"]).trim().to_owned()
    let prefix = "refs/moonhub/archive/"
    let live = "refs/pull/42/head"
    let owned : Map[String, String] = Map([])
    owned[head] = "commit"
    ignore(run_git(dir, ["update-ref", live, head]))
    ignore(run_git(dir, ["update-ref", prefix + tree, tree]))
    assert_eq(reconcile_pull_archive(dir, owned, apply=false), (1, 1))
    assert_eq(reconcile_pull_archive(dir, owned, apply=true), (1, 1))
    assert_eq(reconcile_pull_archive(dir, owned, apply=true), (0, 0))
    assert_eq(run_git(dir, ["rev-parse", live]).trim().to_owned(), head)
    ignore(run_git(dir, ["update-ref", prefix + tree, head]))
    try reconcile_pull_archive(dir, owned, apply=true) catch {
      Failure(_) => ()
      e => raise e
    } noraise {
      _ => fail("archive name collision accepted")
    }
    assert_eq(
      run_git(dir, ["rev-parse", prefix + tree]).trim().to_owned(),
      head,
    )
    ignore(run_git(dir, ["update-ref", "-d", prefix + tree, head]))
    for bad in ["a".repeat(40), tree] {
      let invalid : Map[String, String] = Map([])
      invalid[bad] = "commit"
      try reconcile_pull_archive(dir, invalid, apply=true) catch {
        Failure(_) => ()
        e => raise e
      } noraise {
        _ => fail("missing or mistyped object accepted")
      }
      assert_eq(
        run_git(dir, ["rev-parse", prefix + head]).trim().to_owned(),
        head,
      )
    }
  })
}

///|
async test "import rejects symbolic refs and occupied destinations atomically" {
  @test_support.with_git_test_repo((_, dir) => {
    ignore(run_git(dir, ["update-ref", "refs/pull/1/head", "master"]))
    for target in ["refs/heads/master", "refs/heads/missing"] {
      ignore(run_git(dir, ["symbolic-ref", "refs/pull/2/head", target]))
      try prepare_import_refs(dir, archive=true) catch {
        Failure(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted symbolic ref")
      }
      ignore(run_git(dir, ["symbolic-ref", "--delete", "refs/pull/2/head"]))
    }
    ignore(
      run_git(dir, ["update-ref", "refs/moonhub/imported/pull/1/head", "master"]),
    )
    let before = run_git(dir, ["show-ref"])
    try prepare_import_refs(dir, archive=true) catch {
      Failure(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted occupied archive")
    }
    assert_eq(run_git(dir, ["show-ref"]), before)
  })
}

///|
async test "review metadata, fingerprint and merge tree use raw imported objects" {
  @test_support.with_git_test_repo((_, dir) => {
    let base = branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "topic", base, "actual")
    let revision = compare_branches(dir, "topic", "master")
    let fingerprint = review_diff_hash(dir, revision).unwrap()
    let tree = run_git(dir, ["rev-parse", head + "^{tree}"]).trim().to_owned()
    ignore(run_git(dir, ["replace", head, base]))
    prepare_import_refs(dir, archive=true)
    let diff = ["diff", base, head]
    assert_eq(merge_git(dir, diff, object_mode=RespectReplacements), "")
    assert_true(merge_git(dir, diff).contains("+actual"))
    assert_eq(review_diff_hash(dir, revision), Some(fingerprint))
    assert_eq(merged_tree(dir, revision), tree)
    assert_eq(
      revision_commits(dir, revision, 1L)[0].subject,
      "Update topic: actual",
    )
    let selected = revision_comparison(dir, revision, Some(head))
    assert_eq(selected.base_sha, base)
    assert_eq(selected.commit.unwrap().subject, "Update topic: actual")
  })
}
