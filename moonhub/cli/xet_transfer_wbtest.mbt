///|
test "split_xet_url enforces HTTPS unless allow_http is enabled" {
  assert_eq(
    split_xet_url("https://hub.example/alice/demo.git/info/lfs/xet", false),
    ("https://hub.example", "/alice/demo.git/info/lfs/xet"),
  )
  assert_eq(
    split_xet_url("http://127.0.0.1:8080/alice/demo.git/info/lfs/xet", true),
    ("http://127.0.0.1:8080", "/alice/demo.git/info/lfs/xet"),
  )
  for
    bad in [
      "http://hub.example/xet", "https://user:pass@hub.example/xet", "https://hub.example/xet#frag",
      "https://hub.example/xet\r\nInjected: 1",
    ] {
    let failed = try {
      ignore(split_xet_url(bad, false))
      false
    } catch {
      Invalid(_) => true
      _ => false
    }
    assert_true(failed, msg=bad)
  }
}

///|
fn cli_synth_bytes(size : Int32, seed : UInt64) -> Bytes {
  let out = FixedArray::make(size, b'\x00')
  let mut s = seed
  for i = 0; i < size; i = i + 1 {
    s = s * 6364136223846793005UL + 1442695040888963407UL
    out[i] = ((s >> 33) & 0xffUL).to_byte()
  }
  Bytes::from_array(out)
}

