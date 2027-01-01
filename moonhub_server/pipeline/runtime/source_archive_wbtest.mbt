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
      ignore(
        @db_test.seed_display_run(
          pool,
          number.to_int64() + 1L,
          sha,
          "refs/moonhub/pipelines/" + suffix,
        ),
      )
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

///|
async test "retention preview is read-only, deduplicates shared archive blobs, and reports protected reasons" {
  @test_support.with_repository_test_data((pool, root) => {
    let dir = root + "/alice/demo.git"
    let sha = @gitops.commit_at_ref(dir, "HEAD").unwrap()
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_settings(pool, actor, {
        owner: "alice",
        name: "demo",
      }).scope
    let shared_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="shared-12345",
      )
      .trim()
      .to_owned()
    let unique_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="unique-67890",
      )
      .trim()
      .to_owned()

    // Old completed run #1 (shared blob) + recent completed run #2 (same shared blob)
    let (old_run_id, old_attempt_id) = @db_test.seed_retention_completed_run(
      pool,
      1L,
      sha,
      "refs/moonhub/pipelines/old-shared",
      "2026-01-01 00:00:00",
      log_text="hello old build log\n",
    )
    ignore(old_run_id)
    let (_, recent_attempt_id) = @db_test.seed_retention_completed_run(
      pool,
      2L,
      sha,
      "refs/moonhub/pipelines/recent-shared",
      "2026-01-29 00:00:00",
      log_text="hello recent log\n",
    )
    // Old completed run #3 (unique blob) -> reclaimable
    ignore(
      @db_test.seed_retention_completed_run(
        pool, 3L, sha, "refs/moonhub/pipelines/old-unique", "2026-01-02 00:00:00",
      ),
    )
    // Old active run #4 -> protected
    ignore(
      @db_test.seed_retention_active_run(
        pool, 4L, sha, "refs/moonhub/pipelines/active-run", "2026-01-01 00:00:00",
      ),
    )
    // Old open-PR merge check run #5 -> protected
    ignore(
      @db_test.seed_retention_merge_check_run(
        pool,
        10L,
        5L,
        sha,
        "refs/moonhub/pipelines/open-pr",
        "2026-01-01 00:00:00",
        open=true,
      ),
    )
    // Old completed run #6 reused by active consumer run #7 -> protected
    let (reused_source_id, _) = @db_test.seed_retention_completed_run(
      pool, 6L, sha, "refs/moonhub/pipelines/reused-source", "2026-01-01 00:00:00",
    )
    ignore(
      @db_test.seed_retention_reused_consumer(
        pool, reused_source_id, 7L, sha, "refs/moonhub/pipelines/reused-consumer",
        "2026-01-29 00:00:00",
      ),
    )
    // Push events: one pending (protected) and one old processed (reclaimable)
    let pending_ev = @db_test.seed_retention_ref_event(
      pool, "push:pending", "refs/heads/master", sha, "ready", "2026-01-01 00:00:00",
    )
    let done_ev = @db_test.seed_retention_ref_event(
      pool, "push:done", "refs/heads/master", sha, "processed", "2026-01-01 00:00:00",
    )
    for
      pair in [
        ("refs/moonhub/pipelines/old-shared", sha),
        ("refs/moonhub/source-archives/old-shared", shared_blob),
        ("refs/moonhub/pipelines/recent-shared", sha),
        ("refs/moonhub/source-archives/recent-shared", shared_blob),
        ("refs/moonhub/pipelines/old-unique", sha),
        ("refs/moonhub/source-archives/old-unique", unique_blob),
        ("refs/moonhub/pipelines/active-run", sha),
        ("refs/moonhub/source-archives/active-run", shared_blob),
        ("refs/moonhub/pipelines/open-pr", sha),
        ("refs/moonhub/source-archives/open-pr", shared_blob),
        ("refs/moonhub/pipelines/reused-source", sha),
        ("refs/moonhub/source-archives/reused-source", shared_blob),
        ("refs/moonhub/push-events/\{pending_ev}", sha),
        ("refs/moonhub/push-bases/\{pending_ev}", sha),
        ("refs/moonhub/push-events/\{done_ev}", sha),
        ("refs/moonhub/push-bases/\{done_ev}", sha),
      ] {
      ignore(@gitops.merge_git(dir, ["update-ref", pair.0, pair.1]))
    }

    let before_refs = @gitops.merge_git(dir, ["for-each-ref", "refs/moonhub/"])
    let policy : RetentionPolicy = {
      log_retention_days: Some(14L),
      archive_retention_days: Some(14L),
      ref_retention_days: Some(14L),
    }
    let preview = inspect_repository_retention(
      pool,
      scope,
      dir,
      policy,
      now_utc="2026-02-01 00:00:00",
      archive_limit=100L,
    )
    // Strictly read-only: Git refs and database rows are completely unchanged.
    assert_eq(
      @gitops.merge_git(dir, ["for-each-ref", "refs/moonhub/"]),
      before_refs,
    )
    assert_eq(@queries.count_ref_garbage(pool, scope.id), 0L)
    assert_eq(
      @db_test.retention_attempt_log_state(pool, old_attempt_id).logs_expired_at,
      None,
    )
    assert_eq(
      @db_test.retention_attempt_log_state(pool, recent_attempt_id).logs_expired_at,
      None,
    )

    // Usage & logical quota separate from disk space
    assert_eq(preview.completed_runs, 5L)
    assert_eq(preview.active_runs, 2L)
    assert_eq(preview.archive_logical_bytes, 24L) // 12 + 12 deduplicated
    assert_eq(preview.archive_quota_bytes, 100L)
    assert_eq(preview.archive_remaining_bytes, 76L)
    assert_true(preview.quota_note.contains("separately from disk space"))
    // Shared blob is still referenced by recent/active/open-pr/reused runs, so
    // ONLY the unique blob (12 bytes) is counted as reclaimable!
    assert_eq(preview.reclaimable_archive_refs, 2L) // old-shared + old-unique
    assert_eq(preview.reclaimable_archive_bytes, 12L)
    assert_eq(preview.reclaimable_log_attempts, 1L)
    assert_eq(preview.reclaimable_log_bytes, 20L)
    assert_eq(preview.reclaimable_push_event_refs, 2L) // done_ev event + base

    // Protected reasons explain active run, open PR merge check, reused job, pending event, and retention window
    assert_true(
      preview.protected_items.any(p => {
        p.reference == "refs/moonhub/source-archives/active-run" &&
        p.reason.contains("active run")
      }),
    )
    assert_true(
      preview.protected_items.any(p => {
        p.reference == "refs/moonhub/source-archives/open-pr" &&
        p.reason.contains("open pull request merge check")
      }),
    )
    assert_true(
      preview.protected_items.any(p => {
        p.reference == "refs/moonhub/source-archives/reused-source" &&
        p.reason.contains("reused job")
      }),
    )
    assert_true(
      preview.protected_items.any(p => {
        p.reference == "refs/moonhub/push-events/\{pending_ev}" &&
        p.reason.contains("pending push event")
      }),
    )
    assert_true(
      preview.protected_items.any(p => {
        p.reference == "refs/moonhub/source-archives/recent-shared" &&
        p.reason.contains("within saved source archive retention period")
      }),
    )
  })
}

