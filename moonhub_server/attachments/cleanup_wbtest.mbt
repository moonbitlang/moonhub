///|
async test "repository deletion journals attachments and retries partial cleanup under the upload lock" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let file = upload(pool, root, scope, actor, "test.txt", b"attachment")
    let path = storage_path(root, file.id)
    @fs.write_text(path + ".tmp", "partial upload")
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
    @fs.remove(path + ".tmp")
    cleanup_pending(pool, root)
    cleanup_pending(pool, root)
    assert_true(@db_test.attachment_garbage_count(pool) == 0)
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
      @fs.write_text(storage_path(root, id), "persisted")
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
