///|
fn synth_xet_bytes(size : Int32, seed : UInt64) -> Bytes {
  let out = FixedArray::make(size, b'\x00')
  let mut s = seed
  for i = 0; i < size; i = i + 1 {
    s = s * 6364136223846793005UL + 1442695040888963407UL
    out[i] = ((s >> 33) & 0xffUL).to_byte()
  }
  Bytes::from_array(out)
}

///|
async fn xet_upload_file_over_http(
  port : Int32,
  repo_prefix : String,
  auth_header : String,
  data : Bytes,
) -> (String, Int32) {
  let file_oid = @xet.sha256_hex(data[:])
  let chunks = @xet.fastcdc_chunk_bytes(data[:])
  let all_hashes = chunks.map(c => c.hash)
  let (dedup_code, dedup_raw) = lfs_http_request(
    port,
    "POST",
    "\{repo_prefix}/info/lfs/xet/dedup",
    @utf8.encode(
      ({ "chunks": Json::array(all_hashes.map(Json::string)) } : Json).stringify(),
    ),
    headers={ "Authorization": auth_header, "Content-Type": "application/json" },
  )
  assert_eq(dedup_code, 200)
  let present : Map[String, Bool] = Map([])
  guard @json.parse(@utf8.decode(dedup_raw))
    is { "found": Array(found_list), .. } else {
    fail("unexpected dedup response")
  }
  for item in found_list {
    if item is { "chunk_hash": String(h), .. } {
      present[h] = true
    }
  }
  let mut uploaded_xorb_bytes = 0
  let builder = @xet.XorbBuilder::new()
  for c in chunks {
    if !present.contains(c.hash) && !builder.contains(c.hash) {
      ignore(
        builder.add_chunk(data[c.offset:c.offset + c.length], hash_hex=c.hash),
      )
    }
  }
  if !builder.is_empty() {
    let xorb = builder.build()
    uploaded_xorb_bytes += xorb.data.length()
    let (plan_code, plan_raw) = lfs_http_request(
      port,
      "POST",
      "\{repo_prefix}/info/lfs/xet/xorbs",
      @utf8.encode(
        ({ "xorb_oid": xorb.xorb_oid, "size": xorb.data.length() } : Json).stringify(),
      ),
      headers={
        "Authorization": auth_header,
        "Content-Type": "application/json",
      },
    )
    assert_eq(plan_code, 200)
    guard @json.parse(@utf8.decode(plan_raw))
      is {
        "already_present": False,
        "upload": { "href": String(upload_href), .. },
        ..
      } else {
      fail("unexpected xorb upload plan")
    }
    let (put_code, _) = lfs_http_request(
      port,
      "PUT",
      strip_local_origin(upload_href, port),
      xorb.data,
      headers={ "Content-Type": "application/octet-stream" },
    )
    assert_eq(put_code, 200)
  }
  let (shard_code, _) = lfs_http_request(
    port,
    "POST",
    "\{repo_prefix}/info/lfs/xet/shards",
    @utf8.encode(
      (
        {
          "file_oid": file_oid,
          "total_size": data.length(),
          "chunks": Json::array(all_hashes.map(Json::string)),
        } : Json).stringify(),
    ),
    headers={ "Authorization": auth_header, "Content-Type": "application/json" },
  )
  assert_eq(shard_code, 200)
  (file_oid, uploaded_xorb_bytes)
}

