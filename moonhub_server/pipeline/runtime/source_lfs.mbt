///|
#derive(FromJson)
priv struct PointerListing {
  files : Array[LfsPointer]
}

///|
#derive(FromJson)
priv struct LfsPointer {
  oid : String
  oid_type : String
  size : Double
}

///|
#derive(ToJson)
priv struct LfsEntry {
  oid : String
  size : Int32
}

///|
// The wire format is one JSON manifest line followed by the objects in order.
// Objects are resolved from scope-isolated CAS first, with read-only fallback
// to legacy repository-local `lfs/objects/aa/bb/<sha256>` files.
priv enum LfsObjectSource {
  Cas
  LegacyFile(String)
}

///|
priv struct LfsSourceObject {
  oid : String
  size : Int64
  source : LfsObjectSource
}

///|
async fn lfs_source_objects(
  cas_service : @cas.Service,
  repository_id : @ids.RepositoryId,
  git_dir : String,
  sha : String,
) -> Array[LfsSourceObject] {
  let scan_storage = @fs.tmpdir(prefix="moonhub-lfs-scan-")
  defer @fs.rmdir(scan_storage, recursive=true)
  let listing = @async.with_task_group(group => {
    let (reader, stdout) = @process.read_from_process()
    defer reader.close()
    let child = @process.spawn(
      group,
      "git",
      @gitops.git_args(
        git_dir,
        [
          "-c",
          "core.hooksPath=/dev/null",
          "-c",
          "lfs.fetchinclude=",
          "-c",
          "lfs.fetchexclude=",
          "-c",
          "lfs.storage=" + scan_storage,
          "lfs",
          "ls-files",
          "--json",
          sha,
        ],
        object_mode=RawObjects,
      ),
      inherit_env=false,
      extra_env={
        "PATH": @env.get_env_var("PATH").unwrap_or("/usr/bin:/bin"),
        "HOME": "/nonexistent",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_TERMINAL_PROMPT": "0",
      },
      stdin=@process.redirect_from_file("/dev/null"),
      stdout~,
      stderr=@process.redirect_to_file("/dev/null"),
      cancel_handler=@process.hard_cancel(),
    )
    let bytes : Array[Byte] = []
    while reader.read_some(max_len=8192) is Some(chunk) {
      guard bytes.length() + chunk.length() <= 4194304 else {
        raise @domain.BadRequest(
          message="Git LFS pointer listing exceeds 4 MiB",
        )
      }
      bytes.push_iter(chunk.iter())
    }
    guard child.wait() == 0 else {
      raise @domain.BadRequest(
        message="cannot enumerate Git LFS pointers; verify git-lfs is installed",
      )
    }
    @json.parse(@utf8.decode(Bytes::from_array(bytes))) catch {
      _ => raise @domain.BadRequest(message="invalid Git LFS pointer listing")
    }
  })
  if listing is { "files": Null, .. } {
    return []
  }
  let pointers : PointerListing = @json.from_json(listing) catch {
    _ => raise @domain.BadRequest(message="invalid Git LFS pointer listing")
  }
  let files = pointers.files
  let sizes : Map[String, Int64] = Map([])
  let objects : Array[LfsSourceObject] = []
  let mut total = 0L
  let root = @fs.realpath(git_dir)
  for file in files {
    let { oid, oid_type, size, } = file
    guard oid_type == "sha256" &&
      oid.length() == 64 &&
      oid.iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
      raise @domain.BadRequest(message="invalid Git LFS pointer")
    }
    guard size >= 0.0 &&
      size <= 268435456.0 &&
      size == size.to_int().to_double() else {
      raise @domain.BadRequest(
        message="invalid Git LFS object size or object exceeds 256 MiB",
      )
    }
    let size = size.to_int().to_int64()
    if sizes.get(oid) is Some(previous) {
      guard previous == size else {
        raise @domain.BadRequest(message="inconsistent Git LFS object size")
      }
      continue
    }
    guard size <= 268435456L - total && objects.length() < 1024 else {
      raise @domain.BadRequest(
        message="source checkout exceeds the Git LFS object count or 256 MiB limit",
      )
    }
    let source = if cas_service.find_object_size(repository_id, oid)
      is Some(cas_size) &&
      cas_size == size {
      Cas
    } else {
      let path = "\{root}/lfs/objects/\{oid[:2]}/\{oid[2:4]}/\{oid}"
      let available = (@fs.realpath(path) == path &&
      @fs.kind(path, follow_symlink=false) is Regular &&
      @fs.file_size(path) == size) catch {
        _ => false
      }
      guard available else {
        raise @domain.NotFound(
          message="Git LFS object \{oid} is missing or has the wrong size; populate the repository LFS store",
        )
      }
      LegacyFile(path)
    }
    sizes[oid] = size
    objects.push({ oid, size, source, })
    total += size
  }
  objects
}

