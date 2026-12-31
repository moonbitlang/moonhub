///|
fn cas_test_bytes_stream(chunks : Array[Bytes]) -> async () -> Bytes? {
  let index = Ref(0)
  () => {
    if index.val < chunks.length() {
      let chunk = chunks[index.val]
      index.val += 1
      Some(chunk)
    } else {
      None
    }
  }
}

///|
async fn cas_test_read_all(
  service : Service,
  repository_id : @ids.RepositoryId,
  oid : String,
) -> Bytes? {
  let out : Array[Byte] = []
  let found = service.with_object_reader(repository_id, oid, (size, reader) => {
    let mut read = 0L
    while reader.read() is Some(chunk) {
      read += chunk.length().to_int64()
      out.append(chunk.to_array())
    }
    assert_eq(read, size)
  })
  if found {
    Some(Bytes::from_array(out))
  } else {
    None
  }
}

///|
async test "CAS L1 supports streaming upload, empty objects, same-repo dedup, and quota limits" {
  @db_test.with_ssh_test_db(pool => {
    let root = @fs.tmpdir(prefix="moonhub-cas-test-")
    defer @fs.rmdir(root, recursive=true)
    let now = Ref(1_700_000_000_000L)
    let service = Service::new(pool, root, repo_quota_bytes=64L, clock=() => {
      now.val
    })
    let alice = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)

    // 1. 0-byte empty object.
    let empty_oid = @crypto.bytes_to_hex_string(@crypto.sha256(b""))
    let empty_plan = service.plan_upload(scope, Some(alice), {
      oid: empty_oid,
      size: 0L,
    })
    assert_false(empty_plan.already_present)
    let empty_tok = empty_plan.session_token.unwrap()
    let uploaded_empty = service.upload_stream(
      empty_tok,
      cas_test_bytes_stream([]),
    )
    assert_eq(uploaded_empty, { oid: empty_oid, size: 0L, })
    service.verify_upload(scope, { oid: empty_oid, size: 0L, })
    assert_eq(cas_test_read_all(service, scope.id, empty_oid), Some(b""))

    // 2. Normal multi-chunk streaming upload + download.
    let body = b"moonhub-cas-payload-v1"
    let oid = @crypto.bytes_to_hex_string(@crypto.sha256(body))
    let plan = service.plan_upload(scope, Some(alice), {
      oid,
      size: body.length().to_int64(),
    })
    assert_false(plan.already_present)
    let tok = plan.session_token.unwrap()
    ignore(
      service.upload_stream(
        tok,
        cas_test_bytes_stream([b"moonhub-", b"cas-payload-", b"v1"]),
      ),
    )
    assert_eq(cas_test_read_all(service, scope.id, oid), Some(body))
    assert_true(service.plan_download(scope, oid) is Some(_))

    // 3. Same-repo deduplication skips upload.
    let dedup = service.plan_upload(scope, Some(alice), {
      oid,
      size: body.length().to_int64(),
    })
    assert_true(dedup.already_present)
    assert_eq(dedup.session_token, None)

    // 4. Quota limit rejects oversized upload.
    let big_oid = "a".repeat(64)
    try
      ignore(
        service.plan_upload(scope, Some(alice), { oid: big_oid, size: 50L, }),
      )
    catch {
      @domain.BadRequest(message~) => assert_true(message.contains("quota"))
      err => raise err
    } noraise {
      _ => fail("expected repository quota rejection")
    }
  })
}

///|
async test "CAS L1 isolates private repositories against dedup side-channels and cross-repo deletion" {
  @db_test.with_ssh_test_db(pool => {
    let root = @fs.tmpdir(prefix="moonhub-cas-iso-")
    defer @fs.rmdir(root, recursive=true)
    let now = Ref(1_700_000_000_000L)
    let service = Service::new(pool, root, clock=() => now.val)
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo_a : @domain.RepoId = { owner: "alice", name: "secret-a", }
    let repo_b : @domain.RepoId = { owner: "bob", name: "secret-b", }
    @repository.create_managed_repository(pool, root, repo_a, "private", false)
    @repository.create_managed_repository(pool, root, repo_b, "private", false)
    let scope_a = @repository.repository_scope(pool, alice, repo_a)
    let scope_b = @repository.repository_scope(pool, bob, repo_b)

    let secret = b"confidential-model-weights-chunk"
    let oid = @crypto.bytes_to_hex_string(@crypto.sha256(secret))

    // Repo A uploads the object.
    let plan_a = service.plan_upload(scope_a, Some(alice), {
      oid,
      size: secret.length().to_int64(),
    })
    assert_false(plan_a.already_present)
    ignore(
      service.upload_stream(
        plan_a.session_token.unwrap(),
        cas_test_bytes_stream([secret]),
      ),
    )

    // Repo B must NOT observe repo A's upload via dedup skip or download.
    assert_eq(service.plan_download(scope_b, oid), None)
    assert_eq(cas_test_read_all(service, scope_b.id, oid), None)
    assert_eq(service.missing_oids(scope_b, [oid]), [oid])
    let plan_b = service.plan_upload(scope_b, Some(bob), {
      oid,
      size: secret.length().to_int64(),
    })
    assert_false(plan_b.already_present)
    ignore(
      service.upload_stream(
        plan_b.session_token.unwrap(),
        cas_test_bytes_stream([secret]),
      ),
    )
    assert_eq(cas_test_read_all(service, scope_b.id, oid), Some(secret))

    // Delete repo A (cascades repo_lfs_object for A) and run GC past grace period:
    // repo A's blob is swept and removed, while repo B's blob remains intact.
    @repository.delete_repository(
      pool,
      root,
      alice,
      repo_a,
      scope_a.id.0,
      repo_a.path(),
    )
    now.val += default_gc_grace_ms + 1000L
    let gc = service.run_gc_once()
    assert_eq(gc.swept_objects, 1)
    assert_eq(gc.deleted_blobs, 1)
    assert_eq(cas_test_read_all(service, scope_b.id, oid), Some(secret))
  })
}