///|
async test "retention cleanup frees small archive budget for new snapshots while keeping retained snapshots byte-identical" {
  @test_support.with_repository_test_data((pool, root) => {
    let dir = root + "/alice/demo.git"
    let sha = @gitops.commit_at_ref(dir, "HEAD").unwrap()
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_settings(pool, actor, {
        owner: "alice",
        name: "demo",
      }).scope
    let old_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="old-archive-bytes",
      )
      .trim()
      .to_owned() // 17 bytes
    let retained_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="keep-archive-byte",
      )
      .trim()
      .to_owned() // 17 bytes
    let next_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="next-archive-byte",
      )
      .trim()
      .to_owned() // 17 bytes

    ignore(
      @db_test.seed_retention_completed_run(
        pool, 1L, sha, "refs/moonhub/pipelines/old-cap", "2026-01-01 00:00:00",
      ),
    )
    ignore(
      @db_test.seed_retention_completed_run(
        pool, 2L, sha, "refs/moonhub/pipelines/keep-cap", "2026-01-29 00:00:00",
      ),
    )
    for
      pair in [
        ("refs/moonhub/pipelines/old-cap", sha),
        ("refs/moonhub/source-archives/old-cap", old_blob),
        ("refs/moonhub/pipelines/keep-cap", sha),
        ("refs/moonhub/source-archives/keep-cap", retained_blob),
      ] {
      ignore(@gitops.merge_git(dir, ["update-ref", pair.0, pair.1]))
    }

    // At 34/35 bytes, a third 17-byte archive is rejected.
    try
      check_source_archive_capacity(pool, dir, next_blob, 17L, limit=35L)
    catch {
      @domain.BadRequest(message~) =>
        assert_eq(
          message, "repository saved pipeline source archives exceed 1 GiB",
        )
      err => raise err
    } noraise {
      _ => fail("expected archive creation to be rejected at capacity")
    }

    let before_bytes = @gitops.merge_git(dir, [
      "cat-file", "blob", retained_blob,
    ])
    // Run retention cleanup (14-day window) to remove old-cap while keeping keep-cap.
    let result = apply_repository_retention(
      pool,
      root,
      scope,
      {
        log_retention_days: Some(14L),
        archive_retention_days: Some(14L),
        ref_retention_days: Some(14L),
      },
      now_utc="2026-02-01 00:00:00",
      archive_limit=35L,
    )
    assert_eq(result.deleted_refs, 2)
    assert_eq(result.pending_journal_items, 0L)
    assert_eq(archive_object(dir, "refs/moonhub/source-archives/old-cap"), None)
    assert_eq(resolve_ref_oid(dir, "refs/moonhub/pipelines/old-cap"), None)

    // After cleanup, quota has room and creation succeeds!
    check_source_archive_capacity(pool, dir, next_blob, 17L, limit=35L)
    ignore(
      @gitops.merge_git(dir, [
        "update-ref", "refs/moonhub/source-archives/next-cap", next_blob,
      ]),
    )
    // Retained snapshot remains untouched and byte-identical for reruns.
    assert_eq(
      archive_object(dir, "refs/moonhub/source-archives/keep-cap"),
      Some(retained_blob),
    )
    assert_eq(
      @gitops.merge_git(dir, ["cat-file", "blob", retained_blob]),
      before_bytes,
    )
  })
}

