///|
test "SSH keys normalize comments and whitespace and reject injected options" {
  let plain = parse_ssh_public_key(@test_support.test_ssh_public_key)
  let decorated = parse_ssh_public_key(
    "  \{@test_support.test_ssh_public_key}\tlaptop\n",
  )
  assert_eq(plain.public_key, decorated.public_key)
  assert_eq(plain.fingerprint, decorated.fingerprint)
  assert_true(plain.fingerprint.has_prefix("SHA256:"))
  assert_true(!plain.fingerprint.has_suffix("="))
  for
    invalid in [
      "command=\"id\" \{@test_support.test_ssh_public_key}",
      "\{@test_support.test_ssh_public_key}\n\{@test_support.test_ssh_public_key}",
      "ssh-ed25519 !!!",
      "ssh-ed25519 YWJj",
      "ssh-rsa YWJj",
      "",
    ] {
    try parse_ssh_public_key(invalid) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid SSH key: \{invalid}")
    }
  }
}

///|
test "SSH commands accept both Git URL forms without interpreting a shell" {
  let fetch = parse_ssh_request("git-upload-pack 'alice/demo.git'")
  assert_eq(fetch.repo.path(), "alice/demo")
  assert_true(fetch.operation is @repository.Read)
  let push = parse_ssh_request("git-receive-pack '/alice/demo.git'")
  assert_eq(push.repo.path(), "alice/demo")
  assert_true(push.operation is @repository.Write)
  for
    command in [
      "id", "bash -c 'id'", "git-upload-archive 'alice/demo.git'", "git-upload-pack 'alice/demo.git'; id",
      "git-upload-pack 'alice/demo.git' 'bob/demo.git'", "git-upload-pack '--help'",
      "git-upload-pack '../demo.git'", "git-upload-pack 'alice/../demo.git'", "git-upload-pack '//alice/demo.git'",
      "git-upload-pack '~alice/demo.git'", "git-upload-pack 'alice/demo.git\n'",
      "git-upload-pack 'alice/demo$(id).git'", "git-upload-pack 'alice/demo\\.git'",
      "git-upload-pack 'assets/demo.git'", "git-upload-pack 'alice/%2e%2e.git'",
      "git-upload-pack alice/demo.git",
    ] {
    try parse_ssh_request(command) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted unsafe SSH command: \{command}")
    }
  }
  // Leading slashes in ssh:// URLs name application repositories, never host paths.
  assert_eq(
    parse_ssh_request("git-upload-pack '/etc/passwd'").repo.path(),
    "etc/passwd",
  )
}

///|
async test "revoked or disabled SSH identities cannot authenticate or open another channel" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let key = parse_ssh_public_key(@test_support.test_ssh_public_key)
    let id = add_ssh_key(pool, alice, "Laptop", key)
    assert_eq(ssh_key_user(pool, id).id, alice.id)
    assert_true(
      authorized_ssh_key(pool, key)
      .unwrap()
      .has_prefix("restrict,command=\"/usr/local/bin/moonhub ssh-serve "),
    )
    try
      add_ssh_key(
        pool,
        @identity.active_user_by_name(pool, "bob"),
        "Duplicate",
        key,
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted a duplicate identity key")
    }
    @db_test.set_user_status(pool, @db_test.alice_id, "disabled")
    assert_true(authorized_ssh_key(pool, key) is None)
    {
      @db_test.set_user_status(pool, @db_test.alice_id, "active")
      let _ = @db_test.revoke_ssh_key(pool, id)
    }
    assert_true(authorized_ssh_key(pool, key) is None)
    try ssh_key_user(pool, id) catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("revoked key opened another session")
    }
  })
}

///|
test "parse_ssh_request supports git-lfs-authenticate and blocks injection" {
  let dl = parse_ssh_request("git-lfs-authenticate 'alice/demo.git' download")
  assert_true(dl.kind is LfsAuthenticate)
  assert_eq(dl.repo.path(), "alice/demo")
  assert_true(dl.operation is @repository.Read)
  let ul = parse_ssh_request("git-lfs-authenticate /alice/demo.git upload")
  assert_true(ul.kind is LfsAuthenticate)
  assert_eq(ul.repo.path(), "alice/demo")
  assert_true(ul.operation is @repository.Write)
  for
    bad in [
      "git-lfs-authenticate 'alice/demo.git' delete", "git-lfs-authenticate 'alice/demo.git'",
      "git-lfs-authenticate 'alice/demo.git' download; id", "git-lfs-authenticate '../demo.git' download",
    ] {
    try parse_ssh_request(bad) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid git-lfs-authenticate command: \{bad}")
    }
  }
}

///|
async test "authenticate_git_lfs_ssh enforces user and deploy key permissions and issues scoped tokens" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let key = parse_ssh_public_key(@test_support.test_ssh_public_key)
    let user_key_id = add_ssh_key(pool, alice, "LFS Laptop", key)

    let upload_json = authenticate_git_lfs_ssh(
      pool,
      root,
      UserKey(user_key_id),
      repo,
      @repository.Write,
      origin="https://hub.example.test",
    )
    let parsed = @json.parse(upload_json)
    guard parsed
      is {
        "href": String(href),
        "header": { "Authorization": String(auth), .. },
        "expires_in": Number(ttl, ..),
        ..
      } else {
      fail("unexpected git-lfs-authenticate JSON: \{upload_json}")
    }
    assert_eq(href, "https://hub.example.test/alice/demo.git/info/lfs")
    assert_true(auth.has_prefix("Bearer mhlfs_"))
    assert_eq(ttl.to_int(), 900)

    let cas_service = @cas.Service::new(pool, root)
    let scope = @repository.repository_scope(pool, alice, repo)
    let tok = auth[7:].to_owned()
    assert_true(
      cas_service.verify_ssh_lfs_token(tok, scope.id, write=true) is Some(_),
    )

    // Read-only deploy key gets download auth, rejected for upload.
    let ro_key = deploy_test_key(b'\x09')
    let deploy_id = add_repository_deploy_key(
      pool,
      alice,
      repo,
      "RO Deploy",
      ro_key,
      write_access=false,
    )
    let dl_json = authenticate_git_lfs_ssh(
      pool,
      root,
      DeployKey(deploy_id),
      repo,
      @repository.Read,
      origin="https://hub.example.test/",
    )
    assert_true(dl_json.contains("Bearer mhlfs_"))
    try
      ignore(
        authenticate_git_lfs_ssh(
          pool,
          root,
          DeployKey(deploy_id),
          repo,
          @repository.Write,
          origin="https://hub.example.test",
        ),
      )
    catch {
      @domain.NotFound(_) | @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("read-only deploy key obtained upload LFS auth")
    }
  })
}
