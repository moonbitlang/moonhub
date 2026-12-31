///|
async test "manifest and file stages share all sixteen wait positions without starting Git" {
  let executor = DiffExecutor::new()
  executor.slots.acquire()
  let sha = "a".repeat(40)
  let started = @async.Semaphore(16, initial_value=0)
  @async.with_task_group(group => {
    let tasks = []
    for i in 0..<16 {
      tasks.push(
        group.spawn(() => {
          started.release()
          if i % 2 == 0 {
            ignore(executor.manifest("missing-repository", sha, sha))
          } else {
            ignore(
              executor.execute("queued-\{i}", () => {
                fail("source loaded before admission")
              }),
            )
          }
        }),
      )
    }
    for _ in 0..<16 {
      started.acquire()
    }
    assert_eq(executor.waiting, 16)
    assert_eq(executor.inflight.length(), 9)
    assert_eq(executor.coalesced_requests, 7L)
    try ignore(executor.manifest("missing-repository", sha, sha)) catch {
      DiffFailure(reason) => assert_true(reason.contains("queue is full"))
      err => raise err
    } noraise {
      _ => fail("manifest bypassed queue")
    }
    for task in tasks {
      task.cancel()
    }
    for task in tasks {
      task.wait() catch {
        @async.WaitedTaskAlreadyCancelled => ()
        err => raise err
      }
    }
  })
  try ignore(executor.manifest("missing-repository", sha, sha)) catch {
    DiffFailure(reason) => assert_true(reason.contains("queue wait exceeded"))
    err => raise err
  } noraise {
    _ => fail("manifest did not time out in queue")
  }
  assert_eq(executor.waiting, 0)
  assert_eq(executor.completed, 0)
  assert_eq(executor.cache.length(), 0)
  executor.slots.release()
}

///|
async test "manifest work is coalesced across pagination and cached for files and anchors" {
  @test_support.with_git_test_repo((root, _) => {
    let dir = "\{root}/alice/demo.git"
    let (base, head) = @test_support.structured_diff_fixture(dir)
    let joined = @async.Semaphore(1, initial_value=0)
    let executor = DiffExecutor::new(
      observe=event => {
        if event is { "coalesced": true, .. } {
          joined.release()
        }
      },
      worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
    )
    executor.slots.acquire()
    @async.with_task_group(group => {
      let first = group.spawn(() => executor.manifest(dir, base, head))
      let second = group.spawn(() => executor.manifest(dir, base, head, page=2))
      joined.acquire()
      assert_eq(executor.waiting, 2)
      assert_eq(executor.inflight.length(), 1)
      executor.slots.release()
      let first = first.wait()
      let second = second.wait()
      assert_eq(first.files.length(), 100)
      assert_true(second.files.length() > 0)
      assert_true(first.summary is Some(_) && first.summary == second.summary)
    })
    assert_eq(executor.completed, 1)
    assert_eq(executor.coalesced_requests, 1L)
    assert_eq(executor.cache_hits, 0)
    let second = executor.manifest(dir, base, head, page=2)
    for
      (old_path, new_path, side) in [
        ("", "z-add.txt", "new"),
        ("z-delete.txt", "", "old"),
        ("z-old.txt", "z-new.txt", "old"),
        ("z-old.txt", "z-new.txt", "new"),
      ] {
      let anchor : DiffAnchor = {
        commit_sha: "",
        base_sha: base,
        head_sha: head,
        old_path,
        new_path,
        side,
        start_line: 1L,
        end_line: 1L,
        context: "saved",
      }
      let (manifest, id) = executor.locate_anchor(dir, anchor).unwrap()
      assert_eq(manifest.page, 2)
      assert_true(second.files.iter().any(f => f.id == id))
    }
    assert_eq(executor.completed, 1)
    let first = executor.manifest(dir, base, head)
    let bad = first.files.filter(f => f.path_error is Some(_))
    assert_eq(bad.length(), 3)
    assert_true(bad.iter().any(f => f.status.has_prefix("R")))
    let ids : Map[String, Bool] = Map([])
    for file in first.files {
      ids[file.id] = true
    }
    assert_eq(ids.length(), first.files.length())
    let escaped = first.files
      .iter()
      .find_first(f => f.new_path == "\"bad-\\xff\"" && f.path_error is None)
      .unwrap()
    assert_true(
      bad.iter().any(f => f.new_path == escaped.new_path && f.id != escaped.id),
    )
    // Invalid names return before admission, blob reads or a worker launch.
    executor.slots.acquire()
    for file in bad {
      let result = executor.file(
        dir,
        first,
        file.id,
        @diff_protocol.Options::new(),
      )
      assert_true(result.document is None)
      assert_eq(result.error, file.path_error)
    }
    executor.slots.release()
    assert_eq(executor.completed, 1)
    let good = first.files
      .iter()
      .find_first(f => f.new_path == "a-100.txt")
      .unwrap()
    let document = executor.file(
      dir,
      first,
      good.id,
      @diff_protocol.Options::new(),
    )
    assert_true(document.document is Some(_))
    ignore(
      executor.structured(
        dir,
        base,
        head,
        @diff_protocol.Options::new(),
        file_id=good.id,
      ),
    )
    assert_eq(executor.completed, 2)
    assert_eq(executor.cache.length(), 2)
  })
}

