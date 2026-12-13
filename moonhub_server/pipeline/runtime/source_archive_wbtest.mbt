///|
async test "implicit source tree failures retain bounded Git diagnostics" {
  @test_support.with_git_test_repo((_, dir) => {
    try validate_archive_tree(dir, "f".repeat(40)) catch {
      @domain.BadRequest(message~) => {
        assert_true(message.contains("inspect the pinned tree"))
        assert_true(message.contains("fatal:"))
        assert_true(message.length() < 700)
      }
      err => raise err
    } noraise {
      _ => fail("accepted a missing source commit")
    }
  })
}

///|
async test "implicit archive bytes are released only after Git succeeds" {
  let env : Map[String, String] = { "PATH": "/bin:/usr/bin" }
  let delivered = Ref(0)
  let scratch = @fs.tmpdir(prefix="moonhub-source-archive-failure-")
  defer @fs.rmdir(scratch, recursive=true)
  let path = scratch + "/archive.tar.gz"
  let result = try {
    ignore(
      source_archive_bytes(
        "sh",
        ["-c", "printf archive; printf 'pinned archive failure' >&2; exit 17"],
        env,
        path,
        limit=1048576L,
      ),
    )
    stream_source_archive_file(path, () => (), bytes => {
      ignore(bytes)
      delivered.val += 1
    })
  } catch {
    @domain.BadRequest(message~) => Some(message)
    err => raise err
  } noraise {
    _ => None
  }
  assert_true(
    result is Some(message) && message.contains("pinned archive failure"),
  )
  assert_eq(delivered.val, 0)
}

///|
async test "saved source archive capacity counts unique live blobs and removes orphaned refs" {
  @test_support.with_repository_test_data((pool, root) => {
    let dir = root + "/alice/demo.git"
    let sha = @gitops.commit_at_ref(dir, "HEAD").unwrap()
    let retained = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="saved",
      )
      .trim()
      .to_owned()
    let candidate = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="new",
      )
      .trim()
      .to_owned()
    for number, suffix in ["original", "same-content"] {
      pool.with_client(client => {
        ignore(
          client.execute(
            "INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json) VALUES(1,?,1,'build.yml','Build','master',?,?,1,'workflow','{}')",
            params=[
              number.to_int64() + 1L,
              sha,
              "refs/moonhub/pipelines/" + suffix,
            ],
          ),
        )
      })
      ignore(
        @gitops.merge_git(dir, [
          "update-ref",
          "refs/moonhub/source-archives/" + suffix,
          retained,
        ]),
      )
    }
    let orphan = "refs/moonhub/source-archives/interrupted"
    ignore(@gitops.merge_git(dir, ["update-ref", orphan, candidate]))
    try
      check_source_archive_capacity(pool, dir, candidate, 3L, limit=7L)
    catch {
      @domain.BadRequest(message~) =>
        assert_eq(
          message, "repository saved pipeline source archives exceed 1 GiB",
        )
      err => raise err
    } noraise {
      _ => fail("allowed an archive above the repository budget")
    }
    assert_eq(archive_object(dir, orphan), None)
    assert_eq(
      archive_object(dir, "refs/moonhub/source-archives/original"),
      Some(retained),
    )
    check_source_archive_capacity(pool, dir, candidate, 3L, limit=8L)
    check_source_archive_capacity(pool, dir, retained, 5L, limit=5L)
  })
}

///|
async test "saved source archive stops at the compressed byte limit" {
  @test_support.with_git_test_repo((_, dir) => {
    let sha = @gitops.commit_at_ref(dir, "HEAD").unwrap()
    let scratch = @fs.tmpdir(prefix="moonhub-test-archive-limit-")
    defer @fs.rmdir(scratch, recursive=true)
    let view = scratch + "/repo.git"
    prepare_source_archive_repository(dir, sha, view)
    let path = scratch + "/source.tar.gz"
    try write_bounded_source_archive(dir, view, sha, path, limit=1L) catch {
      @domain.BadRequest(message~) =>
        assert_eq(message, "saved pipeline source archive exceeds 64 MiB")
      err => raise err
    } noraise {
      _ => fail("allowed an archive above the compressed byte limit")
    }
    assert_true(@fs.file_size(path) <= 1L)
  })
}

///|
async test "saved source archive timeout reports a workflow error without publishing a ref" {
  @test_support.with_repository_test_data((pool, root) => {
    let dir = root + "/alice/demo.git"
    let sha = @gitops.commit_at_ref(dir, "HEAD").unwrap()
    let reference = "refs/moonhub/source-archives/timed-out"
    try store_source_archive(pool, dir, reference, sha, timeout_ms=0) catch {
      @domain.BadRequest(message~) =>
        assert_eq(message, "pipeline source archive generation timed out")
      err => raise err
    } noraise {
      _ => fail("saved an archive past its deadline")
    }
    assert_eq(archive_object(dir, reference), None)
  })
}
