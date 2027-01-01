///|
fn xet_transfer_command() -> @argparse.Command {
  @argparse.Command(
    "xet-transfer",
    about="Git LFS custom transfer agent for MoonHub Xet chunked CAS (stdin/stdout JSON-lines).\n\n" +
      "Configure once with:\n" +
      "  git config lfs.customtransfer.moonhub-xet.path moonhub\n" +
      "  git config lfs.customtransfer.moonhub-xet.args xet-transfer\n\n" +
      "Example: moonhub xet-transfer",
  )
}

///|
priv struct XetHttpResponse {
  status : Int32
  body : Bytes
}

///|
priv struct XetHttpTransport {
  send : async (@http.RequestMethod, String, Map[String, String], Bytes?) -> XetHttpResponse
}

///|
fn split_xet_url(
  raw_url : String,
  allow_http : Bool,
) -> (String, String) raise CliError {
  guard !raw_url.is_empty() &&
    !raw_url.contains("\r") &&
    !raw_url.contains("\n") &&
    !raw_url.contains("#") else {
    raise Invalid("invalid Xet transfer URL")
  }
  let (scheme, rest) = match raw_url.split_once("://") {
    Some((s, r)) => (s.to_owned(), r)
    None => raise Invalid("Xet transfer URL missing scheme")
  }
  guard scheme == "https" || (scheme == "http" && allow_http) else {
    raise Invalid(
      "HTTPS URL required for Xet transfer (pass --allow-http or MOONHUB_ALLOW_HTTP=1 for local dev)",
    )
  }
  let (authority, path) = match rest.split_once("/") {
    Some((a, p)) => (a.to_owned(), "/" + p.to_owned())
    None => (rest.to_owned(), "/")
  }
  guard !authority.is_empty() && !authority.contains("@") else {
    raise Invalid("invalid Xet URL authority")
  }
  let origin = "\{scheme}://\{authority}"
  ignore(validate_server(origin, allow_http))
  (origin, path)
}

///|
fn live_xet_transport(allow_http : Bool) -> XetHttpTransport {
  {
    send: async fn(verb, url, hdrs, body) {
      let (origin, path) = split_xet_url(url, allow_http)
      @async.with_timeout(
        180000,
        () => {
          let client = @http.Client(origin)
          defer client.close()
          let extra : @http.Headers = Map([])
          for k, v in hdrs {
            extra[k] = v
          }
          client.request(verb, path, extra_headers=extra)
          if body is Some(bytes) && !bytes.is_empty() {
            client.write(bytes)
          }
          let resp = client.end_request()
          let max_bytes = 84 * 1024 * 1024
          guard @client_io.read_limited(client, max_bytes) is Some(out) else {
            raise ResponseTooLarge(resp.code)
          }
          { status: resp.code, body: out, }
        },
        error=TimedOut,
      )
    },
  }
}

///|
fn xet_parse_int64(value : Json) -> Int64 raise CliError {
  match value {
    Number(n, repr~) => {
      if repr is Some(raw) &&
        !raw.contains(".") &&
        !raw.contains("e") &&
        !raw.contains("E") {
        let parsed = Some(@string.parse_int64(raw)) catch { _ => None }
        if parsed is Some(v) && v >= 0L {
          return v
        }
      }
      if n >= 0.0 && n <= 9007199254740991.0 && n.floor() == n {
        return n.to_int64()
      }
      raise Invalid("invalid integer field in Xet protocol event")
    }
    _ => raise Invalid("expected integer field in Xet protocol event")
  }
}

///|
fn extract_headers(obj : Map[String, Json]) -> Map[String, String] {
  let out : Map[String, String] = Map([])
  if obj.get("header") is Some(Object(hmap)) {
    for k, v in hmap {
      if v is String(s) {
        out[k] = s
      }
    }
  }
  out
}

///|
fn clone_headers(src : Map[String, String]) -> Map[String, String] {
  let out : Map[String, String] = Map([])
  for k, v in src {
    out[k] = v
  }
  out
}

