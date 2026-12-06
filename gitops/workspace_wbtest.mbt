///|
async test "workspace numstat preserves byte paths rename records and binary state" {
  let raw = b"2\t3\tplain\tname\n.txt\x00-\t-\tbinary\x000\t0\t\x00old\xff\x00new\xfe\x00"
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
    let value = Manifest(files)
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