///|
pub async fn Coordinator::stream_dependency_lfs(
  self : Coordinator,
  root : String,
  token : String,
  target : String,
  reference : String,
  send : async (String, Int64, async (async (Bytes) -> Unit) -> Unit) -> Unit,
) -> Unit {
  let scope = self.dependency_scope(token, "moonhub", target, reference)
  let sha = scope.sha
  guard @gitops.valid_commit_sha(sha) &&
    scope.repository_id is Some(repository_id) else {
    raise @domain.Forbidden(message="Git LFS requires a pinned source checkout")
  }
  let repo = @domain.parse_transport_repo(target)
  let check_scope = () => {
    let current = self.dependency_scope(
      token,
      "moonhub",
      target,
      reference,
      count_request=false,
    )
    guard current.run_id == scope.run_id &&
      current.grant_id == scope.grant_id &&
      current.repository_id == scope.repository_id &&
      current.sha == sha else {
      raise @domain.Forbidden(message="Git LFS source grant changed")
    }
  }
  @async.with_timeout(
    60000,
    () => {
      let lifetime = @repository.repository_reader_lock(root, repository_id)
      defer lifetime.close()
      check_scope()
      let git_dir = @repository.resolve_repository_dir(root, repo)
      check_scope()
      let cas_service = @cas.Service::new(
        self.pool,
        root,
        storage?=self.storage,
      )
      let objects = lfs_source_objects(cas_service, repository_id, git_dir, sha)
      let manifest = @utf8.encode(
        ToJson::to_json(
          objects.map(item => LfsEntry::{
            oid: item.oid,
            size: item.size.to_int(),
          }),
        ).stringify() +
        "\n",
      )
      let length = manifest.length().to_int64() +
        objects.fold(init=0L, (sum, item) => sum + item.size)
      check_scope()
      send(sha, length, consume => {
        consume(manifest)
        for item in objects {
          match item.source {
            Cas => {
              let found = cas_service.with_object_reader(
                repository_id,
                item.oid,
                (stored_size, reader) => {
                  guard stored_size == item.size else {
                    raise @domain.BadRequest(
                      message="Git LFS object changed during download",
                    )
                  }
                  while reader.read() is Some(chunk) {
                    check_scope()
                    consume(chunk)
                  }
                },
              )
              guard found else {
                raise @domain.BadRequest(
                  message="Git LFS object removed during download",
                )
              }
            }
            LegacyFile(path) => {
              let file = @fs.open(path, mode=ReadOnly)
              defer file.close()
              guard file.kind() is Regular && file.size() == item.size else {
                raise @domain.BadRequest(
                  message="Git LFS object changed during download",
                )
              }
              let mut remaining = item.size.to_int()
              while remaining > 0 {
                let chunk = file.read_exactly(Int32::min(remaining, 65536))
                check_scope()
                consume(chunk)
                remaining -= chunk.length()
              }
            }
          }
        }
      })
    },
    error=@domain.BadRequest(message="Git LFS source transfer timed out"),
  )
}
