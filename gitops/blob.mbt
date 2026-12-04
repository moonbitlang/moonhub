///|
pub struct Blob {
  priv git_dir : String
  priv object_id : String
  size : Int64
}

///|
pub async fn lookup_blob(
  git_dir : String,
  sha : String,
  path : String,
) -> Blob? {
  guard valid_commit_sha(sha) && @domain.valid_repo_path(path) else {
    return None
  }
  let (code, output) = merge_git_command(
    git_dir,
    RawObjects.args([
      "--literal-pathspecs", "ls-tree", "-z", "--long", "--full-tree", sha, "--",
      path,
    ]),
    limit=8192,
  )
  guard code == 0 &&
    output.split_once("\t") is Some((metadata, _)) &&
    metadata.split(" ").filter(field => !field.is_empty()).collect()
    is [_, "blob", id, size] &&
    valid_commit_sha(id.to_owned()) else {
    return None
  }
  let size = @string.parse_int64(size.to_owned()) catch { _ => return None }
  guard size >= 0L else { return None }
  Some({ git_dir, object_id: id.to_owned(), size, })
}

///|
pub async fn Blob::preview(
  self : Blob,
  byte_limit : Int32,
  line_limit : Int32,
) -> String? {
  guard self.size <= byte_limit.to_int64() else { return None }
  decode_blob_preview(self.read_bytes(byte_limit), Some(line_limit))
}

///|
fn decode_blob_preview(bytes : Bytes, line_limit : Int32?) -> String? {
  let mut lines = 1
  for byte in bytes {
    if byte == b'\x00' && line_limit is Some(_) {
      return None
    }
    if byte == b'\n' {
      lines += 1
      if line_limit is Some(maximum) && lines > maximum {
        return None
      }
    }
  }
  Some(@utf8.decode(bytes)) catch {
    @utf8.Malformed(_) => None
  }
}

///|
pub async fn Blob::read_bytes(self : Blob, byte_limit : Int32) -> Bytes {
  @async.with_timeout(5000, () => {
    bounded_process(
      "git",
      git_args(
        self.git_dir,
        ["cat-file", "blob", self.object_id],
        object_mode=RawObjects,
      ),
      "",
      byte_limit,
    )
  })
}

///|
pub async fn Blob::stream(self : Blob, consume : async (Bytes) -> Unit) -> Unit {
  let (reader, stdout) = @process.read_from_process()
  defer reader.close()
  @async.with_task_group(group => {
    let child = @process.spawn(
      group,
      "git",
      git_args(
        self.git_dir,
        ["cat-file", "blob", self.object_id],
        object_mode=RawObjects,
      ),
      stdin=@process.redirect_from_file("/dev/null"),
      stdout~,
      stderr=@process.redirect_to_file("/dev/null"),
      cancel_handler=@process.hard_cancel(),
    )
    while @async.with_timeout(30000, () => reader.read_some(max_len=65536))
          is Some(bytes) {
      consume(bytes)
    }
    guard child.wait() == 0 else {
      raise InternalFailure(details="blob download failed")
    }
  })
}
