///|
pub struct Attachment {
  id : String
  url : String
  filename : String
  media_type : String
  byte_size : Int64
}

///|
fn image_type(bytes : Bytes) -> String raise {
  if bytes.length() >= 24 &&
    bytes[:8] == b"\x89PNG\r\n\x1a\n" &&
    bytes[12:16] == b"IHDR" {
    "image/png"
  } else if bytes.length() >= 4 &&
    bytes[:3] == b"\xff\xd8\xff" &&
    bytes[bytes.length() - 2:] == b"\xff\xd9" {
    "image/jpeg"
  } else if bytes.length() >= 13 &&
    (bytes[:6] == b"GIF87a" || bytes[:6] == b"GIF89a") {
    "image/gif"
  } else if bytes.length() >= 16 &&
    bytes[:4] == b"RIFF" &&
    bytes[8:12] == b"WEBP" &&
    (
      bytes[12:16] == b"VP8 " ||
      bytes[12:16] == b"VP8L" ||
      bytes[12:16] == b"VP8X"
    ) {
    "image/webp"
  } else {
    raise @domain.BadRequest(
      message="only PNG, JPEG, GIF and WebP images are supported",
    )
  }
}

///|
fn storage_path(root : String, id : String) -> String {
  "\{root}/.attachments/\{id}"
}

///|
pub async fn upload(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  filename : String,
  bytes : Bytes,
  cas? : @cas.Service,
) -> Attachment {
  @repository.authorize_repository(pool, actor, scope.repo, Write)
  let byte_size = bytes.length().to_int64()
  guard @domain.valid_attachment_size("", byte_size) else {
    raise @domain.BadRequest(
      message="each attachment must be between 1 byte and \{@domain.MAX_ATTACHMENT_BYTES / 1048576} MiB",
    )
  }
  guard !filename.is_empty() &&
    filename.length() <= 200 &&
    !filename.iter().any(c => c.to_int() < 32 || c.to_int() == 127) else {
    raise @domain.BadRequest(message="invalid attachment filename")
  }
  let media_type = image_type(bytes) catch {
    @domain.BadRequest(_) => "application/octet-stream"
    err => raise err
  }
  guard @domain.valid_attachment_size(media_type, byte_size) else {
    raise @domain.BadRequest(
      message="each image must be at most \{@domain.MAX_IMAGE_BYTES / 1048576} MiB",
    )
  }
  let id = @identity.random_hex(32)
  let digest = @crypto.bytes_to_hex_string(@crypto.sha256(bytes))
  let storage_scope = @cas.repo_storage_scope(scope.id)
  let cas_service = cas.unwrap_or_else(() => @cas.Service::new(pool, root))
  @repository.authorize_repository(pool, actor, scope.repo, Write)
  // Reserve metadata with cas_storage_scope first so CAS GC protects the object
  // while uploading and a crash leaves an expirable unready attachment row.
  pool.with_transaction(tx => {
    @repository.require_current_scope_tx(tx, scope)
    @queries.reserve_upload(
      tx,
      id,
      scope.id,
      actor.id,
      filename,
      media_type,
      byte_size,
      digest,
      cas_storage_scope=storage_scope,
    )
  })
  errdefer @async.protect_from_cancel(() => {
    @queries.discard_upload(pool, id) catch {
      _ => ()
    }
  })
  ignore(cas_service.put_scoped_bytes(storage_scope, bytes))
  @repository.authorize_repository(pool, actor, scope.repo, Write)
  pool.with_transaction(tx => {
    @repository.require_current_scope_tx(tx, scope)
    @queries.mark_ready(tx, id)
  })
  { id, url: url(scope.repo, id), filename, media_type, byte_size, }
}

///|
pub struct Download {
  filename : String
  media_type : String
  bytes : Bytes
}

