///|
async fn lfs_http_request(
  port : Int32,
  http_method : String,
  path : String,
  body : Bytes,
  headers~ : Map[@http.CaseInsensitiveString, String] = {},
) -> (Int32, Bytes) {
  let client = @http.Client("http://127.0.0.1:\{port}")
  defer client.close()
  let resp = match http_method {
    "POST" => client.post(path, body, extra_headers=headers)
    "PUT" => client.put(path, body, extra_headers=headers)
    _ => client.get(path, extra_headers=headers)
  }
  (resp.code, client.read_all().binary())
}

///|
fn strip_local_origin(href : String, port : Int32) -> String {
  let prefix = "http://127.0.0.1:\{port}"
  match href.strip_prefix(prefix) {
    Some(rest) => rest.to_owned()
    None => href
  }
}

///|
async test "Git LFS Batch API supports upload, verify, dedup skip, download, empty files, SSH tokens, and manifests" {
  @repo_test.with_repository_test_app(git_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let priv_repo : @domain.RepoId = { owner: "bob", name: "private-lfs", }
    @repository.create_managed_repository(
      pool, root, priv_repo, "private", false,
    )
    let alice_tok = @identity.create_access_token(
      pool, alice, "lfs-rw", "read,git:write", 1,
    )
    let bob_tok = @identity.create_access_token(
      pool, bob, "lfs-bob", "read,git:write", 1,
    )
    let alice_basic = "Basic " +
      @base64.encode(@utf8.encode("alice:\{alice_tok}"))
    let bob_basic = "Basic " + @base64.encode(@utf8.encode("bob:\{bob_tok}"))

    let payload = b"moonhub-git-lfs-binary-\x00\xff-payload"
    let oid = @crypto.bytes_to_hex_string(@crypto.sha256(payload))
    let size = payload.length()
    let empty_oid = @crypto.bytes_to_hex_string(@crypto.sha256(b""))

    // 1. Anonymous upload is rejected with 401 + WWW-Authenticate.
    let upload_req : Json = {
      "operation": "upload",
      "transfers": ["basic"],
      "hash_algo": "sha256",
      "objects": [{ "oid": oid, "size": size }, { "oid": empty_oid, "size": 0 }],
    }
    let (anon_code, _) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/objects/batch",
      @utf8.encode(upload_req.stringify()),
      headers={ "Content-Type": lfs_media_type, "Accept": lfs_media_type },
    )
    assert_eq(anon_code, 401)

    // 2. Authenticated Batch upload returns upload + verify actions.
    let (batch_code, batch_raw) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/objects/batch",
      @utf8.encode(upload_req.stringify()),
      headers={
        "Authorization": alice_basic,
        "Content-Type": lfs_media_type,
        "Accept": lfs_media_type,
      },
    )
    assert_eq(batch_code, 200)
    let batch_json = @json.parse(@utf8.decode(batch_raw))
    guard batch_json
      is {
        "transfer": String("basic"),
        "objects": [
          {
            "oid": String(got_oid),
            "actions": {
              "upload": { "href": String(upload_href), .. },
              "verify": {
                "href": String(verify_href),
                "header": { "Authorization": String(verify_auth), .. },
                ..
              },
              ..
            },
            ..
          },
          {
            "oid": String(got_empty_oid),
            "actions": {
              "upload": { "href": String(empty_upload_href), .. },
              ..
            },
            ..
          },
        ],
        ..
      } else {
      fail("unexpected batch upload JSON: \{batch_json.stringify()}")
    }
    assert_eq(got_oid, oid)
    assert_eq(got_empty_oid, empty_oid)

    // 3. Corrupted upload is rejected and leaves object uncommitted.
    let (bad_put, _) = lfs_http_request(
      port,
      "PUT",
      strip_local_origin(upload_href, port),
      b"wrong-bytes-wrong-length",
    )
    assert_eq(bad_put, 422)

    // 4. Valid streaming upload + verify commits both normal and 0-byte objects.
    let (put_code, _) = lfs_http_request(
      port,
      "PUT",
      strip_local_origin(upload_href, port),
      payload,
    )
    assert_eq(put_code, 200)
    let (verify_code, _) = lfs_http_request(
      port,
      "POST",
      strip_local_origin(verify_href, port),
      @utf8.encode(({ "oid": oid, "size": size } : Json).stringify()),
      headers={ "Authorization": verify_auth, "Content-Type": lfs_media_type },
    )
    assert_eq(verify_code, 200)
    let (empty_put, _) = lfs_http_request(
      port,
      "PUT",
      strip_local_origin(empty_upload_href, port),
      b"",
    )
    assert_eq(empty_put, 200)

    // 5. Re-uploading the same object in alice/demo skips `actions` (dedup!).
    let (dedup_code, dedup_raw) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          { "operation": "upload", "objects": [{ "oid": oid, "size": size }] } :
          Json).stringify(),
      ),
      headers={ "Authorization": alice_basic, "Content-Type": lfs_media_type },
    )
    assert_eq(dedup_code, 200)
    let dedup_json = @json.parse(@utf8.decode(dedup_raw))
    guard dedup_json is { "objects": [Object(first_obj)], .. } else {
      fail("unexpected dedup JSON")
    }
    assert_false(first_obj.contains("actions"))

    // 6. Private alice/demo rejects anonymous download (401), allows authenticated download (200),
    //    and returns exact bytes.
    let missing_oid = "0".repeat(64)
    let (anon_dl_code, _) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          { "operation": "download", "objects": [{ "oid": oid, "size": size }] } :
          Json).stringify(),
      ),
      headers={ "Content-Type": lfs_media_type, "Accept": lfs_media_type },
    )
    assert_eq(anon_dl_code, 401)
    let (dl_code, dl_raw) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          {
            "operation": "download",
            "objects": [
              { "oid": oid, "size": size },
              { "oid": missing_oid, "size": 10 },
            ],
          } : Json).stringify(),
      ),
      headers={
        "Authorization": alice_basic,
        "Content-Type": lfs_media_type,
        "Accept": lfs_media_type,
      },
    )
    assert_eq(dl_code, 200)
    let dl_json = @json.parse(@utf8.decode(dl_raw))
    guard dl_json
      is {
        "objects": [
          { "actions": { "download": { "href": String(dl_href), .. }, .. }, .. },
          { "error": { "code": Number(404.0, ..), .. }, .. },
        ],
        ..
      } else {
      fail("unexpected download batch JSON: \{dl_json.stringify()}")
    }
    let (blob_code, blob_bytes) = lfs_http_request(
      port,
      "GET",
      strip_local_origin(dl_href, port),
      b"",
    )
    assert_eq(blob_code, 200)
    assert_eq(blob_bytes, payload)

    // 6b. Public repository allows anonymous download.
    let pub_repo : @domain.RepoId = { owner: "alice", name: "pub-lfs", }
    @repository.create_managed_repository(pool, root, pub_repo, "public", false)
    let pub_scope = @repository.repository_scope(pool, alice, pub_repo)
    let cas_seed = @cas.Service::new(pool, root)
    let pub_plan = cas_seed.plan_upload(pub_scope, Some(alice), {
      oid,
      size: size.to_int64(),
    })
    let pub_sent = Ref(false)
    ignore(
      cas_seed.upload_stream(pub_plan.session_token.unwrap(), () => {
        if !pub_sent.val {
          pub_sent.val = true
          Some(payload)
        } else {
          None
        }
      }),
    )
    let (pub_dl_code, pub_dl_raw) = lfs_http_request(
      port,
      "POST",
      "/alice/pub-lfs.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          { "operation": "download", "objects": [{ "oid": oid, "size": size }] } :
          Json).stringify(),
      ),
      headers={ "Content-Type": lfs_media_type, "Accept": lfs_media_type },
    )
    assert_eq(pub_dl_code, 200)
    assert_true(@utf8.decode(pub_dl_raw).contains("/-/lfs/download/"))

    // 7. Cross-private-repo isolation: bob/private-lfs must NOT skip upload or see alice/demo's blob,
    //    and private repo upload + session-token verify + SSH mhlfs_ token all work cleanly.
    let (iso_code, iso_raw) = lfs_http_request(
      port,
      "POST",
      "/bob/private-lfs.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          { "operation": "upload", "objects": [{ "oid": oid, "size": size }] } :
          Json).stringify(),
      ),
      headers={ "Authorization": bob_basic, "Content-Type": lfs_media_type },
    )
    assert_eq(iso_code, 200)
    let iso_json = @json.parse(@utf8.decode(iso_raw))
    guard iso_json
      is {
        "objects": [
          {
            "actions": {
              "upload": { "href": String(bob_upload_href), .. },
              "verify": {
                "href": String(bob_verify_href),
                "header": { "Authorization": String(bob_verify_auth), .. },
                ..
              },
              ..
            },
            ..
          },
        ],
        ..
      } else {
      fail("unexpected bob batch JSON: \{iso_json.stringify()}")
    }
    let (bob_put_code, _) = lfs_http_request(
      port,
      "PUT",
      strip_local_origin(bob_upload_href, port),
      payload,
    )
    assert_eq(bob_put_code, 200)
    let (bob_verify_code, _) = lfs_http_request(
      port,
      "POST",
      strip_local_origin(bob_verify_href, port),
      @utf8.encode(({ "oid": oid, "size": size } : Json).stringify()),
      headers={
        "Authorization": bob_verify_auth,
        "Content-Type": lfs_media_type,
      },
    )
    assert_eq(bob_verify_code, 200)
    let cas_service = @cas.Service::new(pool, root)
    let bob_scope = @repository.repository_scope(pool, bob, priv_repo)
    let (bob_ssh_dl_tok, _) = cas_service.issue_ssh_lfs_token(
      bob_scope.id,
      write=false,
      actor_id=bob.id.0,
    )
    let (bob_ssh_code, _) = lfs_http_request(
      port,
      "POST",
      "/bob/private-lfs.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          { "operation": "download", "objects": [{ "oid": oid, "size": size }] } :
          Json).stringify(),
      ),
      headers={
        "Authorization": "Bearer \{bob_ssh_dl_tok}",
        "Content-Type": lfs_media_type,
      },
    )
    assert_eq(bob_ssh_code, 200)

    // 8. SSH git-lfs-authenticate mhlfs_ token works for scoped repo + op only.
    let alice_scope = @repository.repository_scope(pool, alice, repo)
    let (ssh_dl_tok, _) = cas_service.issue_ssh_lfs_token(
      alice_scope.id,
      write=false,
      actor_id=alice.id.0,
    )
    let (ssh_dl_code, _) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          { "operation": "download", "objects": [{ "oid": oid, "size": size }] } :
          Json).stringify(),
      ),
      headers={
        "Authorization": "Bearer \{ssh_dl_tok}",
        "Content-Type": lfs_media_type,
      },
    )
    assert_eq(ssh_dl_code, 200)
    let (ssh_ul_denied, _) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/lfs/objects/batch",
      @utf8.encode(
        (
          { "operation": "upload", "objects": [{ "oid": oid, "size": size }] } :
          Json).stringify(),
      ),
      headers={
        "Authorization": "Bearer \{ssh_dl_tok}",
        "Content-Type": lfs_media_type,
      },
    )
    assert_eq(ssh_ul_denied, 401)

    // 9. Generic CAS missing + immutable DirectoryManifest HTTP endpoints.
    let (miss_code, miss_raw) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/cas/missing",
      @utf8.encode(({ "oids": [oid, missing_oid] } : Json).stringify()),
      headers={
        "Authorization": "Bearer \{alice_tok}",
        "Content-Type": "application/json",
      },
    )
    assert_eq(miss_code, 200)
    assert_eq(@json.parse(@utf8.decode(miss_raw)), { "missing": [missing_oid] })
    let (man_code, man_raw) = lfs_http_request(
      port,
      "POST",
      "/alice/demo.git/info/cas/manifests",
      @utf8.encode(
        (
          {
            "entries": [
              {
                "path": "index.html",
                "oid": oid,
                "size": size,
                "content_type": "text/html",
              },
            ],
          } : Json).stringify(),
      ),
      headers={
        "Authorization": "Bearer \{alice_tok}",
        "Content-Type": "application/json",
      },
    )
    assert_eq(man_code, 201)
    guard @json.parse(@utf8.decode(man_raw))
      is { "manifest_oid": String(manifest_oid), .. } else {
      fail("missing manifest_oid")
    }
    let (get_man_code, get_man_raw) = lfs_http_request(
      port,
      "GET",
      "/alice/demo.git/info/cas/manifests/\{manifest_oid}",
      b"",
      headers={ "Authorization": "Bearer \{alice_tok}" },
    )
    assert_eq(get_man_code, 200)
    assert_true(@utf8.decode(get_man_raw).contains("index.html"))
  })
}
