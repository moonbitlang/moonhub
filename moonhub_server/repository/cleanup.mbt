///|
pub async fn cleanup_deleted_repositories(
  pool : @database.Database,
  root : String,
) -> Unit {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let work = "\{root}/.repository-cleanup"
  @fs.mkdir(work, recursive=true, permission=0o700) catch {
    err => if !@fs.exists(work) { raise err }
  }
  guard @fs.realpath(work) == work else {
    raise @domain.BadRequest(message="invalid repository cleanup directory")
  }
  guard @gitops.try_file_lock("\{work}/worker.lock") is Some(lock) else {
    return
  }
  defer lock.close()
  let rows = pool.with_client(client => @repo_db.list_garbage(client))
  for row in rows {
    let id : Int64 = row.id
    try {
      let owner : String = row.owner
      let name : String = row.name
      let repo = @domain.parse_transport_repo("\{owner}/\{name}.git")
      let repository_id : @domain.RepositoryId = row.repository_id
      let resource_id : Int64 = row.resource_id
      let kind : String = row.kind
      let relative : String = row.path
      let expected = match kind {
        "git" if resource_id == repository_id.0 => "\{repo.path()}.git"
        "mirror" if resource_id > 0L => ".mirrors/\{resource_id}"
        _ => raise @domain.BadRequest(message="invalid repository cleanup kind")
      }
      guard relative == expected && repo.owner == owner && repo.name == name else {
        raise @domain.BadRequest(message="invalid repository cleanup path")
      }
      let path = if kind == "git" {
        repository_lock_path(root, repo)
      } else {
        mirror_lock_path(root, resource_id)
      }
      guard @gitops.try_file_lock(path) is Some(writer) else {
        defer_busy_cleanup(pool, id)
        continue
      }
      defer writer.close()
      let readers = if kind == "git" {
        guard @gitops.try_file_lock(
            repository_reader_lock_path(root, repository_id),
          )
          is Some(readers) else {
          defer_busy_cleanup(pool, id)
          continue
        }
        Some(readers)
      } else {
        None
      }
      defer (if readers is Some(readers) { readers.close() })
      // Recheck the journal and ownership only after holding both lifetime locks.
      guard pool.with_client(client => {
        @repo_db.find_garbage(
          client, id, repository_id, resource_id, kind, relative, owner, name,
        )
        is Some(_)
      }) else {
        continue
      }
      let registered = pool.with_client(client => {
        if kind == "git" {
          @repo_db.find_git_owner(client, repository_id, owner, name)
        } else {
          @repo_db.find_resource_owner(client, repository_id, resource_id)
        }
      })
      // Mirror directories are globally unique IDs and can be cleaned after a rebuild.
      guard registered is None else {
        raise @domain.BadRequest(
          message="cleanup path belongs to a registered repository",
        )
      }
      let parent = if kind == "git" {
        "\{root}/\{owner}"
      } else {
        "\{root}/.mirrors"
      }
      let parent_kind = Some(@fs.kind(parent, follow_symlink=false)) catch {
        @os_error.OSError(_) as err if err.is_ENOENT() => None
        err => raise err
      }
      guard parent_kind is (None | Some(Directory)) else {
        raise @domain.BadRequest(message="invalid repository cleanup parent")
      }
      if parent_kind is Some(_) {
        guard @fs.realpath(parent) == parent else {
          raise @domain.BadRequest(message="invalid repository cleanup parent")
        }
      }
      let path = "\{root}/\{relative}"
      let target_kind = Some(@fs.kind(path, follow_symlink=false)) catch {
        @os_error.OSError(_) as err if err.is_ENOENT() => None
        err => raise err
      }
      if target_kind is Some(kind) {
        guard kind is Directory && @fs.realpath(path) == path else {
          raise @domain.BadRequest(message="invalid repository cleanup target")
        }
        @fs.rmdir(path, recursive=true)
      }
      pool.with_client(client => ignore(@repo_db.delete_garbage(client, id)))
    } catch {
      err if @async.is_being_cancelled() => raise err
      err => {
        let message = match err {
          @domain.BadRequest(message~) | @gitops.Failure(message~) => message
          _ => "\{err}"
        }
        println("repository cleanup task \{id} failed: \{message}")
        pool.with_client(client => {
          ignore(@repo_db.retry_garbage(client, message, id))
        })
      }
    }
  }
}

///|
// Contention is not a failed attempt. Move busy work behind older due tasks,
// including tasks beyond the current batch, without changing failure history.
async fn defer_busy_cleanup(pool : @database.Database, id : Int64) -> Unit {
  pool.with_client(client => ignore(@repo_db.defer_garbage(client, id)))
}

///|
pub fn start_repository_cleanup_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    let mut transfer_cursor = 0L
    for ;; {
      transfer_cursor = recover_repository_transfers(
        pool,
        root,
        after=transfer_cursor,
      ) catch {
        err if @async.is_being_cancelled() => raise err
        err => {
          println("repository transfer recovery worker failed: \{err}")
          0L
        }
      }
      cleanup_deleted_repositories(pool, root) catch {
        err => println("repository cleanup worker failed: \{err}")
      }
      @async.sleep(1000)
    }
  })
}