///|
pub async fn read(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  id : String,
  cas? : @cas.Service,
) -> Download {
  @repository.authorize_repository(pool, actor, scope.repo, Read)
  guard valid_id(id) else {
    raise @domain.NotFound(message="attachment not found")
  }
  let (filename, media_type, sha256, cas_storage_scope) : (
    String,
    String,
    String,
    String?,
  ) = {
    guard @queries.download_metadata(pool, id, scope.id, actor.id)
      is Some(result) else {
      raise @domain.NotFound(message="attachment not found")
    }
    result
  }
  let bytes = match cas_storage_scope {
    Some(storage_scope) => {
      let cas_service = cas.unwrap_or_else(() => @cas.Service::new(pool, root))
      guard cas_service.read_scoped_bytes(storage_scope, sha256) is Some(data) else {
        raise @domain.NotFound(message="attachment not found")
      }
      data
    }
    None =>
      @fs.read_file(storage_path(root, id)).binary() catch {
        _ => raise @domain.NotFound(message="attachment not found")
      }
  }
  @repository.require_current_scope(pool, scope)
  @repository.authorize_repository(pool, actor, scope.repo, Read)
  { filename, media_type, bytes, }
}

///|
// Uploads are pending until referenced by a committed description or comment.
// Claim expiry before awaiting filesystem IO so linking and expiry cannot race.
// Previously linked images are retained through edits and soft deletes.
pub async fn cleanup_pending(pool : @database.Database, root : String) -> Unit {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  guard @filelock.try_acquire(open_attachment_storage_lock(root)) is Some(lock) else {
    return
  }
  defer lock.close()
  pool.with_transaction(tx => @queries.expire_unclaimed(tx))
  cleanup_attachment_garbage(pool, root)
}

///|
pub fn start_cleanup_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      cleanup_pending(pool, root) catch {
        _ => println("attachment cleanup failed; retrying later")
      }
      @async.sleep(60000)
    }
  })
}

///|
pub async fn prepare_markdown(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  markdown : String,
  cas? : @cas.Service,
) -> String {
  // Each UTF-16 code unit takes at most three UTF-8 bytes.
  guard markdown.length() <= @domain.MAX_MARKDOWN_SOURCE_BYTES / 3 ||
    (
      markdown.length() <= @domain.MAX_MARKDOWN_SOURCE_BYTES &&
      @utf8.encode(markdown).length() <= @domain.MAX_MARKDOWN_SOURCE_BYTES
    ) else {
    raise @domain.BadRequest(message="image-inclusive Markdown is too large")
  }
  let links = image_links(markdown)
  let inline_images = links.filter(image => image.url.has_prefix("data:"))
  guard inline_images.length() <= 8 else {
    raise @domain.BadRequest(
      message="at most 8 inline images are allowed per body",
    )
  }
  let decoded : Array[(ImageLink, Bytes)] = []
  let mut total_bytes = 0
  // Validate every image and the final text bound before writing any files.
  let mut final_length = markdown.length()
  for image in inline_images {
    guard image.url.find(";base64,") is Some(separator) else {
      raise @domain.BadRequest(
        message="inline images must use base64 data URIs",
      )
    }
    let declared = image.url[5:separator].to_owned()
    guard @domain.is_supported_image(declared) else {
      raise @domain.BadRequest(message="unsupported inline image type")
    }
    let bytes = @base64.decode(image.url[separator + 8:]) catch {
      @base64.InvalidChar(_) =>
        raise @domain.BadRequest(message="invalid inline image base64")
    }
    guard bytes.length() <= @domain.MAX_IMAGE_BYTES &&
      image_type(bytes) == declared else {
      raise @domain.BadRequest(message="inline image type or size is invalid")
    }
    total_bytes += bytes.length()
    guard total_bytes <= 10485760 else {
      raise @domain.BadRequest(
        message="inline images must total at most 10 MiB",
      )
    }
    final_length = final_length -
      image.url.length() +
      url(scope.repo, "".pad_start(64, '0')).length()
    decoded.push((image, bytes))
  }
  guard final_length <= 20000 else {
    raise @domain.BadRequest(
      message="Markdown must contain at most 20000 characters after image upload",
    )
  }
  let out = StringBuilder()
  let mut position = 0
  for (image, bytes) in decoded {
    let uploaded = upload(pool, root, scope, actor, "inline-image", bytes, cas?)
    out.write_string(markdown[position:image.start].to_owned())
    out.write_string(uploaded.url)
    position = image.end
  }
  out.write_string(markdown[position:].to_owned())
  out.to_string()
}