///|
async fn xet_upload_one_xorb(
  transport : XetHttpTransport,
  xet_base : String,
  auth_headers : Map[String, String],
  xorb : @xet.BuiltXorb,
) -> Int64 {
  let plan_hdrs = clone_headers(auth_headers)
  plan_hdrs["Content-Type"] = "application/json"
  let plan_body = @utf8.encode(
    (
      { "xorb_oid": xorb.xorb_oid, "size": xorb.data.length().to_double() } :
      Json).stringify(),
  )
  let plan_resp = (transport.send)(
    @http.Post,
    "\{xet_base}/xorbs",
    plan_hdrs,
    Some(plan_body),
  )
  guard plan_resp.status >= 200 && plan_resp.status < 300 else {
    raise Invalid("Xorb upload plan failed with HTTP \{plan_resp.status}")
  }
  let plan_json = @json.parse(@utf8.decode(plan_resp.body)) catch {
    _ => raise InvalidResponse
  }
  if plan_json is { "already_present": True, .. } {
    return 0L
  }
  guard plan_json is { "upload": Object(upload_obj), .. } &&
    upload_obj.get("href") is Some(String(upload_href)) else {
    raise Invalid("missing Xorb upload href")
  }
  let put_hdrs = extract_headers(upload_obj)
  let put_resp = (transport.send)(
    @http.Put,
    upload_href,
    put_hdrs,
    Some(xorb.data),
  )
  guard put_resp.status >= 200 && put_resp.status < 300 else {
    raise Invalid("Xorb upload PUT failed with HTTP \{put_resp.status}")
  }
  // If uploaded to an external presigned S3 URL (not MoonHub's self-verifying
  // local PUT endpoint), invoke the server's Xorb verify action.
  if !upload_href.contains("/-/lfs/xet/xorbs/") &&
    plan_json is { "verify": Object(verify_obj), .. } &&
    verify_obj.get("href") is Some(String(verify_href)) {
    let verify_hdrs = extract_headers(verify_obj)
    let verify_resp = (transport.send)(
      @http.Post,
      verify_href,
      verify_hdrs,
      Some(plan_body),
    )
    guard verify_resp.status >= 200 && verify_resp.status < 300 else {
      raise Invalid("Xorb verify failed with HTTP \{verify_resp.status}")
    }
  }
  xorb.data.length().to_int64()
}

