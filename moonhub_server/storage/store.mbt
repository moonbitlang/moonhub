///|
#derive(ToJson)
priv struct PutObject {
  key : String
  size : Int32
}

///|
#derive(ToJson)
priv struct ComposePart {
  key : String
  size : String
  digest : String
}

///|
#derive(ToJson)
priv struct ComposeObject {
  key : String
  parts : Array[ComposePart]
}

///|
#derive(ToJson)
priv struct ObjectKey {
  key : String
}

///|
pub async fn Store::put(self : Store, key : String, bytes : Bytes) -> Unit {
  object_key(key)
  guard !bytes.is_empty() && bytes.length() <= 134217728 else {
    raise IntegrityFailure
  }
  match self.backend {
    Filesystem(root) => {
      let path = fs_path(root, key, true)
      @fs.write_file(
        path,
        bytes,
        create_mode=CreateNew,
        permission=0o600,
        sync=Full,
      )
    }
    S3 =>
      ignore(
        self.s3_command(
          "put",
          Put(PutObject::{ key, size: bytes.length(), }),
          bytes,
        ),
      )
  }
}

///|
pub async fn Store::compose(
  self : Store,
  key : String,
  parts : Array[Part],
) -> ObjectInfo {
  object_key(key)
  guard !parts.is_empty() && parts.length() <= 256 else { raise InvalidKey }
  let scope_key = key.split_once("/").unwrap().0
  for part in parts {
    object_key(part.key)
    guard part.key.split_once("/").unwrap().0 == scope_key &&
      part.size > 0L &&
      part.size <= 134217728L &&
      part.digest.length() == 64 else {
      raise IntegrityFailure
    }
  }
  match self.backend {
    Filesystem(root) => {
      let path = fs_path(root, key, false)
      let output = @fs.open(
        path,
        mode=ReadWrite,
        create_mode=CreateNew,
        permission=0o600,
      )
      defer output.close()
      let mut success = false
      defer (if !success { @fs.remove(path) catch { _ => () } })
      let hasher = @crypto.SHA256::new()
      let mut total = 0L
      for part in parts {
        let input_path = fs_path(root, part.key, false)
        guard @fs.kind(input_path, follow_symlink=false) is Regular else {
          raise IntegrityFailure
        }
        let input = @fs.open(input_path, mode=ReadOnly)
        defer input.close()
        guard input.size() == part.size else { raise IntegrityFailure }
        let part_hash = @crypto.SHA256::new()
        let mut size = 0L
        while input.read_some(max_len=65536) is Some(chunk) {
          size += chunk.length().to_int64()
          guard size <= part.size else { raise IntegrityFailure }
          part_hash.update(chunk)
          hasher.update(chunk)
          output.write(chunk)
        }
        guard size == part.size &&
          @crypto.bytes_to_hex_string(part_hash.finalize()) == part.digest else {
          raise IntegrityFailure
        }
        total += size
      }
      output.sync()
      success = true
      {
        size: total,
        digest: "sha256:" + @crypto.bytes_to_hex_string(hasher.finalize()),
      }
    }
    S3 => {
      let result = self.s3_command(
        "compose",
        Compose(ComposeObject::{
          key,
          parts: parts.map(part => ComposePart::{
            key: part.key,
            size: part.size.to_string(),
            digest: part.digest,
          }),
        }),
        b"",
      )
      guard result is { size: Some(size), digest: Some(digest), .. } else {
        raise Unavailable
      }
      { size: @json.from_json(Json::string(size)), digest, }
    }
  }
}

///|
// The callback owns a bounded stream only for this scope. Backends validate the
// object size before the callback can send HTTP response headers.
pub async fn Store::with_reader(
  self : Store,
  key : String,
  size : Int64,
  consume : async (Reader) -> Unit,
) -> Unit {
  object_key(key)
  match self.backend {
    Filesystem(root) => {
      let path = fs_path(root, key, false)
      guard @fs.kind(path, follow_symlink=false) is Regular else {
        raise IntegrityFailure
      }
      let file = @fs.open(path, mode=ReadOnly)
      defer file.close()
      guard file.size() == size else { raise IntegrityFailure }
      let mut remaining = size
      consume({
        next: () => {
          let chunk = file.read_some(max_len=65536)
          if chunk is Some(bytes) {
            remaining -= bytes.length().to_int64()
          }
          guard remaining >= 0L && (chunk is Some(_) || remaining == 0L) else {
            raise IntegrityFailure
          }
          chunk
        },
      })
    }
    S3 => self.s3_stream(key, size, consume)
  }
}

