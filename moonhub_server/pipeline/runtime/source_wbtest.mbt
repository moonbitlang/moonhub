///|
async test "source bundle Git diagnostics are streamed and bounded" {
  let (code, diagnostic) = source_bundle_command(
    "sh",
    [
      "-c", "i=0; while [ $i -lt 2000 ]; do printf x >&2; i=$((i + 1)); done; exit 17",
    ],
    { "PATH": "/bin:/usr/bin" },
  )
  assert_eq(code, 17)
  assert_eq(diagnostic.length(), 512)
  assert_true(diagnostic.all(ch => ch == 'x'))
  assert_eq(
    source_git_error("fetch pinned source", 128, "fatal: missing object\r\n"),
    "Git failed while attempting to fetch pinned source (exit code 128): fatal: missing object",
  )
  assert_true(
    source_git_error("fetch pinned source", 128, "x".repeat(600)).length() < 600,
  )
}

///|
test "tar rejects symlinks and submodules while both formats reject unsafe paths" {
  let hash = "a".repeat(40)
  validate_source_tree(
    "100644 blob \{hash}\tREADME.md\u{0000}100755 blob \{hash}\tbin/build\u{0000}",
  )
  validate_source_tree(
    "120000 blob \{hash}\tlink\u{0000}160000 commit \{hash}\tsrc/parser\u{0000}",
    allow_git_entries=true,
  )
  for
    entry in [
      "120000 blob \{hash}\tlink",
      "160000 commit \{hash}\tmodule",
      "100644 blob \{hash}\t.home/.moon/config",
      "100644 blob \{hash}\t.tmp/file",
      "100644 blob \{hash}\t.git/config",
      "120000 blob \{hash}\t.git/config",
      "160000 commit \{hash}\t.home/module",
      "160000 commit \{hash}\t.tmp/module",
      "160000 commit \{hash}\tsrc/.git/module",
      "160000 commit \{hash}\t../module",
      "160000 commit \{hash}\t/absolute-module",
      "160000 commit \{hash}\tsrc\\module",
      "160000 commit \{hash}\tsrc\nmodule",
      "040000 tree \{hash}\tdirectory",
      "160000 blob \{hash}\twrong-type",
      "100644 blob \{hash}\t../outside",
      "100644 blob \{hash}\t/absolute",
      "100644 blob \{hash}\ta\nfile",
    ] {
    try validate_source_tree(entry + "\u{0000}") catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("unsafe checkout tree accepted")
    }
    if entry != "120000 blob \{hash}\tlink" &&
      entry != "160000 commit \{hash}\tmodule" {
      try
        validate_source_tree(entry + "\u{0000}", allow_git_entries=true)
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("unsafe bundle tree accepted")
      }
    }
  }
}

///|
async test "full source history budget includes annotated tags" {
  let root = @fs.tmpdir(prefix="moonhub-history-budget-")
  defer @fs.remove(root, recursive=true)
  let repo : @domain.RepoId = { owner: "alice", name: "source", }
  @fs.mkdir(root + "/alice")
  let dir = repo.git_dir(root)
  assert_eq(
    @process.run("git", ["init", "--bare", "--quiet", dir]).exit_code,
    0,
  )
  let tree = @gitops.merge_git(dir, ["mktree"]).trim().to_owned()
  let sha = @gitops.merge_git(dir, ["commit-tree", tree, "-m", "source"])
    .trim()
    .to_owned()
  ignore(
    source_bundle(
      root,
      repo,
      sha,
      full_history=true,
      expanded_history_limit=1024L,
    ),
  )
  ignore(
    @gitops.merge_git(dir, [
      "tag",
      "-a",
      "v1",
      sha,
      "-m",
      "tag body ".repeat(256),
    ]),
  )
  try
    ignore(
      source_bundle(
        root,
        repo,
        sha,
        full_history=true,
        expanded_history_limit=1024L,
      ),
    )
  catch {
    @domain.BadRequest(message~) =>
      assert_true(message.contains("expanded object budget"))
    err => raise err
  } noraise {
    _ => fail("annotated tag omitted from the expanded history budget")
  }
}