///|
async fn xet_handle_upload(
  transport : XetHttpTransport,
  oid : String,
  expected_size : Int64,
  path : String,
  xet_base : String,
  auth_headers : Map[String, String],
  write_line : async (String) -> Unit,
) -> Unit {
  guard @xet.valid_sha256_hex(oid) && expected_size >= 0L else {
    raise Invalid("invalid upload oid or size")
  }
  let chunk_hashes : Array[String] = []
  let chunk_offsets : Array[(Int64, Int32)] = []
  let file_hasher = @xet.Sha256Hasher::new()
  let mut total_bytes = 0L
  {
    let file = @fs.open(path, mode=ReadOnly)
    defer file.close()
    let cdc = @xet.FastCdcStream::new()
    while file.read_some(max_len=65536) is Some(buf) {
      file_hasher.update(buf[:])
      total_bytes += buf.length().to_int64()
      cdc.push(buf[:], (off, bytes, hash) => {
        chunk_hashes.push(hash)
        chunk_offsets.push((off, bytes.length()))
      })
    }
    cdc.finish((off, bytes, hash) => {
      chunk_hashes.push(hash)
      chunk_offsets.push((off, bytes.length()))
    })
  }
  guard total_bytes == expected_size else {
    raise Invalid("upload file size changed during chunking")
  }
  let actual_oid = file_hasher.finalize_hex()
  guard actual_oid == oid else { raise Invalid("upload file SHA-256 mismatch") }

  // Deduplicate unique chunk hashes in batches of 4096.
  let present : Map[String, Bool] = Map([])
  let unique : Array[String] = []
  let seen : Map[String, Bool] = Map([])
  for h in chunk_hashes {
    if !seen.contains(h) {
      seen[h] = true
      unique.push(h)
    }
  }
  let mut idx = 0
  while idx < unique.length() {
    let end = Int32::min(idx + 4096, unique.length())
    let batch : Array[Json] = []
    for i = idx; i < end; i = i + 1 {
      batch.push(Json::string(unique[i]))
    }
    let dedup_hdrs = clone_headers(auth_headers)
    dedup_hdrs["Content-Type"] = "application/json"
    let resp = (transport.send)(
      @http.Post,
      "\{xet_base}/dedup",
      dedup_hdrs,
      Some(@utf8.encode(({ "chunks": Json::array(batch) } : Json).stringify())),
    )
    guard resp.status >= 200 && resp.status < 300 else {
      raise Invalid("Xet dedup query failed with HTTP \{resp.status}")
    }
    guard @json.parse(@utf8.decode(resp.body))
      is { "found": Array(found_items), .. } else {
      raise InvalidResponse
    }
    for item in found_items {
      if item is { "chunk_hash": String(h), .. } {
        present[h] = true
      }
    }
    idx = end
  }

  // Pack ONLY missing chunks into <= 64 MiB Xorbs and upload them.
  let mut bytes_so_far = 0L
  let uploaded_chunks : Map[String, Bool] = Map([])
  let mut builder = @xet.XorbBuilder::new()
  {
    let file = @fs.open(path, mode=ReadOnly)
    defer file.close()
    for i = 0; i < chunk_hashes.length(); i = i + 1 {
      let h = chunk_hashes[i]
      let (off, len) = chunk_offsets[i]
      if present.contains(h) || uploaded_chunks.contains(h) {
        bytes_so_far += len.to_int64()
        continue
      }
      if !builder.can_fit(len) && !builder.is_empty() {
        let xorb = builder.build() catch {
          _ => raise Invalid("failed to build Xorb")
        }
        let sent = xet_upload_one_xorb(transport, xet_base, auth_headers, xorb)
        bytes_so_far += xorb.raw_bytes.to_int64()
        write_line(
          (
            {
              "event": "progress",
              "oid": oid,
              "bytesSoFar": bytes_so_far.to_double(),
              "bytesSinceLast": sent.to_double(),
            } : Json).stringify(),
        )
        builder = @xet.XorbBuilder::new()
      }
      let raw = file.read_exactly_at(len, position=off)
      ignore(
        builder.add_chunk(raw[:], hash_hex=h) catch {
          _ => raise Invalid("failed to pack chunk into Xorb")
        },
      )
      uploaded_chunks[h] = true
    }
  }
  if !builder.is_empty() {
    let xorb = builder.build() catch {
      _ => raise Invalid("failed to build final Xorb")
    }
    let sent = xet_upload_one_xorb(transport, xet_base, auth_headers, xorb)
    bytes_so_far += xorb.raw_bytes.to_int64()
    write_line(
      (
        {
          "event": "progress",
          "oid": oid,
          "bytesSoFar": bytes_so_far.to_double(),
          "bytesSinceLast": sent.to_double(),
        } : Json).stringify(),
    )
  }

  // Commit the File Reconstruction Shard.
  let shard_hdrs = clone_headers(auth_headers)
  shard_hdrs["Content-Type"] = "application/json"
  let shard_body = @utf8.encode(
    (
      {
        "file_oid": oid,
        "total_size": expected_size.to_double(),
        "chunks": Json::array(chunk_hashes.map(Json::string)),
      } : Json).stringify(),
  )
  let shard_resp = (transport.send)(
    @http.Post,
    "\{xet_base}/shards",
    shard_hdrs,
    Some(shard_body),
  )
  guard shard_resp.status >= 200 && shard_resp.status < 300 else {
    raise Invalid("Xet shard commit failed with HTTP \{shard_resp.status}")
  }
  write_line(({ "event": "complete", "oid": oid } : Json).stringify())
}