///|
async test "separate log expiry preserves run results and links while surfacing expired-log notice" {
  @test_support.with_repository_test_data((pool, root) => {
    let dir = root + "/alice/demo.git"
    let sha = @gitops.commit_at_ref(dir, "HEAD").unwrap()
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_settings(pool, actor, {
        owner: "alice",
        name: "demo",
      }).scope
    let (old_run_id, old_attempt_id) = @db_test.seed_retention_completed_run(
      pool,
      1L,
      sha,
      "refs/moonhub/pipelines/log-only",
      "2026-01-01 00:00:00",
      log_text="build output line 1\n",
    )
    ignore(
      @gitops.merge_git(dir, [
        "update-ref", "refs/moonhub/pipelines/log-only", sha,
      ]),
    )
    // Expire logs ONLY (archive and ref retention remain None)
    let result = apply_repository_retention(
      pool,
      root,
      scope,
      {
        log_retention_days: Some(7L),
        archive_retention_days: None,
        ref_retention_days: None,
      },
      now_utc="2026-02-01 00:00:00",
    )
    assert_eq(result.expired_log_attempts, 1L)
    assert_eq(result.reclaimed_log_bytes, 20L)
    assert_eq(result.journaled_refs, 0L)
    assert_eq(
      resolve_ref_oid(dir, "refs/moonhub/pipelines/log-only"),
      Some(sha),
    )

    let log_state = @db_test.retention_attempt_log_state(pool, old_attempt_id)
    assert_eq(log_state.log_bytes, 0L)
    assert_eq(log_state.chunk_count, 0L)
    assert_eq(log_state.tail_count, 0L)
    assert_true(log_state.logs_expired_at is Some(_))

    // Run results & links stay intact
    let summary = @db_test.retention_run_summary(pool, old_run_id)
    assert_eq(summary.status, "completed")
    assert_eq(summary.conclusion, Some("success"))
    assert_eq(summary.source_ref, "refs/moonhub/pipelines/log-only")

    // API / UI log reader clearly reports expiry instead of failing or looking truncated
    let coordinator = Coordinator::new(pool)
    let page = coordinator.read_log_page(
      actor,
      scope.repo,
      @ids.Id::new(1L),
      @ids.Id::new(old_attempt_id),
    )
    assert_true(page.complete)
    assert_eq(page.chunks.length(), 1)
    assert_true(page.chunks[0].text.contains("expired"))
  })
}

