///|
async test "workspace numstat preserves byte paths rename records and binary state" {
  let raw = b"2\t3\tplain\tname\n.txt\x00-\t-\tbinary\x000\t0\t\x00old\xff\x00new\xfe\x00"
  assert_true(
    summarize_numstat(raw)
    is {
      total_files: 3,
      additions: Some(2L),
      deletions: Some(3L),
      binary_files: 1,
    },
  )
  let stats = parse_diff_numstat(raw)
  assert_eq(stats.length(), 3)
  let key = (old : Bytes, new : Bytes) => {
    @crypto.bytes_to_hex_string(old) + ":" + @crypto.bytes_to_hex_string(new)
  }
  let text = stats[key(b"plain\tname\n.txt", b"plain\tname\n.txt")]
  assert_eq(text.0, Some(2))
  assert_eq(text.1, Some(3))
  assert_eq(text.2, "text")
  let binary = stats[key(b"binary", b"binary")]
  assert_true(binary is (None, None, "binary"))
  assert_true(stats[key(b"old\xff", b"new\xfe")] is (Some(0), Some(0), "text"))
}

///|
async test "workspace manifest index counts the complete comparison and raw changes" {
  @test_support.with_git_test_repo((_, dir) => {
    let (base, head) = @test_support.structured_diff_fixture(dir)
    let executor = DiffExecutor::new()
    let first = executor.manifest(dir, base, head)
    let second = executor.manifest(dir, base, head, page=2)
    assert_eq(first.files.length(), 100)
    assert_true(first.total_files.unwrap() > 100)
    assert_eq(first.total_files, second.total_files)
    assert_true(first.summary == second.summary)
    // 105 edits, two renames (one edited), four adds and one delete.
    assert_true(
      first.summary
      is Some(
        {
          total_files: 112,
          additions: Some(110L),
          deletions: Some(107L),
          binary_files: 0,
        },
      ),
    )
    assert_eq(executor.completed, 1)
    assert_eq(executor.cache_hits, 1)
    assert_eq(
      first.total_files,
      Some(first.files.length() + second.files.length()),
    )
    let text = first.files
      .iter()
      .find_first(file => file.new_path == "a-100.txt")
      .unwrap()
    assert_eq(text.additions, Some(1))
    assert_eq(text.deletions, Some(1))
    assert_eq(text.stats_status, Some("text"))
    let rename = second.files
      .iter()
      .find_first(file => file.old_path == "z-old.txt")
      .unwrap()
    assert_true(rename.status.has_prefix("R"))
    assert_eq(rename.additions, Some(1))
    assert_eq(rename.deletions, Some(1))
    assert_eq(first.comparison_id, second.comparison_id)
  })
}

///|
async test "unavailable statistics can be retried without evicting complete manifests or exceeding cache budget" {
  @test_support.with_git_test_repo((_, dir) => {
    let (base, head) = @test_support.structured_diff_fixture(dir)
    let executor = DiffExecutor::new()
    let manifest = executor.manifest(dir, base, head)
    assert_false(executor.retry_unavailable_statistics(dir, base, head))
    let files = manifest.files.map(file => {
      ..file,
      stats_status: Some("unavailable"),
      additions: None,
      deletions: None,
    })
    let value = Manifest({
      files,
      summary: {
        total_files: files.length(),
        additions: None,
        deletions: None,
        binary_files: 0,
      },
    })
    let key = manifest_cache_key(dir, base, head, RespectReplacements)
    executor.cache_result(key, value, value.retained_bytes())
    assert_false(
      executor.retry_unavailable_statistics(
        dir,
        base,
        head,
        object_mode=RawObjects,
      ),
    )
    assert_true(executor.retry_unavailable_statistics(dir, base, head))
    assert_eq(executor.cache.length(), 0)
    assert_eq(executor.cache_bytes, 0L)
    let retried = executor.manifest(dir, base, head)
    assert_eq(retried.files[0].id, manifest.files[0].id)
    assert_eq(retried.files[0].stats_status, Some("text"))
    assert_diff_cache_budget(executor)
  })
}

