///|
async test "repository deletion journals legacy attachments and retries partial cleanup under the upload lock" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    // Seed a legacy pre-Schema-108 attachment (cas_storage_scope IS NULL) on disk.
    let legacy_id = @identity.random_hex(32)
    let legacy_bytes = b"legacy-attachment"
    let digest = @crypto.bytes_to_hex_string(@crypto.sha256(legacy_bytes))
    let init_lock = open_attachment_storage_lock(root)
    init_lock.close()
    let path = storage_path(root, legacy_id)
    @fs.write_file(path, legacy_bytes, permission=0o600)
    @fs.write_file(path + ".tmp", "partial upload")
    pool.with_transaction(tx => {
      @queries.reserve_upload(
        tx,
        legacy_id,
        scope.id,
        actor.id,
        "legacy.txt",
        "application/octet-stream",
        legacy_bytes.length().to_int64(),
        digest,
      )
      @queries.mark_ready(tx, legacy_id)
    })
    // Legacy attachment reads cleanly via fallback path before deletion.
    assert_eq(read(pool, root, scope, actor, legacy_id).bytes, legacy_bytes)
    @repository.delete_repository(
      pool,
      root,
      actor,
      repo,
      scope.id.0,
      repo.path(),
    )
    {
      assert_true(@db_test.attachment_count(pool) == 0)
      assert_eq(@db_test.attachment_garbage_count(pool), 1)
    }
    let uploader = @filelock.acquire(open_attachment_storage_lock(root))
    defer uploader.close()
    cleanup_pending(pool, root)
    assert_true(@fs.exists(path))
    uploader.close()
    // The first file disappeared before a restart; the temporary file is unsafe.
    @fs.remove(path)
    @fs.remove(path + ".tmp")
    @fs.mkdir(path + ".tmp")
    cleanup_pending(pool, root)
    {
      let row = @db_test.attachment_cleanup_failure(pool)
      assert_eq((row.attempts : Int64), 1L)
      assert_false((row.last_error : String).is_empty())
      ignore(@db_test.retry_attachment_cleanup(pool))
    }
    @fs.rmdir(path + ".tmp")
    cleanup_pending(pool, root)
    cleanup_pending(pool, root)
    assert_true(@db_test.attachment_garbage_count(pool) == 0)
  })
}

///|
async test "CAS-backed attachments deduplicate per repository, isolate across repositories, and sweep via CAS GC" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let demo_repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let public_repo : @domain.RepoId = { owner: "alice", name: "public", }
    let demo = @repository.repository_scope(pool, actor, demo_repo)
    let pub_scope = @repository.repository_scope(pool, actor, public_repo)
    let cas_service = @cas.Service::new(pool, root)
    let payload = b"shared-cas-attachment-payload"
    let digest = @crypto.bytes_to_hex_string(@crypto.sha256(payload))
    let first = upload(
      pool,
      root,
      demo,
      actor,
      "first.txt",
      payload,
      cas=cas_service,
    )
    let dup = upload(
      pool,
      root,
      demo,
      actor,
      "dup.txt",
      payload,
      cas=cas_service,
    )
    let other = upload(
      pool,
      root,
      pub_scope,
      actor,
      "other.txt",
      payload,
      cas=cas_service,
    )
    // Bytes live in CAS, not legacy .attachments/<id>.
    assert_false(@fs.exists(storage_path(root, first.id)))
    assert_false(@fs.exists(storage_path(root, dup.id)))
    assert_eq(
      read(pool, root, demo, actor, first.id, cas=cas_service).bytes,
      payload,
    )
    assert_eq(
      read(pool, root, demo, actor, dup.id, cas=cas_service).bytes,
      payload,
    )
    assert_eq(
      read(pool, root, pub_scope, actor, other.id, cas=cas_service).bytes,
      payload,
    )
    // Same-repo uploads share 1 cas_object; cross-repo upload has its own isolated scope.
    let cas_count : Int64 = pool
      .query_one("SELECT COUNT(*) AS n FROM cas_object WHERE oid = $1", params=[
        digest,
      ])
      .get_name("n")
    assert_eq(cas_count, 2L)
    // GC while attachments exist MUST preserve both CAS objects.
    let gc_before = cas_service.run_gc_once(grace_ms=0L, cleanup_delay_ms=0L)
    assert_eq(gc_before.swept_objects, 0)
    // Delete demo repository: CAS attachments do NOT enqueue legacy attachment_file_garbage,
    // and CAS GC reclaims demo's unreferenced blob while preserving public's isolated copy.
    @repository.delete_repository(
      pool,
      root,
      actor,
      demo_repo,
      demo.id.0,
      demo_repo.path(),
    )
    assert_eq(@db_test.attachment_garbage_count(pool), 0)
    let gc_after = cas_service.run_gc_once(grace_ms=0L, cleanup_delay_ms=0L)
    assert_eq(gc_after.swept_objects, 1)
    assert_eq(gc_after.deleted_blobs, 1)
    assert_eq(
      read(pool, root, pub_scope, actor, other.id, cas=cas_service).bytes,
      payload,
    )
  })
}

///|
async test "attachment cleanup survives restart and refuses traversal and storage symlinks" {
  @test_support.with_git_test_repo((root, _) => {
    @async.with_task_group(group => {
      let config = @db_test.test_database_config(group)
      let pool = @database.open_configured_database(
        group,
        postgres_config=config,
      )
      @database.initialize_db(pool)
      let id = "a".repeat(64)
      let lock = open_attachment_storage_lock(root)
      lock.close()
      @fs.write_file(storage_path(root, id), "persisted")
      ignore(@db_test.enqueue_attachment_cleanup(pool, id))
      pool.close()
      let reopened = @database.open_configured_database(
        group,
        postgres_config=config,
      )
      defer reopened.close()
      @database.initialize_db(reopened)
      cleanup_pending(reopened, root)
      assert_false(@fs.exists(storage_path(root, id)))
      {
        let rows = @db_test.remaining_attachment_garbage(reopened)
        assert_eq(rows.length(), 1)
        assert_eq((rows[0].id : String), "../outside")
        assert_eq((rows[0].attempts : Int64), 1L)
      }
      @fs.rename("\{root}/.attachments", "\{root}/safe")
      @fs.symlink(target="\{root}/safe", "\{root}/.attachments")
      try cleanup_pending(reopened, root) catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("followed attachment storage symlink")
      }
    })
  })
}