///|
async fn xet_handle_download(
  transport : XetHttpTransport,
  oid : String,
  expected_size : Int64,
  href : String,
  auth_headers : Map[String, String],
  download_dir : String,
  write_line : async (String) -> Unit,
) -> Unit {
  guard @xet.valid_sha256_hex(oid) && expected_size >= 0L else {
    raise Invalid("invalid download oid or size")
  }
  let rec_resp = (transport.send)(@http.Get, href, auth_headers, None)
  guard rec_resp.status >= 200 && rec_resp.status < 300 else {
    raise Invalid(
      "Xet reconstruction fetch failed with HTTP \{rec_resp.status}",
    )
  }
  let rec_json = @json.parse(@utf8.decode(rec_resp.body)) catch {
    _ => raise InvalidResponse
  }
  let final_path = "\{download_dir}/\{oid}"
  let tmp_path = "\{download_dir}/\{oid}.tmp"
  @fs.remove(tmp_path) catch {
    _ => ()
  }
  let hasher = @xet.Sha256Hasher::new()
  let mut written = 0L
  {
    let out = @fs.open(
      tmp_path,
      mode=WriteOnly,
      create_mode=CreateNew,
      permission=0o600,
    )
    defer out.close()
    if rec_json
      is { "mode": String("basic"), "download_url": String(dl_url), .. } {
      let dl_resp = (transport.send)(@http.Get, dl_url, Map([]), None)
      guard dl_resp.status >= 200 && dl_resp.status < 300 else {
        raise Invalid(
          "LFS basic fallback download failed with HTTP \{dl_resp.status}",
        )
      }
      hasher.update(dl_resp.body[:])
      out.write(dl_resp.body)
      written = dl_resp.body.length().to_int64()
      write_line(
        (
          {
            "event": "progress",
            "oid": oid,
            "bytesSoFar": written.to_double(),
            "bytesSinceLast": written.to_double(),
          } : Json).stringify(),
      )
    } else if rec_json
      is {
        "mode": String("xet"),
        "xorbs": Object(xorb_map),
        "terms": Array(raw_terms),
        ..
      } {
      for raw_term in raw_terms {
        let term : @xet.ReconstructionTerm = @json.from_json(raw_term) catch {
          _ => raise InvalidResponse
        }
        guard xorb_map.get(term.xorb_oid) is Some(Object(xobj)) &&
          xobj.get("href") is Some(String(xhref)) else {
          raise Invalid("missing Xorb download target for \{term.xorb_oid}")
        }
        let xhdrs = extract_headers(xobj)
        let end = term.byte_offset + term.byte_length - 1
        xhdrs["Range"] = "bytes=\{term.byte_offset}-\{end}"
        let range_resp = (transport.send)(@http.Get, xhref, xhdrs, None)
        guard range_resp.status == 206 || range_resp.status == 200 else {
          raise Invalid(
            "Xorb Range fetch failed with HTTP \{range_resp.status}",
          )
        }
        let slice : BytesView = if range_resp.status == 206 {
          range_resp.body[:]
        } else {
          guard term.byte_offset + term.byte_length <= range_resp.body.length() else {
            raise Invalid("Xorb response shorter than requested range")
          }
          range_resp.body[term.byte_offset:term.byte_offset + term.byte_length]
        }
        let term_chunks : Array[Bytes] = []
        @xet.decode_term_range(slice, term, raw => term_chunks.push(raw)) catch {
          _ => raise Invalid("Xorb chunk decompression or SHA-256 mismatch")
        }
        let mut term_bytes = 0L
        for chunk in term_chunks {
          hasher.update(chunk[:])
          out.write(chunk)
          term_bytes += chunk.length().to_int64()
        }
        written += term_bytes
        write_line(
          (
            {
              "event": "progress",
              "oid": oid,
              "bytesSoFar": written.to_double(),
              "bytesSinceLast": term_bytes.to_double(),
            } : Json).stringify(),
        )
      }
    } else {
      raise InvalidResponse
    }
    out.sync()
  }
  let actual_oid = hasher.finalize_hex()
  guard written == expected_size && actual_oid == oid else {
    @fs.remove(tmp_path) catch {
      _ => ()
    }
    raise Invalid("reconstructed file failed SHA-256 or size check")
  }
  @fs.rename(tmp_path, final_path, replace=true)
  write_line(
    ({ "event": "complete", "oid": oid, "path": final_path } : Json).stringify(),
  )
}