///|
/// Read an exact byte range `[offset, offset + length)` from a stored object.
/// Used by Xet Xorb byte-range reconstruction without downloading full Xorbs.
pub async fn Store::read_range(
  self : Store,
  key : String,
  offset : Int64,
  length : Int32,
) -> Bytes {
  object_key(key)
  guard offset >= 0L && length > 0 && length <= 67108864 else {
    raise IntegrityFailure
  }
  match self.backend {
    Filesystem(root) => {
      let path = fs_path(root, key, false)
      guard @fs.kind(path, follow_symlink=false) is Regular else {
        raise IntegrityFailure
      }
      let file = @fs.open(path, mode=ReadOnly)
      defer file.close()
      let total = file.size()
      guard offset + length.to_int64() <= total else { raise IntegrityFailure }
      file.read_exactly_at(length, position=offset)
    }
    S3 => self.s3_read_range(key, offset, length)
  }
}

///|
pub async fn Store::remove(self : Store, key : String) -> Unit {
  object_key(key)
  match self.backend {
    Filesystem(root) => {
      if !@fs.exists(root) {
        return
      }
      let (scope_key, _) = key.split_once("/").unwrap()
      if !@fs.exists(root + "/" + scope_key.to_owned()) {
        return
      }
      let path = fs_path(root, key, false)
      if @fs.exists(path) {
        @fs.remove(path)
      }
    }
    S3 => ignore(self.s3_command("remove", Remove(ObjectKey::{ key, }), b""))
  }
}

///|
pub async fn Store::remove_namespace(self : Store, scope_key : String) -> Unit {
  namespace_key(scope_key)
  match self.backend {
    Filesystem(root) => {
      if !@fs.exists(root) || !@fs.exists(root + "/" + scope_key) {
        return
      }
      @fs.rmdir(fs_directory(root, scope_key, false), recursive=true)
    }
    S3 =>
      ignore(
        self.s3_command(
          "remove_namespace",
          Remove(ObjectKey::{ key: scope_key, }),
          b"",
        ),
      )
  }
}

///|
// Only needed to recover legacy filesystem orphans which predate the deletion
// journal. New S3 namespaces always have a durable reservation or deletion intent.
pub async fn Store::visit_filesystem_namespaces(
  self : Store,
  visit : async (String) -> Bool,
) -> Unit {
  match self.backend {
    Filesystem(root) => {
      if !@fs.exists(root) {
        return
      }
      guard @fs.kind(root, follow_symlink=false) is Directory else {
        raise IntegrityFailure
      }
      let directory = @fs.opendir(root)
      defer directory.close()
      while directory.next() is Some(entry) {
        let key = entry.name
        if key.length() == 64 &&
          key.iter().all(c => c.is_ascii_digit() || ('a' <= c && c <= 'f')) &&
          !visit(key) {
          break
        }
      }
    }
    S3 => ()
  }
}

///|
let cas_temp_seq : Ref[Int64] = Ref(0L)

///|
fn valid_sha256_hex(hex : String) -> Bool {
  hex.length() == 64 &&
  hex.iter().all(c => c.is_ascii_digit() || ('a' <= c && c <= 'f'))
}

///|
fn next_cas_temp_suffix() -> String {
  cas_temp_seq.val += 1L
  "\{@async.now().to_string()}-\{cas_temp_seq.val.to_string()}"
}