///|
async test "Xet HTTP protocol achieves delta dedup, Range reconstruction, basic fallback, and repo isolation" {
  @repo_test.with_repository_test_app(git_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let bob_repo : @domain.RepoId = { owner: "bob", name: "private-xet", }
    @repository.create_managed_repository(
      pool, root, bob_repo, "private", false,
    )
    let alice_tok = @identity.create_access_token(
      pool, alice, "xet-alice", "read,git:write", 1,
    )
    let bob_tok = @identity.create_access_token(
      pool, bob, "xet-bob", "read,git:write", 1,
    )
    let alice_auth = "Bearer \{alice_tok}"
    let bob_auth = "Bearer \{bob_tok}"

    // 1. Upload a 2 MiB binary file via Xet after negotiating Batch transfer=moonhub-xet.
    let v1 = synth_xet_bytes(2 * 1024 * 1024, 0xabcdef0123456789UL)
    let v1_oid = @xet.sha256_hex(v1[:])
    let (batch_code, batch_raw) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          {
            "operation": "upload",
            "transfers": ["moonhub-xet", "basic"],
            "objects": [{ "oid": v1_oid, "size": v1.length() }],
          } : Json).stringify(),
      ),
      headers={ "Authorization": alice_auth, "Content-Type": lfs_media_type },
    )
    assert_eq(batch_code, 200)
    assert_true(
      @json.parse(@utf8.decode(batch_raw))
      is { "transfer": String("moonhub-xet"), .. },
    )

    let (got_v1_oid, v1_uploaded) = xet_upload_file_over_http(
      port, "/alice/demo.git", alice_auth, v1,
    )
    assert_eq(got_v1_oid, v1_oid)
    assert_true(v1_uploaded >= v1.length())

    // 2. Insert 1 KiB at byte 0 -> v2 uploads < 8% bytes on a 2 MiB file (only ~1-2 chunks!).
    let prefix = synth_xet_bytes(1024, 0x4242424242424242UL)
    let v2_buf = Buffer(capacity=v1.length() + 1024)
    v2_buf.write_bytesview(prefix)
    v2_buf.write_bytesview(v1)
    let v2 = v2_buf.to_bytes()
    let (v2_oid, v2_uploaded) = xet_upload_file_over_http(
      port, "/alice/demo.git", alice_auth, v2,
    )
    assert_true(v2_uploaded * 12 < v2.length())

    // 3. Reconstruct v2 using Xet Range requests (HTTP 206 Partial Content).
    let (rec_code, rec_raw) = lfs_http_request(
      port,
      "GET",
      "/alice/demo.git/info/lfs/xet/reconstruction/\{v2_oid}",
      b"",
      headers={ "Authorization": alice_auth },
    )
    assert_eq(rec_code, 200)
    guard @json.parse(@utf8.decode(rec_raw))
      is {
        "mode": String("xet"),
        "xorbs": Object(xorb_map),
        "terms": Array(raw_terms),
        ..
      } else {
      fail("unexpected reconstruction response")
    }
    let recon_buf = Buffer(capacity=v2.length())
    for raw_term in raw_terms {
      let term : @xet.ReconstructionTerm = @json.from_json(raw_term)
      guard xorb_map.get(term.xorb_oid) is Some({ "href": String(xhref), .. }) else {
        fail("missing xorb download href")
      }
      let end = term.byte_offset + term.byte_length - 1
      let (r_code, r_bytes) = lfs_http_request(
        port,
        "GET",
        strip_local_origin(xhref, port),
        b"",
        headers={ "Range": "bytes=\{term.byte_offset}-\{end}" },
      )
      assert_eq(r_code, 206)
      @xet.decode_term_range(r_bytes[:], term, chunk => {
        recon_buf.write_bytesview(chunk)
      })
    }
    assert_eq(recon_buf.to_bytes(), v2)

    // 4. Legacy standard git-lfs client requesting ONLY `["basic"]` transparently downloads v2!
    let (basic_code, basic_raw) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          {
            "operation": "download",
            "transfers": ["basic"],
            "objects": [{ "oid": v2_oid, "size": v2.length() }],
          } : Json).stringify(),
      ),
      headers={ "Authorization": alice_auth, "Content-Type": lfs_media_type },
    )
    assert_eq(basic_code, 200)
    guard @json.parse(@utf8.decode(basic_raw))
      is {
        "transfer": String("basic"),
        "objects": [
          {
            "actions": { "download": { "href": String(basic_dl_href), .. }, .. },
            ..
          },
        ],
        ..
      } else {
      fail("unexpected basic fallback batch response")
    }
    let (dl_code, dl_bytes) = lfs_http_request(
      port,
      "GET",
      strip_local_origin(basic_dl_href, port),
      b"",
    )
    assert_eq(dl_code, 200)
    assert_eq(dl_bytes, v2)

    // 5. Cross-private-repo isolation: bob/private-xet sees ZERO of alice's chunks!
    let sample_chunks = @xet.fastcdc_chunk_bytes(v1[:]).map(c => c.hash)
    let (iso_code, iso_raw) = lfs_http_request(
      port,
      "POST",
      "/bob/private-xet.git/info/lfs/xet/dedup",
      @utf8.encode(
        ({ "chunks": Json::array(sample_chunks.map(Json::string)) } : Json).stringify(),
      ),
      headers={ "Authorization": bob_auth, "Content-Type": "application/json" },
    )
    assert_eq(iso_code, 200)
    assert_eq(@json.parse(@utf8.decode(iso_raw)), { "found": [] })

    // 6. Corrupt Xorb upload is rejected with 422 and never indexed.
    let bad_oid = @xet.sha256_hex(b"not-a-valid-xorb")
    let (bad_plan_code, bad_plan_raw) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/xet/xorbs",
      @utf8.encode(({ "xorb_oid": bad_oid, "size": 16 } : Json).stringify()),
      headers={
        "Authorization": alice_auth,
        "Content-Type": "application/json",
      },
    )
    assert_eq(bad_plan_code, 200)
    guard @json.parse(@utf8.decode(bad_plan_raw))
      is { "upload": { "href": String(bad_href), .. }, .. } else {
      fail("missing bad xorb upload href")
    }
    let (bad_put_code, _) = lfs_http_request(
      port,
      "PUT",
      strip_local_origin(bad_href, port),
      b"not-a-valid-xorb",
    )
    assert_eq(bad_put_code, 422)
  })
}