///|
async test "moonhub xet-transfer custom transfer agent uploads deltas and reconstructs exact files" {
  let work = @fs.tmpdir(prefix="moonhub-xet-cli-test-")
  defer @fs.rmdir(work, recursive=true)
  let dl_dir = work + "/dl"
  @fs.mkdir(dl_dir, permission=0o700)

  // In-memory mock Xet server faithfully implementing the HTTP protocol.
  let xorbs : Map[String, Bytes] = Map([])
  let chunk_index : Map[String, @xet.ChunkLocation] = Map([])
  let reconstructions : Map[String, (Int64, Array[@xet.ReconstructionTerm])] = Map([],
  )
  let put_bytes_log : Array[Int32] = []

  let transport : XetHttpTransport = {
    send: (verb, url, hdrs, body) => {
      if verb == @http.Post && url.has_suffix("/dedup") {
        let parsed = @json.parse(@utf8.decode(body.unwrap()))
        guard parsed is { "chunks": Array(req_chunks), .. } else {
          return { status: 400, body: b"{}", }
        }
        let found : Array[Json] = []
        for item in req_chunks {
          if item is String(h) && chunk_index.get(h) is Some(loc) {
            found.push({
              "chunk_hash": loc.chunk_hash,
              "xorb_oid": loc.xorb_oid,
              "chunk_index": loc.chunk_index,
              "byte_offset": loc.byte_offset,
              "stored_len": loc.stored_len,
              "raw_len": loc.raw_len,
              "codec": loc.codec.to_name(),
            })
          }
        }
        return {
          status: 200,
          body: @utf8.encode(
            ({ "found": Json::array(found) } : Json).stringify(),
          ),
        }
      }
      if verb == @http.Post && url.has_suffix("/xorbs") {
        let parsed = @json.parse(@utf8.decode(body.unwrap()))
        guard parsed is { "xorb_oid": String(xoid), .. } else {
          return { status: 400, body: b"{}", }
        }
        if xorbs.contains(xoid) {
          return {
            status: 200,
            body: @utf8.encode(
              ({ "xorb_oid": xoid, "already_present": true } : Json).stringify(),
            ),
          }
        }
        return {
          status: 200,
          body: @utf8.encode(
            (
              {
                "xorb_oid": xoid,
                "already_present": false,
                "upload": {
                  "href": "https://hub.test/-/lfs/xet/xorbs/\{xoid}",
                  "header": {},
                  "expires_in": 900,
                },
              } : Json).stringify(),
          ),
        }
      }
      if verb == @http.Put && url.contains("/-/lfs/xet/xorbs/") {
        let xoid = url.split("/").collect().last().unwrap().to_owned()
        let raw = body.unwrap()
        let entries = @xet.verify_xorb(xoid, raw[:]) catch {
          _ => return { status: 422, body: b"{}", }
        }
        xorbs[xoid] = raw
        put_bytes_log.push(raw.length())
        for e in entries {
          chunk_index[e.chunk_hash] = {
            chunk_hash: e.chunk_hash,
            xorb_oid: xoid,
            chunk_index: e.chunk_index,
            byte_offset: e.byte_offset,
            stored_len: e.stored_len,
            raw_len: e.raw_len,
            codec: e.codec,
          }
        }
        return { status: 200, body: b"{\"ok\":true}", }
      }
      if verb == @http.Post && url.has_suffix("/shards") {
        let parsed = @json.parse(@utf8.decode(body.unwrap()))
        guard parsed
          is {
            "file_oid": String(foid),
            "total_size": raw_size,
            "chunks": Array(raw_chunks),
            ..
          } else {
          return { status: 400, body: b"{}", }
        }
        let total = xet_parse_int64(raw_size)
        let locs : Array[@xet.ChunkLocation] = []
        for item in raw_chunks {
          guard item is String(h) && chunk_index.get(h) is Some(loc) else {
            return { status: 422, body: b"{}", }
          }
          locs.push(loc)
        }
        let terms = @xet.coalesce_reconstruction_terms(locs)
        reconstructions[foid] = (total, terms)
        return { status: 200, body: b"{\"ok\":true}", }
      }
      if verb == @http.Get && url.contains("/reconstruction/") {
        let foid = url.split("/").collect().last().unwrap().to_owned()
        guard reconstructions.get(foid) is Some((total, terms)) else {
          return { status: 404, body: b"{}", }
        }
        let xmap : Map[String, Json] = Map([])
        for t in terms {
          xmap[t.xorb_oid] = {
            "href": "https://hub.test/-/lfs/xet/xorbs/\{t.xorb_oid}",
            "header": {},
          }
        }
        let payload : Json = {
          "mode": "xet",
          "file_oid": foid,
          "total_size": total.to_double(),
          "xorbs": Json::object(xmap),
          "terms": Json::array(terms.map(t => t.to_json_value())),
        }
        return { status: 200, body: @utf8.encode(payload.stringify()), }
      }
      if verb == @http.Get && url.contains("/-/lfs/xet/xorbs/") {
        let xoid = url.split("/").collect().last().unwrap().to_owned()
        guard xorbs.get(xoid) is Some(raw) else {
          return { status: 404, body: b"", }
        }
        if hdrs.get("Range") is Some(range_hdr) &&
          range_hdr.strip_prefix("bytes=") is Some(spec) &&
          spec.split_once("-") is Some((s, e)) {
          let start = @string.parse_int(s.to_owned())
          let end = @string.parse_int(e.to_owned())
          return { status: 206, body: raw[start:end + 1].to_owned(), }
        }
        return { status: 200, body: raw, }
      }
      { status: 404, body: b"", }
    },
  }

  // Write v1 (2 MiB) and v2 (1 KiB prepended to v1) to temp files.
  let v1 = cli_synth_bytes(2 * 1024 * 1024, 0x1020304050607080UL)
  let v1_oid = @xet.sha256_hex(v1[:])
  let v1_path = work + "/v1.bin"
  @fs.write_file(v1_path, v1)

  let prefix = cli_synth_bytes(1024, 0x9988776655443322UL)
  let v2_buf = Buffer(capacity=v1.length() + 1024)
  v2_buf.write_bytesview(prefix)
  v2_buf.write_bytesview(v1)
  let v2 = v2_buf.to_bytes()
  let v2_oid = @xet.sha256_hex(v2[:])
  let v2_path = work + "/v2.bin"
  @fs.write_file(v2_path, v2)

  // Drive upload session: init -> upload v1 -> upload v2 -> terminate.
  let upload_events : Array[String] = [
    ({ "event": "init", "operation": "upload", "remote": "origin" } : Json).stringify(),
    (
      {
        "event": "upload",
        "oid": v1_oid,
        "size": v1.length(),
        "path": v1_path,
        "action": {
          "href": "https://hub.test/alice/demo.git/info/lfs/xet",
          "header": { "Authorization": "Bearer test" },
        },
      } : Json).stringify(),
    (
      {
        "event": "upload",
        "oid": v2_oid,
        "size": v2.length(),
        "path": v2_path,
        "action": {
          "href": "https://hub.test/alice/demo.git/info/lfs/xet",
          "header": { "Authorization": "Bearer test" },
        },
      } : Json).stringify(),
    ({ "event": "terminate" } : Json).stringify(),
  ]
  let ul_idx = Ref(0)
  let ul_out : Array[String] = []
  let ul_code = run_xet_transfer_session(
    transport,
    () => {
      if ul_idx.val < upload_events.length() {
        let s = upload_events[ul_idx.val]
        ul_idx.val += 1
        Some(s)
      } else {
        None
      }
    },
    line => ul_out.push(line),
    dl_dir,
  )
  assert_eq(ul_code, 0)
  assert_eq(ul_out[0], "{}")
  assert_eq(put_bytes_log.length(), 2)
  // Second upload (v2) only sent the tiny delta Xorb (< 8% of 2 MiB)!
  assert_true(put_bytes_log[1] * 12 < v2.length())

  // Drive download session: init -> download v2 -> terminate.
  let dl_events : Array[String] = [
    ({ "event": "init", "operation": "download", "remote": "origin" } : Json).stringify(),
    (
      {
        "event": "download",
        "oid": v2_oid,
        "size": v2.length(),
        "action": {
          "href": "https://hub.test/alice/demo.git/info/lfs/xet/reconstruction/\{v2_oid}",
          "header": { "Authorization": "Bearer test" },
        },
      } : Json).stringify(),
    ({ "event": "terminate" } : Json).stringify(),
  ]
  let dl_idx = Ref(0)
  let dl_out : Array[String] = []
  let dl_code = run_xet_transfer_session(
    transport,
    () => {
      if dl_idx.val < dl_events.length() {
        let s = dl_events[dl_idx.val]
        dl_idx.val += 1
        Some(s)
      } else {
        None
      }
    },
    line => dl_out.push(line),
    dl_dir,
  )
  assert_eq(dl_code, 0)
  let last = @json.parse(dl_out[dl_out.length() - 1])
  guard last
    is {
      "event": String("complete"),
      "oid": String(got_oid),
      "path": String(got_path),
      ..
    } else {
    fail("unexpected download complete event: \{last.stringify()}")
  }
  assert_eq(got_oid, v2_oid)
  let restored = @fs.read_file(got_path).binary()
  assert_eq(restored, v2)
}