///|
async test "manifest parsing and sorting remain cancellable within the execution deadline" {
  let a = "a".repeat(40)
  let raw = @utf8.encode(
    ":100644 100644 \{a} \{a} M\u{0000}x.mbt\u{0000}".repeat(20000),
  )
  let executor = DiffExecutor::new(deadline_ms=1)
  try
    ignore(
      executor.compute_cached("large", "manifest", () => {
        Manifest(parse_diff_files(raw))
      }),
    )
  catch {
    DiffFailure(reason) => assert_true(reason.contains("manifest timed out"))
    err => raise err
  } noraise {
    _ => fail("manifest parsing blocked the deadline")
  }
  assert_true(executor.slots.try_acquire())
  executor.slots.release()
  assert_eq(executor.cache.length(), 0)
  let full = parse_diff_files(
    @utf8.encode(":100644 100644 \{a} \{a} M\u{0000}x.mbt\u{0000}"),
  )
  let unsorted = Array::make(20000, full.files[0])
  try
    ignore(
      executor.compute_cached("sort", "manifest", () => {
        Manifest({ ..full, files: sort_diff_files(unsorted), })
      }),
    )
  catch {
    DiffFailure(reason) => assert_true(reason.contains("manifest timed out"))
    err => raise err
  } noraise {
    _ => fail("manifest sorting blocked the deadline")
  }
  assert_eq(executor.cache.length(), 0)
  assert_true(executor.slots.try_acquire())
  executor.slots.release()
}

///|
async test "valid path identities retain the existing algorithm and either invalid rename side is isolated" {
  let sha = "a".repeat(40)
  let meta = @utf8.encode(":100644 100644 \{sha} \{sha} R100\u{0000}")
  let bytes = meta.to_array()
  bytes.append(b"old-\xff\x00valid-new\x00".to_array())
  bytes.append(meta.to_array())
  bytes.append(b"valid-old\x00new-\xfe\x00".to_array())
  let files = parse_diff_files(Bytes::from_array(bytes)).files
  assert_eq(files.length(), 2)
  assert_true(files.iter().all(f => f.path_error is Some(_)))
  assert_true(files[0].id != files[1].id)
  let normal = parse_diff_files(
      @utf8.encode(":100644 100644 \{sha} \{sha} M\u{0000}normal.mbt\u{0000}"),
    ).files[0]
  assert_eq(
    normal.id,
    @crypto.bytes_to_hex_string(
      @crypto.sha256(
        @utf8.encode(
          (["normal.mbt", "normal.mbt", "100644", "100644", sha, sha] : Json).stringify(),
        ),
      ),
    ),
  )
}