///|
async test "CAS L1 rejects corrupted uploads, supports verify_upload, manifests, and lease-safe GC" {
  @db_test.with_ssh_test_db(pool => {
    let root = @fs.tmpdir(prefix="moonhub-cas-verify-")
    defer @fs.rmdir(root, recursive=true)
    let now = Ref(1_700_000_000_000L)
    let service = Service::new(pool, root, clock=() => now.val)
    let alice = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)

    // 1. Corrupted streaming upload is rejected and never committed.
    let good_bytes = b"expected-good-content"
    let good_oid = @crypto.bytes_to_hex_string(@crypto.sha256(good_bytes))
    let bad_plan = service.plan_upload(scope, Some(alice), {
      oid: good_oid,
      size: good_bytes.length().to_int64(),
    })
    try
      ignore(
        service.upload_stream(
          bad_plan.session_token.unwrap(),
          cas_test_bytes_stream([b"tampered-evil-content"]),
        ),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted corrupted bytes in upload_stream")
    }
    assert_eq(service.plan_download(scope, good_oid), None)

    // 2. Out-of-band direct upload (like S3 presigned PUT) verified via verify_upload.
    let storage_scope = repo_storage_scope(scope.id)
    let store = @storage.filesystem(root + "/.cas-objects")
    store.put(storage_scope + "/" + good_oid, good_bytes)
    service.verify_upload(
      scope,
      { oid: good_oid, size: good_bytes.length().to_int64(), },
      token=bad_plan.session_token.unwrap(),
    )
    assert_eq(cas_test_read_all(service, scope.id, good_oid), Some(good_bytes))

    // 3. Missing OID check & immutable Directory Manifest round-trip.
    let missing_oid = "b".repeat(64)
    assert_eq(service.missing_oids(scope, [good_oid, missing_oid]), [
      missing_oid,
    ])
    try
      ignore(
        service.put_manifest(scope, [
          {
            path: "../escape.html",
            oid: good_oid,
            size: good_bytes.length().to_int64(),
            content_type: "text/html",
          },
        ]),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted traversal manifest path")
    }
    try
      ignore(
        service.put_manifest(scope, [
          {
            path: "missing.bin",
            oid: missing_oid,
            size: 10L,
            content_type: "application/octet-stream",
          },
        ]),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted manifest with uncommitted object")
    }
    let stored = service.put_manifest(scope, [
      {
        path: "assets/index.html",
        oid: good_oid,
        size: good_bytes.length().to_int64(),
        content_type: "text/html; charset=utf-8",
      },
    ])
    assert_eq(stored.entry_count, 1L)
    assert_eq(stored.total_bytes, good_bytes.length().to_int64())
    assert_eq(service.get_manifest(scope, stored.manifest_oid), Some(stored))

    // 4. Expired incomplete upload sessions are swept by GC cleanly.
    let abandoned_oid = "c".repeat(64)
    ignore(
      service.plan_upload(scope, Some(alice), { oid: abandoned_oid, size: 12L, }),
    )
    let before_exp = service.run_gc_once()
    assert_eq(before_exp.expired_sessions, 0)
    now.val += default_session_ttl_ms + 1000L
    let after_exp = service.run_gc_once()
    assert_eq(after_exp.expired_sessions, 1)

    // 5. Short-lived SSH auth & download tokens enforce repo/op scope and TTL.
    let (ssh_ro, ttl) = service.issue_ssh_lfs_token(
      scope.id,
      write=false,
      actor_id=alice.id.0,
    )
    assert_eq(ttl, 900)
    assert_true(
      service.verify_ssh_lfs_token(ssh_ro, scope.id, write=false) is Some(_),
    )
    assert_eq(service.verify_ssh_lfs_token(ssh_ro, scope.id, write=true), None)
    assert_eq(
      service.verify_ssh_lfs_token(ssh_ro, @ids.Id::new(99999L), write=false),
      None,
    )
    let (dl_tok, _) = service.issue_download_token(
      scope.id,
      good_oid,
      actor_id=alice.id.0,
    )
    assert_eq(
      service.verify_download_token(dl_tok),
      Some({
        repository_id: scope.id,
        oid: good_oid,
        actor_id: Some(alice.id.0),
      }),
    )
    now.val += default_session_ttl_ms + 1000L
    assert_eq(service.verify_ssh_lfs_token(ssh_ro, scope.id, write=false), None)
    assert_eq(service.verify_download_token(dl_tok), None)
  })
}