///|
/// Stream a content-addressed object with bounded memory, verifying both exact
/// byte length and SHA-256 before atomic publication. Supports 0-byte objects
/// and idempotent publication when the exact content already exists.
pub async fn Store::put_stream(
  self : Store,
  key : String,
  expected_size : Int64,
  expected_sha256 : String,
  next : async () -> Bytes?,
) -> ObjectInfo {
  object_key(key)
  guard expected_size >= 0L && valid_sha256_hex(expected_sha256) else {
    raise IntegrityFailure
  }
  match self.backend {
    Filesystem(root) => {
      let path = fs_path(root, key, true)
      let tmp = path + ".tmp-" + next_cas_temp_suffix()
      let file = @fs.open(
        tmp,
        mode=ReadWrite,
        create_mode=CreateNew,
        permission=0o600,
      )
      let mut published = false
      defer (if !published { @fs.remove(tmp) catch { _ => () } })
      let hasher = @crypto.SHA256::new()
      let mut total = 0L
      {
        defer file.close()
        while next() is Some(chunk) {
          if chunk.is_empty() {
            continue
          }
          total += chunk.length().to_int64()
          guard total <= expected_size else { raise IntegrityFailure }
          hasher.update(chunk)
          file.write(chunk)
        }
        guard total == expected_size else { raise IntegrityFailure }
        let actual = @crypto.bytes_to_hex_string(hasher.finalize())
        guard actual == expected_sha256 else { raise IntegrityFailure }
        file.sync()
      }
      @fs.rename(tmp, path, replace=false) catch {
        _ => {
          // Concurrent upload of the same content-addressed object: accept
          // idempotently only if the existing file matches expected size.
          let ok = (@fs.kind(path, follow_symlink=false) is Regular &&
          @fs.file_size(path) == expected_size) catch {
            _ => false
          }
          guard ok else { raise IntegrityFailure }
          @fs.remove(tmp) catch {
            _ => ()
          }
        }
      }
      published = true
      { size: total, digest: "sha256:" + expected_sha256, }
    }
    S3 => {
      let hasher = @crypto.SHA256::new()
      let mut total = 0L
      if expected_size <= 8388608L {
        let buf : Array[Byte] = []
        while next() is Some(chunk) {
          if chunk.is_empty() {
            continue
          }
          total += chunk.length().to_int64()
          guard total <= expected_size else { raise IntegrityFailure }
          hasher.update(chunk)
          buf.append(chunk.to_array())
        }
        guard total == expected_size else { raise IntegrityFailure }
        let actual = @crypto.bytes_to_hex_string(hasher.finalize())
        guard actual == expected_sha256 else { raise IntegrityFailure }
        let bytes = Bytes::from_array(buf)
        ignore(
          self.s3_command(
            "put_cas",
            PutCas(PutCasObject::{
              key,
              size: bytes.length(),
              sha256: expected_sha256,
            }),
            bytes,
          ),
        )
        return { size: total, digest: "sha256:" + expected_sha256, }
      }
      let (scope_key, _) = key.split_once("/").unwrap()
      let stage_prefix = scope_key.to_owned() +
        "/cas_stage_" +
        next_cas_temp_suffix() +
        "_"
      let parts : Array[Part] = []
      let buffer : Array[Byte] = []
      defer @async.protect_from_cancel(() => {
        for part in parts {
          self.remove(part.key) catch {
            _ => ()
          }
        }
      })
      let flush : async () -> Unit = () => {
        guard !buffer.is_empty() && parts.length() < 256 else {
          raise IntegrityFailure
        }
        let bytes = Bytes::from_array(buffer)
        let part_key = stage_prefix + parts.length().to_string()
        self.put(part_key, bytes)
        parts.push({
          key: part_key,
          size: bytes.length().to_int64(),
          digest: @crypto.bytes_to_hex_string(@crypto.sha256(bytes)),
        })
        buffer.clear()
      }
      while next() is Some(chunk) {
        if chunk.is_empty() {
          continue
        }
        total += chunk.length().to_int64()
        guard total <= expected_size else { raise IntegrityFailure }
        hasher.update(chunk)
        for b in chunk {
          buffer.push(b)
          if buffer.length() == 8388608 {
            flush()
          }
        }
      }
      if !buffer.is_empty() {
        flush()
      }
      guard total == expected_size else { raise IntegrityFailure }
      let actual = @crypto.bytes_to_hex_string(hasher.finalize())
      guard actual == expected_sha256 else { raise IntegrityFailure }
      let info = self.compose(key, parts) catch {
        _ =>
          match self.head(key) {
            Some(existing) if existing.size == expected_size =>
              { size: expected_size, digest: "sha256:" + expected_sha256, }
            _ => raise IntegrityFailure
          }
      }
      guard info.size == expected_size &&
        info.digest == "sha256:" + expected_sha256 else {
        raise IntegrityFailure
      }
      info
    }
  }
}