///|
async fn run_xet_transfer_session(
  transport : XetHttpTransport,
  read_line : async () -> String?,
  write_line : async (String) -> Unit,
  download_dir : String,
) -> Int32 {
  let mut initialized = false
  while read_line() is Some(raw_line) {
    let line = raw_line.trim()
    if line.is_empty() {
      continue
    }
    let event_json = @json.parse(line) catch {
      _ => {
        write_line(
          (
            {
              "error": { "code": 400, "message": "invalid JSON protocol event" },
            } : Json).stringify(),
        )
        return 1
      }
    }
    guard event_json is Object(ev) && ev.get("event") is Some(String(kind)) else {
      write_line(
        ({ "error": { "code": 400, "message": "missing event type" } } : Json).stringify(),
      )
      return 1
    }
    match kind {
      "init" => {
        initialized = true
        write_line("{}")
      }
      "terminate" => return 0
      "upload" => {
        guard initialized else {
          write_line(
            (
              {
                "error": {
                  "code": 400,
                  "message": "upload received before init",
                },
              } : Json).stringify(),
          )
          return 1
        }
        guard ev.get("oid") is Some(String(oid)) else { continue }
        try {
          guard ev.get("size") is Some(raw_size) &&
            ev.get("path") is Some(String(path)) &&
            ev.get("action") is Some(Object(action)) &&
            action.get("href") is Some(String(href)) else {
            raise Invalid("incomplete upload event payload")
          }
          let size = xet_parse_int64(raw_size)
          let base = href.trim_end(chars="/").to_owned()
          xet_handle_upload(
            transport,
            oid,
            size,
            path,
            base,
            extract_headers(action),
            write_line,
          )
        } catch {
          err =>
            write_line(
              (
                {
                  "event": "complete",
                  "oid": oid,
                  "error": { "code": 500, "message": err.to_string() },
                } : Json).stringify(),
            )
        }
      }
      "download" => {
        guard initialized else {
          write_line(
            (
              {
                "error": {
                  "code": 400,
                  "message": "download received before init",
                },
              } : Json).stringify(),
          )
          return 1
        }
        guard ev.get("oid") is Some(String(oid)) else { continue }
        try {
          guard ev.get("size") is Some(raw_size) &&
            ev.get("action") is Some(Object(action)) &&
            action.get("href") is Some(String(href)) else {
            raise Invalid("incomplete download event payload")
          }
          let size = xet_parse_int64(raw_size)
          xet_handle_download(
            transport,
            oid,
            size,
            href,
            extract_headers(action),
            download_dir,
            write_line,
          )
        } catch {
          err =>
            write_line(
              (
                {
                  "event": "complete",
                  "oid": oid,
                  "error": { "code": 500, "message": err.to_string() },
                } : Json).stringify(),
            )
        }
      }
      _ =>
        write_line(
          (
            {
              "error": {
                "code": 400,
                "message": "unsupported custom transfer event: \{kind}",
              },
            } : Json).stringify(),
        )
    }
  }
  0
}

///|
async fn run_xet_transfer(allow_http~ : Bool = false) -> Int32 {
  let effective_allow_http = allow_http ||
    @env.get_env_var("MOONHUB_ALLOW_HTTP").unwrap_or("") == "1"
  let download_dir = @fs.tmpdir(prefix="moonhub-xet-dl-")
  let transport = live_xet_transport(effective_allow_http)
  run_xet_transfer_session(
    transport,
    () => @stdio.stdin.read_until("\n"),
    line => @stdio.stdout.write(line + "\n"),
    download_dir,
  )
}