///|
async test "summary widens raw counts and never reports partial totals" {
  let sha = "a".repeat(40)
  let meta = ":100644 100644 \{sha} \{sha} M\u{0}"
  let raw = @utf8.encode(
    "\{meta}name\twith\nbreak\u{0}\{meta}binary\u{0}\{meta}extra\u{0}",
  )
  let stats = "2147483647\t1\tname\twith\nbreak\u{0}-\t-\tbinary\u{0}"
  let partial = parse_diff_files(
    raw,
    stats=parse_diff_numstat(@utf8.encode(stats)),
  )
  assert_true(
    partial.summary
    is { total_files: 3, additions: None, deletions: None, binary_files: 1, },
  )
  let complete = parse_diff_files(
    raw,
    stats=parse_diff_numstat(@utf8.encode(stats + "1\t2147483647\textra\u{0}")),
  )
  assert_true(
    complete.summary
    is {
      total_files: 3,
      additions: Some(2147483648L),
      deletions: Some(2147483648L),
      binary_files: 1,
    },
  )
  assert_true(
    summarize_numstat(@utf8.encode(stats + "1\t2147483647\textra\u{0}")) ==
    complete.summary,
  )
  let empty = parse_diff_files(b"")
  assert_true(
    empty.summary
    is {
      total_files: 0,
      additions: Some(0L),
      deletions: Some(0L),
      binary_files: 0,
    },
  )
}

///|
test "older manifests can omit the summary" {
  let old : DiffManifest = @json.from_json({
    "protocol": "moonhub-diff/1",
    "engine": "old",
    "comparison_id": "id",
    "base_sha": "base",
    "head_sha": "head",
    "page": 1,
    "has_more": false,
    "total_files": 0,
    "files": [],
  })
  assert_true(old.summary is None)
}

///|
async test "patch summaries share admission and cache without building a manifest" {
  @test_support.with_git_test_repo((_, dir) => {
    let (base, head) = @test_support.structured_diff_fixture(dir)
    let executor = DiffExecutor::new(worker="/missing/worker")
    executor.slots.acquire()
    @async.with_task_group(group => {
      async fn read() {
        executor.patch_summary(dir, base, head, object_mode=RawObjects)
      }
      let first = group.spawn(read)
      let second = group.spawn(read)
      @async.with_timeout(1000, () => {
        while executor.waiting < 2 {
          @async.sleep(0)
        }
      })
      executor.slots.release()
      assert_true(first.wait() == second.wait())
    })
    assert_eq(executor.coalesced_requests, 1L)
    assert_eq(executor.completed, 1)
    assert_eq(executor.cache.length(), 1)
    assert_true(executor.cache.keys().next().unwrap().has_prefix("summary:"))
    let bytes = executor.output_bytes
    // Account for exactly one Git output in the cold path and none on a hit.
    let expected = browse_git(
      dir,
      [
        "diff", "--numstat", "-z", "--no-ext-diff", "--no-textconv", "--find-renames",
        base, head, "--",
      ],
      16777216,
    )
    assert_eq(bytes, expected.length().to_int64())
    let summary = executor.patch_summary(
      dir,
      base,
      head,
      object_mode=RawObjects,
    )
    assert_eq(executor.output_bytes, bytes)
    assert_eq(executor.cache_hits, 1)
    let manifest = executor.manifest(dir, base, head, object_mode=RawObjects)
    assert_true(manifest.summary == Some(summary))
    assert_eq(executor.completed, 2)
    assert_diff_cache_budget(executor)
    let fresh = DiffExecutor::new()
    let manifest = fresh.manifest(dir, base, head)
    assert_true(
      Some(
        fresh.patch_summary(dir, base, head, object_mode=RespectReplacements),
      ) ==
      manifest.summary,
    )
    assert_eq(fresh.completed, 1)
    assert_eq(fresh.cache_hits, 1)
    let empty = fresh.patch_summary(dir, base, base, object_mode=RawObjects)
    assert_true(empty == parse_diff_files(b"").summary)
  })
}

///|
async test "patch stats never cache failures or lose a known raw count" {
  let sha = "b".repeat(40)
  let executor = DiffExecutor::new()
  let key = manifest_cache_key("missing", sha, sha, RawObjects)
  let partial = parse_diff_files(
    @utf8.encode(":100644 100644 \{sha} \{sha} M\u{0}file\u{0}"),
  )
  let value = Manifest(partial)
  executor.cache_result(key, value, value.retained_bytes())
  for _ in 0..<2 {
    let summary = executor.patch_summary(
      "missing",
      sha,
      sha,
      object_mode=RawObjects,
    )
    assert_true(
      summary is { total_files: 1, additions: None, deletions: None, .. },
    )
  }
  assert_eq(executor.failures, 2)
  assert_eq(executor.cache.length(), 1)
  assert_eq(executor.completed, 0)
  @test_support.with_git_test_repo((_, dir) => {
    let head = branch_sha(dir, "master")
    let empty = DiffExecutor::new(cache_limit_bytes=0L)
    for _ in 0..<2 {
      ignore(empty.patch_summary(dir, head, head, object_mode=RawObjects))
    }
    assert_eq(empty.completed, 2)
    assert_eq(empty.cache_bytes, 0L)
  })
}
