///|
fn parse_xet_dedup_request(raw : Json) -> Array[String] raise {
  guard raw is Object(map) && map.get("chunks") is Some(Array(items)) else {
    raise @domain.BadRequest(message="invalid Xet dedup request")
  }
  let out : Array[String] = []
  for item in items {
    guard item is String(h) else {
      raise @domain.BadRequest(message="invalid chunk hash entry")
    }
    out.push(h)
  }
  out
}

///|
fn parse_xet_xorb_request(raw : Json) -> (String, Int64) raise {
  guard raw is Object(map) &&
    map.get("xorb_oid") is Some(String(oid)) &&
    map.get("size") is Some(raw_size) else {
    raise @domain.BadRequest(message="invalid Xet Xorb request")
  }
  (oid, parse_json_int64(raw_size))
}

///|
fn parse_xet_shard_request(raw : Json) -> (String, Int64, Array[String]) raise {
  guard raw is Object(map) &&
    map.get("file_oid") is Some(String(file_oid)) &&
    map.get("total_size") is Some(raw_size) &&
    map.get("chunks") is Some(Array(raw_chunks)) else {
    raise @domain.BadRequest(message="invalid Xet shard commit request")
  }
  let chunks : Array[String] = []
  for item in raw_chunks {
    guard item is String(h) else {
      raise @domain.BadRequest(message="invalid chunk hash in shard")
    }
    chunks.push(h)
  }
  (file_oid, parse_json_int64(raw_size), chunks)
}

///|
fn parse_byte_range_header(header : StringView) -> (Int64, Int64)? {
  guard header.has_prefix("bytes=") else { return None }
  let spec = header[6:].trim()
  guard spec.split_once("-") is Some((start_s, end_s)) &&
    !start_s.is_empty() &&
    !end_s.is_empty() else {
    return None
  }
  let start = Some(@string.parse_int64(start_s.to_owned())) catch { _ => None }
  let end = Some(@string.parse_int64(end_s.to_owned())) catch { _ => None }
  match (start, end) {
    (Some(s), Some(e)) if s >= 0L && e >= s => Some((s, e))
    _ => None
  }
}