///|
async test "interrupted ref cleanup retries failed Git deletions without deleting replacement refs" {
  @test_support.with_repository_test_data((pool, root) => {
    let dir = root + "/alice/demo.git"
    let sha = @gitops.commit_at_ref(dir, "HEAD").unwrap()
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_settings(pool, actor, {
        owner: "alice",
        name: "demo",
      }).scope
    let old_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="old-blob",
      )
      .trim()
      .to_owned()
    let replacement_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="replacement-blob",
      )
      .trim()
      .to_owned()
    ignore(
      @db_test.seed_retention_completed_run(
        pool, 1L, sha, "refs/moonhub/pipelines/retry-case", "2026-01-01 00:00:00",
      ),
    )
    ignore(
      @db_test.seed_retention_completed_run(
        pool, 2L, sha, "refs/moonhub/pipelines/replaced-case", "2026-01-01 00:00:00",
      ),
    )
    for
      pair in [
        ("refs/moonhub/pipelines/retry-case", sha),
        ("refs/moonhub/source-archives/retry-case", old_blob),
        ("refs/moonhub/pipelines/replaced-case", sha),
        ("refs/moonhub/source-archives/replaced-case", old_blob),
      ] {
      ignore(@gitops.merge_git(dir, ["update-ref", pair.0, pair.1]))
    }

    // Simulate interruption right after journaling (execute_journal=false).
    let interrupted = apply_repository_retention(
      pool,
      root,
      scope,
      {
        log_retention_days: None,
        archive_retention_days: Some(7L),
        ref_retention_days: Some(7L),
      },
      now_utc="2026-02-01 00:00:00",
      execute_journal=false,
    )
    assert_eq(interrupted.journaled_refs, 4L)
    assert_eq(interrupted.deleted_refs, 0)
    assert_eq(interrupted.pending_journal_items, 4L)

    // Before background worker runs, a replacement ref is written at replaced-case!
    ignore(
      @gitops.merge_git(dir, [
        "update-ref", "refs/moonhub/source-archives/replaced-case", replacement_blob,
      ]),
    )

    // First background attempt fails on retry-case archive deletion (transient Git error).
    let failed_once = Ref(false)
    let first_deleted = process_repository_ref_garbage(
      pool,
      root,
      repository_id=scope.id,
      delete_ref=async fn(git_dir, ref_name, expected_oid) {
        if ref_name == "refs/moonhub/source-archives/retry-case" &&
          !failed_once.val {
          failed_once.val = true
          raise @domain.BadRequest(message="injected transient git failure")
        }
        default_compare_and_delete_ref(git_dir, ref_name, expected_oid)
      },
    )
    // 2 refs deleted (retry-case pin + replaced-case pin), replaced-case archive skipped due to OID mismatch, retry-case archive kept for retry!
    assert_eq(first_deleted, 2)
    assert_true(failed_once.val)
    assert_eq(@queries.count_ref_garbage(pool, scope.id), 1L)
    // Replacement ref MUST survive untouched!
    assert_eq(
      archive_object(dir, "refs/moonhub/source-archives/replaced-case"),
      Some(replacement_blob),
    )
    assert_eq(
      archive_object(dir, "refs/moonhub/source-archives/retry-case"),
      Some(old_blob),
    )

    // Make retry due immediately and re-run background worker -> succeeds cleanly!
    ignore(@db_test.make_ref_garbage_due_now(pool, scope.id))
    let second_deleted = process_repository_ref_garbage(
      pool,
      root,
      repository_id=scope.id,
    )
    assert_eq(second_deleted, 1)
    assert_eq(@queries.count_ref_garbage(pool, scope.id), 0L)
    assert_eq(
      archive_object(dir, "refs/moonhub/source-archives/retry-case"),
      None,
    )
    assert_eq(
      archive_object(dir, "refs/moonhub/source-archives/replaced-case"),
      Some(replacement_blob),
    )
  })
}