///|
async test "chunked manifest merge preserves interface priority and lexical pagination order" {
  let sha = "a".repeat(40)
  let raw = StringBuilder()
  for i in 0..<1025 {
    raw.write_string(
      ":100644 100644 \{sha} \{sha} M\u{0000}file-\{2024 - i}.mbt\u{0000}",
    )
  }
  raw.write_string(
    ":100644 100644 \{sha} \{sha} M\u{0000}pkg.generated.mbti\u{0000}",
  )
  let files = parse_diff_files(@utf8.encode(raw.to_string())).files
  assert_eq(files.length(), 1026)
  assert_eq(files[0].new_path, "pkg.generated.mbti")
  for i in 0..<1025 {
    assert_eq(files[i + 1].new_path, "file-\{1000 + i}.mbt")
  }
}

///|
async test "concurrent manifests do not share work across Git object modes" {
  @test_support.with_git_test_repo((_, dir) => {
    let base = branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(
      dir,
      "feature",
      base,
      "original content\n",
      preserve_files=true,
    )
    ignore(run_git(dir, ["replace", head, base]))
    let executor = DiffExecutor::new(cache_limit_bytes=0L)
    @async.with_task_group(group => {
      let default = group.spawn(() => executor.manifest(dir, base, head))
      let raw = group.spawn(() => {
        executor.manifest(dir, base, head, object_mode=RawObjects)
      })
      let default = default.wait()
      let raw = raw.wait()
      assert_true(default.files.is_empty())
      assert_eq(raw.files.map(file => file.new_path), ["README.md"])
      assert_true(raw.comparison_id != default.comparison_id)
    })
    assert_eq(executor.completed, 2)
    assert_eq(executor.coalesced_requests, 0L)
  })
}

///|
async test "split_raw_and_numstat separates combined raw, rename, and binary numstat records cleanly" {
  let a = "a".repeat(40)
  let b = "b".repeat(40)
  let raw_part = ":100644 100644 \{a} \{b} M\u{0000}:colon-name.txt\u{0000}:100644 100644 \{a} \{a} R100\u{0000}old.txt\u{0000}new.txt\u{0000}"
  let numstat_part = "3\t1\t:colon-name.txt\u{0000}-\t-\t\u{0000}old.txt\u{0000}new.txt\u{0000}"
  let combined = @utf8.encode(raw_part + numstat_part)
  guard split_raw_and_numstat(combined) is Some((raw, numstat)) else {
    fail("expected combined raw/numstat split")
  }
  assert_eq(raw, @utf8.encode(raw_part))
  assert_eq(numstat, @utf8.encode(numstat_part))
  let stats = parse_diff_numstat(numstat)
  let full = parse_diff_files(raw, stats~)
  assert_eq(full.summary.total_files, 2)
  assert_eq(full.summary.additions, Some(3L))
  assert_eq(full.summary.deletions, Some(1L))
  assert_eq(full.summary.binary_files, 1)
}

///|
test "diff identities hash byte-compatible positional arrays" {
  let options = diff_options()
  let examples : Array[(DiffIdentity, Json)] = [
    (
      RawFile("ff", "ef", "a", "b", "c", "d"),
      ["raw-path-bytes", "ff", "ef", "a", "b", "c", "d"],
    ),
    (
      Comparison("/repo", "base", "head", RespectReplacements),
      ["/repo", "base", "head"],
    ),
    (
      Comparison("/repo", "base", "head", RawObjects),
      ["/repo", "base", "head", "raw-objects"],
    ),
    (ManifestKey("key"), [@diff_protocol.protocol_version, "key"]),
    (
      DocumentKey("key", "file", options),
      [
        @diff_protocol.protocol_version,
        @diff_protocol.engine_version,
        "key",
        "file",
        options.to_json(),
      ],
    ),
  ]
  for (input, legacy) in examples {
    assert_eq(
      diff_identity(input),
      @crypto.bytes_to_hex_string(
        @crypto.sha256(@utf8.encode(legacy.stringify())),
      ),
    )
  }
}