///|
fn install_xet_routes(
  ctx : @moonback.ModuleContext,
  pool : @database.Database,
  cas_service : @cas.Service,
  configured_origin : String?,
  reads : @async.Semaphore,
  writes : @async.Semaphore,
) -> Unit raise {
  // 1. Scope-isolated chunk dedup query: POST /:owner/:repo/info/lfs/xet/dedup
  ctx.post("/:owner/:repo/info/lfs/xet/dedup", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let auth = parse_lfs_auth(req)
      let (_, scope) = authorize_lfs(pool, cas_service, repo, auth, write=true)
      let raw = read_json_body(req, 1048576)
      let chunks = parse_xet_dedup_request(raw)
      let found = cas_service.xet_dedup(scope, chunks)
      let items : Array[Json] = found.map(loc => {
        (
          {
            "chunk_hash": loc.chunk_hash,
            "xorb_oid": loc.xorb_oid,
            "chunk_index": loc.chunk_index,
            "byte_offset": loc.byte_offset,
            "stored_len": loc.stored_len,
            "raw_len": loc.raw_len,
            "codec": loc.codec.to_name(),
          } : Json)
      })
      send_lfs_json(
        res,
        200,
        { "found": Json::array(items) },
        media_type="application/json",
      )
    } catch {
      err => send_lfs_error(res, err, media_type="application/json")
    }
  })

  // 2. Plan immutable Xorb upload: POST /:owner/:repo/info/lfs/xet/xorbs
  ctx.post("/:owner/:repo/info/lfs/xet/xorbs", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let auth = parse_lfs_auth(req)
      let (actor, scope) = authorize_lfs(
        pool,
        cas_service,
        repo,
        auth,
        write=true,
      )
      let raw = read_json_body(req, 65536)
      let (xorb_oid, size) = parse_xet_xorb_request(raw)
      let plan = cas_service.xet_plan_xorb_upload(scope, actor, xorb_oid, size)
      if plan.already_present {
        send_lfs_json(
          res,
          200,
          {
            "xorb_oid": plan.xorb_oid,
            "size": plan.size.to_double(),
            "already_present": true,
          },
          media_type="application/json",
        )
        return
      }
      let origin = request_lfs_origin(req, configured_origin)
      let repo_lfs_base = "\{origin}/\{scope.repo.path()}.git/info/lfs"
      let tok = plan.session_token.unwrap()
      let upload : Json = match plan.presigned_put {
        Some(pre) => {
          let hdrs : Map[String, Json] = Map([])
          for k, v in pre.headers {
            hdrs[k] = Json::string(v)
          }
          {
            "href": pre.url,
            "header": Json::object(hdrs),
            "expires_in": pre.expires_in,
          }
        }
        None =>
          {
            "href": "\{origin}/-/lfs/xet/xorbs/\{tok}",
            "header": { "Content-Type": "application/octet-stream" },
            "expires_in": plan.expires_in,
          }
      }
      let verify : Json = {
        "href": "\{repo_lfs_base}/xet/xorbs/verify",
        "header": {
          "Authorization": "Bearer \{tok}",
          "Content-Type": "application/json",
        },
        "expires_in": plan.expires_in,
      }
      send_lfs_json(
        res,
        200,
        {
          "xorb_oid": plan.xorb_oid,
          "size": plan.size.to_double(),
          "already_present": false,
          "upload": upload,
          "verify": verify,
        },
        media_type="application/json",
      )
    } catch {
      err => send_lfs_error(res, err, media_type="application/json")
    }
  })

  // 3. Stream verified Xorb upload (local FS): PUT /-/lfs/xet/xorbs/:token
  ctx.add_route(@http.Put, "/-/lfs/xet/xorbs/:token", async fn(req, res) {
    try {
      guard writes.try_acquire() else { raise TransferCapacity }
      defer writes.release()
      let token = req.params["token"].to_owned()
      let reader = req.body.reader(no_buffer=true)
      let meta = cas_service.xet_upload_xorb_stream(token, async fn() {
        @async.with_timeout(
          60000,
          () => reader.read_some(max_len=65536),
          error=BodyTimedOut,
        )
      })
      send_lfs_json(
        res,
        200,
        {
          "xorb_oid": meta.xorb_oid,
          "byte_size": meta.byte_size.to_double(),
          "raw_bytes": meta.raw_bytes.to_double(),
          "chunk_count": meta.chunk_count,
        },
        media_type="application/json",
      )
    } catch {
      err => send_lfs_error(res, err, media_type="application/json")
    }
  })

  // 4. Verify S3 presigned Xorb upload: POST /:owner/:repo/info/lfs/xet/xorbs/verify
  ctx.post("/:owner/:repo/info/lfs/xet/xorbs/verify", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let raw = read_json_body(req, 65536)
      let (xorb_oid, size) = parse_xet_xorb_request(raw)
      guard req.headers.get("Authorization") is Some(h) &&
        h.has_prefix("Bearer mhxorb_") else {
        raise @domain.Unauthorized(message="missing Xorb session token")
      }
      let tok = h[7:].trim().to_owned()
      let meta = cas_service.xet_verify_xorb_by_session(
        repo, xorb_oid, size, tok,
      )
      send_lfs_json(
        res,
        200,
        {
          "xorb_oid": meta.xorb_oid,
          "byte_size": meta.byte_size.to_double(),
          "raw_bytes": meta.raw_bytes.to_double(),
          "chunk_count": meta.chunk_count,
        },
        media_type="application/json",
      )
    } catch {
      err => send_lfs_error(res, err, media_type="application/json")
    }
  })

  // 5. Commit File Reconstruction Shard: POST /:owner/:repo/info/lfs/xet/shards
  ctx.post("/:owner/:repo/info/lfs/xet/shards", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let auth = parse_lfs_auth(req)
      let (actor, scope) = authorize_lfs(
        pool,
        cas_service,
        repo,
        auth,
        write=true,
      )
      let raw = read_json_body(req, 16777216)
      let (file_oid, total_size, chunks) = parse_xet_shard_request(raw)
      let terms = cas_service.xet_commit_shard(
        scope, actor, file_oid, total_size, chunks,
      )
      send_lfs_json(
        res,
        200,
        {
          "file_oid": file_oid,
          "total_size": total_size.to_double(),
          "term_count": terms.length(),
        },
        media_type="application/json",
      )
    } catch {
      err => send_lfs_error(res, err, media_type="application/json")
    }
  })

  // 6. Get File Reconstruction plan: GET /:owner/:repo/info/lfs/xet/reconstruction/:oid
  ctx.get("/:owner/:repo/info/lfs/xet/reconstruction/:oid", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let auth = parse_lfs_auth(req)
      let (actor, scope) = authorize_lfs(
        pool,
        cas_service,
        repo,
        auth,
        write=false,
      )
      let file_oid = req.params["oid"].to_owned()
      let origin = request_lfs_origin(req, configured_origin)
      match cas_service.xet_get_reconstruction(scope, file_oid) {
        Some(plan) => {
          let xorbs_json : Map[String, Json] = Map([])
          for xid, target in plan.xorbs {
            let entry : Json = match target.presigned_get {
              Some(pre) => {
                let hdrs : Map[String, Json] = Map([])
                for k, v in pre.headers {
                  hdrs[k] = Json::string(v)
                }
                {
                  "href": pre.url,
                  "header": Json::object(hdrs),
                  "byte_size": target.byte_size.to_double(),
                  "expires_in": pre.expires_in,
                }
              }
              None => {
                let tok = target.download_token.unwrap()
                {
                  "href": "\{origin}/-/lfs/xet/xorbs/\{tok}",
                  "header": {},
                  "byte_size": target.byte_size.to_double(),
                  "expires_in": target.expires_in,
                }
              }
            }
            xorbs_json[xid] = entry
          }
          send_lfs_json(
            res,
            200,
            {
              "mode": "xet",
              "file_oid": plan.file_oid,
              "total_size": plan.total_size.to_double(),
              "xorbs": Json::object(xorbs_json),
              "terms": Json::array(plan.terms.map(t => t.to_json_value())),
            },
            media_type="application/json",
          )
        }
        None =>
          // Fallback for L1 whole-blob objects requested through a mixed Xet download batch.
          match cas_service.plan_download(scope, file_oid) {
            None =>
              send_lfs_json(
                res,
                404,
                { "message": "Object does not exist" },
                media_type="application/json",
              )
            Some(basic_plan) => {
              let download_url = match basic_plan.presigned_get {
                Some(pre) => pre.url
                None => {
                  let (dl_tok, _) = cas_service.issue_download_token(
                    scope.id,
                    basic_plan.oid,
                    actor_id?=actor.map(u => u.id.0),
                  )
                  "\{origin}/-/lfs/download/\{dl_tok}"
                }
              }
              send_lfs_json(
                res,
                200,
                {
                  "mode": "basic",
                  "file_oid": basic_plan.oid,
                  "total_size": basic_plan.size.to_double(),
                  "download_url": download_url,
                },
                media_type="application/json",
              )
            }
          }
      }
    } catch {
      err => send_lfs_error(res, err, media_type="application/json")
    }
  })

  // 7. Byte-range Xorb download (local FS): GET /-/lfs/xet/xorbs/:token
  ctx.get("/-/lfs/xet/xorbs/:token", async fn(req, res) {
    let mut started = false
    try {
      guard reads.try_acquire() else { raise TransferCapacity }
      defer reads.release()
      let token = req.params["token"].to_owned()
      let parsed_range : (Int64, Int64)? = match req.headers.get("Range") {
        Some(hdr) =>
          match parse_byte_range_header(hdr) {
            Some(r) => Some(r)
            None => raise @domain.BadRequest(message="invalid Range header")
          }
        None => None
      }
      let (total_size, start, bytes) = cas_service.xet_read_xorb_range(
        token, parsed_range,
      )
      let status : Int32 = if parsed_range is Some(_) { 206 } else { 200 }
      let headers : Map[String, String] = {
        "Cache-Control": "no-store",
        "Accept-Ranges": "bytes",
        "Content-Type": "application/octet-stream",
        "Content-Length": bytes.length().to_string(),
      }
      if parsed_range is Some(_) {
        let end = start + bytes.length().to_int64() - 1L
        headers["Content-Range"] = "bytes \{start}-\{end}/\{total_size}"
      }
      let writer = res.respond(status~, headers~)
      started = true
      writer.write(bytes)
      writer.flush()
    } catch {
      err =>
        if !started {
          send_lfs_error(res, err, media_type="application/json")
        }
    }
  })
}
