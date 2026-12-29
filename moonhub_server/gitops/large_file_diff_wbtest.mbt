///|
test "incremental source scan validates split Unicode and line endings" {
  let scan = SourceScan::new()
  for chunk in [b"\xf0\x9f", b"\x8c\x99\r", b"\n\nx"] {
    scan.feed(chunk)
  }
  assert_eq(scan.remaining, 0)
  assert_eq(scan.lines, 2)
  assert_true(scan.crlf && scan.lf && scan.last != 10)
  for
    invalid in [
      b"\x00", b"\x80", b"\xc0", b"\xed\xa0", b"\xf4\x90", b"\xe0\x80", b"\xf0\x90x",
    ] {
    try SourceScan::new().feed(invalid) catch {
      DiffFailure(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid source")
    }
  }
}

///|
test "Git line budget bounds both inputs before patch generation" {
  let half = GIT_TOTAL_LINE_LIMIT / 2
  check_git_line_budget(251360, 251360)
  check_git_line_budget(half, half)
  check_git_line_budget(1, GIT_TOTAL_LINE_LIMIT - 1)
  for (old, new) in [(half + 1, half), (half, half + 1), (0, GIT_SOURCE_LIMIT)] {
    try check_git_line_budget(old, new) catch {
      DiffFailure(TOO_LARGE) => ()
      err => raise err
    } noraise {
      _ => fail("accepted excessive combined Git input")
    }
  }
}

///|
async test "Git hunk counts, empty intervals, pairing, empty lines and missing newline" {
  let old : DiffSource = {
    count: 4,
    text: None,
    newline: Some(false),
    eol: "lf",
  }
  let new = { ..old, count: 5, }
  let header = "diff --git a/a b/b\nindex a..b\n--- a/a\n+++ b/b\n"
  let patch = header +
    "@@ -0,0 +1 @@\n+first\n@@ -3,2 +4,2 @@ label\n \n-old\n\\ No newline at end of file\n+new\n\\ No newline at end of file\n"
  let hunks = parse_git_patch(@utf8.encode(patch), old, new)
  assert_eq(hunks.length(), 2)
  assert_true(
    hunks[0].rows is [{ old: None, new: Some({ number: 1, .. }), .. }],
  )
  assert_true(
    hunks[1].rows
    is [
      { kind: "context", .. },
      { old: Some({ number: 4, .. }), new: Some({ number: 5, .. }), .. },
    ],
  )
  for
    bad in [
      "", "@@ -1 +1 @@\n-x\n", "@@ -0 +1 @@\n-x\n+y\n", "@@ -1 +1 @@\n?\n", "@@ -1 +1 @@\n-x\n+y",
      "@@ -1 +1 @@\n-x\n+y\n+z\n", "@@ -4 +4,2 @@\n-a\n+b\n+c\n",
    ] {
    try ignore(parse_git_patch(@utf8.encode(header + bad), old, new)) catch {
      DiffFailure(BAD_PATCH) => ()
      err => raise err
    } noraise {
      _ => fail("accepted malformed patch")
    }
  }
}

///|
async test "Git patch ignores truncated UTF-8 only in the optional hunk heading" {
  let source : DiffSource = {
    count: 1,
    text: None,
    newline: Some(true),
    eol: "lf",
  }
  let header = b"diff --git a/a b/b\nindex a..b\n--- a/a\n+++ b/b\n"
  let heading = @utf8.encode("fn " + "中".repeat(26))
  let patch = header + b"@@ -1 +1 @@ " + heading[:80].to_owned() + b"\n"
  let hunks = parse_git_patch(
    patch + @utf8.encode("-before\n+@@ -1 +1 @@ 中文\n"),
    source,
    source,
  )
  assert_eq(
    hunks[0].rows[0].new.unwrap().segments[0].text,
    "@@ -1 +1 @@ 中文",
  )
  for
    malformed in [
      patch + b"-before\n+@@ -1 +1 @@ \xe4\xb8\n",
      header + b"@@ -1 +1\xe4\xb8 @@\n-before\n+after\n",
    ] {
    try ignore(parse_git_patch(malformed, source, source)) catch {
      DiffFailure("non-UTF-8 content") => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid UTF-8 outside the heading")
    }
  }
}

///|
async test "Git inline anchors distinguish failed recomputation from a stale document" {
  let executor = DiffExecutor::new()
  let base = "a".repeat(40)
  let head = "b".repeat(40)
  let absent = "0".repeat(40)
  let revision : Revision = {
    version: 1L,
    target_branch: "main",
    source_sha: head,
    target_sha: base,
    base_sha: base,
    merge_tree: "",
    block_reason: "",
  }
  let full = parse_diff_files(
    @utf8.encode(":000000 100644 \{absent} \{head} A\u{0}file.mbt\u{0}"),
  )
  let key = manifest_cache_key("repo", base, head, RespectReplacements)
  let cached = Manifest(full)
  executor.cache_result(key, cached, cached.retained_bytes())
  let file = full.files[0]
  let options = @diff_protocol.Options::new(
    mode="line",
    ignore_tests=false,
    ignore_comments=false,
  )
  let comparison = diff_comparison_id("repo", base, head, RespectReplacements)
  let id = diff_identity(GitDocumentKey(comparison, file.id, options))
  let validate = async fn(document_id) {
    let selection : DiffSelection = {
      document_id,
      file_id: file.id,
      hunk_id: "0:0",
      page: 1,
      options,
    }
    executor.validate_anchor(
      "repo",
      revision,
      None,
      selection,
      file.new_path,
      "new",
      1L,
      1L,
    )
  }
  // Only the manifest is cached. Reject the file request without starting Git.
  assert_true(executor.slots.try_acquire())
  executor.waiting = @diff_protocol.queue_limit
  try ignore(validate(id)) catch {
    @domain.BadRequest(message~) => {
      assert_true(message.contains("retry"))
      assert_true(message.contains("draft"))
    }
    err => raise err
  } noraise {
    _ => fail("accepted an unavailable diff")
  }
  executor.waiting = 0
  executor.slots.release()
  // A single added line suffices to exercise the successful Git cache entry.
  let trace : DiffTrace = {
    git_key: "git-file:" + id,
    stage: "patch",
    engine: git_engine,
    fallback: Some("source_lines"),
    patch_bytes: None,
    reused: false,
  }
  let doc = git_line_document(
    "repo",
    file,
    RespectReplacements,
    { text: None, count: 0, newline: None, eol: "absent", },
    { text: Some("ok\n"), count: 1, newline: Some(true), eol: "lf", },
    options,
    trace,
  )
  let value = Document(Json(doc).stringify())
  executor.cache_result(trace.git_key, value, value.retained_bytes())
  assert_eq(validate(id).context, "1: ok\n")
  try ignore(validate("other")) catch {
    @domain.StaleVersion(_) => ()
    err => raise err
  } noraise {
    _ => fail("accepted a changed document")
  }
}

///|
async test "Git fallback has one identity per context and survives cache loss" {
  @test_support.with_git_test_repo((root, _) => {
    let dir = "\{root}/alice/demo.git"
    let make_commit = async fn(last) {
      let id = merge_git(
          dir,
          ["hash-object", "-w", "--stdin"],
          input="x\n".repeat(20000) + last,
        )
        .trim()
        .to_owned()
      let tree = merge_git(
          dir,
          ["mktree"],
          input="100644 blob \{id}\tlarge.mbt\n",
        )
        .trim()
        .to_owned()
      merge_git(dir, ["commit-tree", tree, "-m", "snapshot"]).trim().to_owned()
    }
    let base = make_commit("before")
    let (empty, _) = commit_comparison(dir, base)
    let single = DiffExecutor::new(worker="unused")
    for (from, to) in [(empty, base), (base, empty)] {
      let page = single.manifest(dir, from, to)
      let file = single.file(
        dir,
        page,
        page.files[0].id,
        @diff_protocol.Options::new(),
      )
      let rows = file.document.unwrap().sections[0].hunks[0].rows
      assert_eq(rows.length(), 20001)
      assert_eq(rows[20000].new is Some(_), from == empty)
      assert_eq(rows[20000].old is Some(_), to == empty)
    }
    let head = make_commit("after")
    let executor = DiffExecutor::new(worker="unused")
    let manifest = executor.manifest(dir, base, head)
    let id = manifest.files[0].id
    let first = executor.file(dir, manifest, id, @diff_protocol.Options::new())
    assert_true(first.error is None, msg=first.error.unwrap_or(""))
    assert_eq(first.engine, git_engine)
    assert_true(
      first.options ==
      @diff_protocol.Options::new(
        mode="line",
        ignore_tests=false,
        ignore_comments=false,
      ),
    )
    let doc = first.document.unwrap()
    assert_true(
      doc.sections[0].hunks[0].rows[3]
      is {
        old: Some({ number: 20001, .. }),
        new: Some({ number: 20001, .. }),
        ..
      },
    )
    for mode in ["ast", "line"] {
      let next = executor.file(
        dir,
        manifest,
        id,
        @diff_protocol.Options::new(mode~),
      )
      assert_eq(next.document_id, first.document_id)
    }
    assert_eq(executor.cache_hits, 2)
    let cold = DiffExecutor::new(worker="unused", cache_limit_bytes=0L)
    for context_lines in [0, 3, 23, 20000] {
      let next = cold.file(
        dir,
        manifest,
        id,
        @diff_protocol.Options::new(context_lines~),
      )
      if context_lines == 20000 {
        assert_eq(next.error, Some(TOO_MANY_CHANGES))
        assert_eq(next.retryable, Some(false))
      } else {
        assert_eq(next.document_id == first.document_id, context_lines == 3)
        assert_eq(
          next.document.unwrap().sections[0].hunks[0].rows.length(),
          context_lines + 1,
        )
      }
      assert_true(cold.cache.is_empty() && cold.inflight.is_empty())
    }
  })
}

///|
test "blob preflight rejects wrong identity, types, malformed sizes and excessive inputs" {
  let id = "a".repeat(40)
  for size in [1048576, 1048577, GIT_SOURCE_LIMIT] {
    assert_eq(
      parse_blob_sizes([id], "\{id} blob \{size}\n").get(id),
      Some(size),
    )
  }
  for
    bad in ["blob -1", "blob 33554433", "tree 123", "blob 01", "blob 8\nextra"] {
    try ignore(parse_blob_sizes([id], "\{id} \{bad}\n")) catch {
      DiffFailure(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted bad metadata")
    }
  }
  try ignore(parse_blob_sizes([id], "wrong blob 100\n")) catch {
    DiffFailure(_) => ()
    err => raise err
  } noraise {
    _ => fail("accepted another object")
  }
}

///|
async test "byte threshold, replacement pairing and metadata-only changes" {
  @test_support.with_git_test_repo((root, _) => {
    let dir = "\{root}/alice/demo.git"
    let prefix = ("x".repeat(255) + "\n").repeat(4096)
    let snapshot = async fn(source) {
      let blob = diff_text(
          bounded_process(
            "git",
            git_args(dir, ["hash-object", "-w", "--stdin"]),
            source,
            128,
          ),
        )
        .trim()
        .to_owned()
      let tree = merge_git(
          dir,
          ["mktree"],
          input="100644 blob \{blob}\tREADME.md\n",
        )
        .trim()
        .to_owned()
      merge_git(dir, ["commit-tree", tree, "-m", "bytes"]).trim().to_owned()
    }
    let before = snapshot(prefix)
    let after = snapshot(prefix + "z")
    let executor = DiffExecutor::new(worker="unused")
    let manifest = executor.manifest(dir, before, after, object_mode=RawObjects)
    let file = manifest.files[0]
    let options = @diff_protocol.Options::new(context_lines=0)
    let result = executor.file(
      dir,
      manifest,
      file.id,
      options,
      object_mode=RawObjects,
    )
    assert_true(
      result.document
      is Some(
        {
          sections: [
            {
              hunks: [
                {
                  rows: [{ old: None, new: Some({ number: 4097, .. }), .. }],
                  ..
                },
              ],
              ..
            },
          ],
          ..
        },
      ),
    )
    let tree = merge_git(
        dir,
        ["mktree"],
        input="100755 blob \{file.new_blob}\tREADME.md\n",
      )
      .trim()
      .to_owned()
    let chmod = merge_git(dir, [
        "commit-tree", tree, "-p", after, "-m", "executable",
      ])
      .trim()
      .to_owned()
    let metadata = executor.manifest(dir, after, chmod)
    let result = executor.file(dir, metadata, metadata.files[0].id, options)
    assert_true(result.document is Some({ sections: [{ hunks: [], .. }], .. }))
  })
}
