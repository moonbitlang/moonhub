///|
async fn cas_http_json(
  port : Int32,
  http_method : @http.RequestMethod,
  path : String,
  token : String,
  body : Json?,
) -> (Int32, Json) {
  let client = @http.Client("http://127.0.0.1:\{port}")
  defer client.close()
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "Authorization": "Bearer " + token,
  }
  if body is Some(_) {
    headers["Content-Type"] = "application/json"
  }
  client.request(http_method, path, extra_headers=headers)
  if body is Some(payload) {
    client.write(payload.stringify())
  }
  let response = client.end_request()
  let raw = client.read_all().text()
  let json = @json.parse(raw) catch { _ => Json::string(raw) }
  (response.code, json)
}

///|
fn cas_strip_origin(href : String) -> String {
  match href.find("://") {
    Some(idx) => {
      let rest = href[idx + 3:].to_owned()
      match rest.find("/") {
        Some(slash) => rest[slash:].to_owned()
        None => "/"
      }
    }
    None => href
  }
}

///|
async test "org CAS API supports streaming upload, dedup, download tokens, cross-org isolation, least-privilege OAuth scopes, and GC" {
  let root = @fs.tmpdir(prefix="moonhub-org-cas-")
  defer @fs.rmdir(root, recursive=true)
  @web_testkit.with_server(app_module, repo_root=root, (port, pool, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    assert_true(@identity.create_team(pool, alice, "cas-org-a", "CAS Org A"))
    assert_true(@identity.create_team(pool, bob, "cas-org-b", "CAS Org B"))
    let alice_write = @identity.create_access_token(
      pool, alice, "cas-write", "write", 1,
    )
    let bob_write = @identity.create_access_token(
      pool, bob, "bob-write", "write", 1,
    )
    // Issue least-privilege OAuth tokens directly for Alice:
    //   1. identity-only (openid profile teams:read) -> must be denied on CAS
    //   2. cas:read only -> can read CAS, denied on write & /-/api/v1/user
    //   3. cas:read + cas:write -> can upload/download/delete CAS, still denied on /-/api/v1/user
    let id_only_tok = "mh_" + @identity.random_hex(32)
    let cas_read_tok = "mh_" + @identity.random_hex(32)
    let cas_rw_tok = "mh_" + @identity.random_hex(32)
    for
      pair in [
        (id_only_tok, "openid,profile,teams:read"),
        (cas_read_tok, "openid,profile,teams:read,cas:read"),
        (cas_rw_tok, "openid,profile,teams:read,cas:read,cas:write"),
      ] {
      let (tok, scopes) = pair
      ignore(
        pool.execute(
          "INSERT INTO access_token (user_id, name, token_hash, permission, permission_set, oauth_scopes, expires_at) VALUES ($1, 'OAuth CAS Test', $2, 'oauth', NULL, $3, to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '1 hour', 'YYYY-MM-DD HH24:MI:SS'))",
          params=[alice.id.0, @identity.hash_token(tok), scopes],
        ),
      )
    }

    let payload = b"hello moonchat attachment over moonhub unified CAS!"
    let oid = @crypto.bytes_to_hex_string(@crypto.sha256(payload))
    let size = payload.length().to_double()

    // 1. Non-member Bob is denied (403) on cas-org-a.
    assert_eq(
      cas_http_json(
        port,
        Post,
        "/-/api/v1/orgs/cas-org-a/cas/moonchat/uploads",
        bob_write,
        Some({ "oid": oid, "size": size }),
      ).0,
      403,
    )
    // 2. Identity-only and cas:read-only OAuth tokens are denied (403) on upload.
    assert_eq(
      cas_http_json(
        port,
        Post,
        "/-/api/v1/orgs/cas-org-a/cas/moonchat/uploads",
        id_only_tok,
        Some({ "oid": oid, "size": size }),
      ).0,
      403,
    )
    assert_eq(
      cas_http_json(
        port,
        Post,
        "/-/api/v1/orgs/cas-org-a/cas/moonchat/uploads",
        cas_read_tok,
        Some({ "oid": oid, "size": size }),
      ).0,
      403,
    )
    // 3. Least-privilege cas:write OAuth token CANNOT call /-/api/v1/user (zero privilege escalation).
    let (user_status, _) = cas_http_json(
      port,
      Get,
      "/-/api/v1/user",
      cas_rw_tok,
      None,
    )
    assert_true(user_status == 401 || user_status == 403)

    // 4. Least-privilege cas:write OAuth token plans upload -> PUT /-/cas/transfer/:token -> verify.
    let (plan_status, plan_json) = cas_http_json(
      port,
      Post,
      "/-/api/v1/orgs/cas-org-a/cas/moonchat/uploads",
      cas_rw_tok,
      Some({ "oid": oid, "size": size }),
    )
    assert_eq(plan_status, 200, msg=plan_json.stringify())
    guard plan_json
      is {
        "already_present": False,
        "upload": { "href": String(upload_href), .. },
        "verify": {
          "href": String(verify_href),
          "token": String(verify_tok),
          ..
        },
        ..
      } else {
      fail("unexpected upload plan: " + plan_json.stringify())
    }
    let client = @http.Client("http://127.0.0.1:\{port}")
    defer client.close()
    let put_path = cas_strip_origin(upload_href)
    client.request(Put, put_path, extra_headers={
      "Content-Type": "application/octet-stream",
    })
    client.write(payload)
    let put_resp = client.end_request()
    let put_body = client.read_all().text()
    assert_eq(put_resp.code, 200, msg=put_body)

    let (verify_status, _) = cas_http_json(
      port,
      Post,
      cas_strip_origin(verify_href),
      cas_rw_tok,
      Some({ "oid": oid, "size": size, "token": verify_tok }),
    )
    assert_eq(verify_status, 200)

    // 5. Same-org/service re-upload deduplicates instantly (already_present: true).
    let (dedup_status, dedup_json) = cas_http_json(
      port,
      Post,
      "/-/api/v1/orgs/cas-org-a/cas/moonchat/uploads",
      alice_write,
      Some({ "oid": oid, "size": size }),
    )
    assert_eq(dedup_status, 200)
    assert_true(
      dedup_json is { "already_present": True, .. },
      msg=dedup_json.stringify(),
    )

    // 6. Cross-org isolation: org-b MUST NOT deduplicate or read org-a's object.
    assert_eq(
      cas_http_json(
        port,
        Post,
        "/-/api/v1/orgs/cas-org-b/cas/moonchat/downloads",
        bob_write,
        Some({ "oid": oid }),
      ).0,
      404,
    )
    let (b_plan_status, b_plan_json) = cas_http_json(
      port,
      Post,
      "/-/api/v1/orgs/cas-org-b/cas/moonchat/uploads",
      bob_write,
      Some({ "oid": oid, "size": size }),
    )
    assert_eq(b_plan_status, 200)
    assert_true(b_plan_json is { "already_present": False, .. })

    // 7. Cross-service isolation inside the same org.
    assert_eq(
      cas_http_json(
        port,
        Post,
        "/-/api/v1/orgs/cas-org-a/cas/pages/downloads",
        alice_write,
        Some({ "oid": oid }),
      ).0,
      404,
    )

    // 8. Download via cas:read OAuth token (both /downloads + transfer token AND direct /objects/:oid).
    let (dl_plan_status, dl_plan_json) = cas_http_json(
      port,
      Post,
      "/-/api/v1/orgs/cas-org-a/cas/moonchat/downloads",
      cas_read_tok,
      Some({ "oid": oid }),
    )
    assert_eq(dl_plan_status, 200, msg=dl_plan_json.stringify())
    guard dl_plan_json is { "download": { "href": String(dl_href), .. }, .. } else {
      fail("missing download href: " + dl_plan_json.stringify())
    }
    let dl_resp = client.get(cas_strip_origin(dl_href))
    assert_eq(dl_resp.code, 200)
    assert_eq(client.read_all().binary(), payload)

    let direct_resp = client.get(
      "/-/api/v1/orgs/cas-org-a/cas/moonchat/objects/\{oid}",
      extra_headers={ "Authorization": "Bearer " + cas_read_tok },
    )
    assert_eq(direct_resp.code, 200)
    assert_eq(client.read_all().binary(), payload)

    // 9. Delete binding with cas:write and verify CAS GC reclaims the unreferenced blob.
    let (del_status, del_json) = cas_http_json(
      port,
      Delete,
      "/-/api/v1/orgs/cas-org-a/cas/moonchat/objects/\{oid}",
      cas_rw_tok,
      None,
    )
    assert_eq(del_status, 200)
    assert_true(del_json is { "deleted": True, .. })
    assert_eq(
      cas_http_json(
        port,
        Post,
        "/-/api/v1/orgs/cas-org-a/cas/moonchat/downloads",
        cas_read_tok,
        Some({ "oid": oid }),
      ).0,
      404,
    )
    let cas_service = @cas.Service::new(pool, root)
    let gc = cas_service.run_gc_once(grace_ms=0L, cleanup_delay_ms=0L)
    assert_eq(gc.swept_objects, 1)
    assert_eq(gc.deleted_blobs, 1)
  })
}
