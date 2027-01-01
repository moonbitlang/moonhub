///|
// The Git view shares the repository's object store. Keep negotiation scoped
// to its pinned commit. A previous checkout of the other authorized PR
// commit can still be present in the client's shallow boundaries.
fn check_source_request(
  packet : Bytes,
  sha : String,
  other_commit : String?,
) -> Unit raise {
  let mut offset = 0
  while offset < packet.length() {
    guard offset + 4 <= packet.length() else {
      raise @domain.BadRequest(message="invalid Git source request")
    }
    let header = @utf8.decode_lossy(packet[offset:offset + 4])
    guard header.iter().all(c => c.is_ascii_digit() || ('a' <= c && c <= 'f')) else {
      raise @domain.BadRequest(message="invalid Git source request")
    }
    let length = @string.parse_int(header, radix=16)
    if length == 0 {
      offset += 4
      continue
    }
    guard length > 4 && offset + length <= packet.length() else {
      raise @domain.BadRequest(message="invalid Git source request")
    }
    let line = @utf8.decode_lossy(packet[offset + 4:offset + length])
    let line = line.strip_suffix("\n").unwrap_or(line[:])
    guard line.iter().all(c => c.to_int() >= 32 && c.to_int() < 127) else {
      raise @domain.BadRequest(message="invalid Git source request")
    }
    let fields = line.split(" ").collect()
    let valid = match fields {
      ["want", oid, ..] => oid == sha
      ["have", oid] => oid == sha
      ["shallow", oid] => oid == sha || other_commit == Some(oid.to_owned())
      ["deepen", depth] => depth == "1"
      ["done"] => true
      _ => false
    }
    guard valid else {
      raise @domain.Forbidden(
        message="Git request is outside the authorized source snapshot",
      )
    }
    offset += length
  }
}

///|
async fn serve_source_git(
  coordinator : @runtime.Coordinator,
  root : String,
  staging : @async.Semaphore,
  reads : @async.Semaphore,
  config : TransferConfig,
  req : @moonback.Request,
  res : @moonback.Responder,
  advertisement : Bool,
) -> Unit {
  let mut started = false
  try {
    let attempt = req.params["attempt"]
    let id = @runtime.parse_attempt_id(attempt.to_owned())
    let name = req.params["repo"]
    guard name.has_suffix(".git") else {
      raise @domain.NotFound(message="Git source not found")
    }
    let repo = @domain.parse_transport_repo(
      req.params["owner"].to_owned() + "/" + name.to_owned(),
    )
    let suffix = if advertisement { "info/refs" } else { "git-upload-pack" }
    guard req.path == "/-/ci-source/\{id}/\{repo.path()}.git/\{suffix}" else {
      raise @domain.NotFound(message="Git source not found")
    }
    if advertisement {
      guard req.query().get("service") == Some("git-upload-pack") else {
        raise @domain.Forbidden(message="CI Git access is read-only")
      }
    } else {
      guard req.headers.get("Content-Type") ==
        Some("application/x-git-upload-pack-request") else {
        raise UnsupportedMediaType
      }
    }
    let token = source_git_token(req)
    let requested_commit = match
      req.headers.get_all("x-moonhub-source-commit") {
      [] => None
      [commit] if commit.length() == 40 => Some(commit.to_owned())
      _ => raise @domain.BadRequest(message="invalid source commit")
    }
    @async.with_timeout(
      180000,
      () => {
        if advertisement {
          guard reads.try_acquire() else { raise TransferCapacity }
          defer reads.release()
          coordinator.with_source_git(root, id, token, repo, requested_commit, (
            dir,
            _,
            _,
            env,
            recheck,
          ) => {
            recheck()
            @async.with_task_group(group => {
              group.spawn_bg(no_wait=true, () => {
                for ;; {
                  @async.sleep(1000)
                  recheck()
                }
              })
              git_exchange(
                UploadPack,
                dir,
                0,
                None,
                env,
                () => {
                  let writer = res.respond(headers={
                    "Cache-Control": "no-store",
                    "X-Accel-Buffering": "no",
                    "Content-Type": "application/x-git-upload-pack-advertisement",
                  })
                  started = true
                  writer
                },
                source_limit=67108864L,
              )
            })
          })
        } else {
          coordinator.with_source_git(root, id, token, repo, requested_commit, (
            dir,
            sha,
            other_commit,
            env,
            recheck,
          ) => {
            guard staging.try_acquire() else { raise TransferCapacity }
            defer staging.release()
            let scratch = @fs.tmpdir(prefix="moonhub-ci-fetch-")
            defer @async.protect_from_cancel(() => {
              @fs.rmdir(scratch, recursive=true)
            })
            let input = spool_request(
              req,
              scratch,
              UploadPack,
              chunk_timeout_ms=config.chunk_timeout_ms,
              receive_timeout_ms=config.receive_timeout_ms,
              upload_timeout_ms=config.upload_timeout_ms,
            )
            check_source_request(
              @fs.read_file(input).binary(),
              sha,
              other_commit,
            )
            guard reads.try_acquire() else { raise TransferCapacity }
            defer reads.release()
            recheck()
            @async.with_task_group(group => {
              group.spawn_bg(no_wait=true, () => {
                for ;; {
                  @async.sleep(1000)
                  recheck()
                }
              })
              git_exchange(
                UploadPack,
                dir,
                0,
                Some(input),
                env,
                () => {
                  let writer = res.respond(headers={
                    "Cache-Control": "no-store",
                    "X-Accel-Buffering": "no",
                    "Content-Type": "application/x-git-upload-pack-result",
                  })
                  started = true
                  writer
                },
                source_limit=67108864L,
              )
            })
          })
        }
      },
      error=BodyTimedOut,
    )
  } catch {
    err => {
      guard !started && !@async.is_being_cancelled() else { raise err }
      send_git_error(res, err)
    }
  }
}

///|
fn source_git_token(req : @moonback.Request) -> String raise {
  let headers = req.headers.get_all("authorization")
  guard headers.length() == 1 &&
    headers[0].length() <= 160 &&
    headers[0].split_once(" ") is Some((scheme, encoded)) &&
    scheme.to_lower() == "basic" else {
    raise @domain.Unauthorized(message="Git source credential required")
  }
  let decoded = @utf8.decode(@base64.decode(encoded)) catch {
    _ => raise @domain.Unauthorized(message="invalid Git source credential")
  }
  guard decoded.strip_prefix("x-access-token:") is Some(token) else {
    raise @domain.Unauthorized(message="invalid Git source credential")
  }
  token.to_owned()
}