///|
pub async fn Store::head(self : Store, key : String) -> ObjectHead? {
  object_key(key)
  match self.backend {
    Filesystem(root) => {
      if !@fs.exists(root) {
        return None
      }
      let (scope_key, _) = key.split_once("/").unwrap()
      if !@fs.exists(root + "/" + scope_key.to_owned()) {
        return None
      }
      let path = fs_path(root, key, false)
      if !@fs.exists(path) {
        return None
      }
      guard @fs.kind(path, follow_symlink=false) is Regular else {
        raise IntegrityFailure
      }
      Some({ size: @fs.file_size(path), sha256: None, })
    }
    S3 => {
      let response = self.s3_command("head", Head(ObjectKey::{ key, }), b"")
      guard response.exists == Some(true) && response.size is Some(size_str) else {
        return None
      }
      let size : Int64 = @json.from_json(Json::string(size_str)) catch {
        _ => raise Unavailable
      }
      Some({ size, sha256: response.sha256, })
    }
  }
}

///|
/// Verify that an object exists at `key` with exact `expected_size` and
/// `expected_sha256`. Uses S3's stored SHA-256 checksum when present and falls
/// back to bounded streaming verification otherwise.
pub async fn Store::verify_digest(
  self : Store,
  key : String,
  expected_size : Int64,
  expected_sha256 : String,
) -> Bool {
  guard expected_size >= 0L && valid_sha256_hex(expected_sha256) else {
    return false
  }
  let head = self.head(key) catch { _ => return false }
  guard head is Some(meta) && meta.size == expected_size else { return false }
  if meta.sha256 is Some(actual) {
    return actual == expected_sha256
  }
  let hasher = @crypto.SHA256::new()
  let ok = try {
    self.with_reader(key, expected_size, reader => {
      while reader.read() is Some(chunk) {
        hasher.update(chunk)
      }
    })
    true
  } catch {
    _ => false
  }
  ok && @crypto.bytes_to_hex_string(hasher.finalize()) == expected_sha256
}

///|
pub async fn Store::presign_put(
  self : Store,
  key : String,
  size : Int64,
  sha256 : String,
  expires_in~ : Int32 = 900,
) -> PresignedRequest? {
  object_key(key)
  guard size >= 0L &&
    valid_sha256_hex(sha256) &&
    expires_in >= 60 &&
    expires_in <= 3600 else {
    raise IntegrityFailure
  }
  match self.backend {
    Filesystem(_) => None
    S3 => {
      let response = self.s3_command(
        "presign_put",
        PresignPut(PresignPutObject::{
          key,
          size: size.to_string(),
          sha256,
          expires_in,
        }),
        b"",
      )
      guard response is { url: Some(url), headers: Some(headers), .. } else {
        raise Unavailable
      }
      Some({
        url,
        headers,
        expires_in: response.expires_in.unwrap_or(expires_in),
      })
    }
  }
}

///|
pub async fn Store::presign_get(
  self : Store,
  key : String,
  expires_in~ : Int32 = 900,
) -> PresignedRequest? {
  object_key(key)
  guard expires_in >= 60 && expires_in <= 3600 else { raise IntegrityFailure }
  match self.backend {
    Filesystem(_) => None
    S3 => {
      let response = self.s3_command(
        "presign_get",
        PresignGet(PresignGetObject::{ key, expires_in, }),
        b"",
      )
      guard response is { url: Some(url), .. } else { raise Unavailable }
      Some({
        url,
        headers: response.headers.unwrap_or({}),
        expires_in: response.expires_in.unwrap_or(expires_in),
      })
    }
  }
}
