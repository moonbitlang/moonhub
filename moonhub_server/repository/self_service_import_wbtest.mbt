///|
async fn write_import_keyscan_script(
  path : String,
  host_pub_key : String,
) -> Unit {
  let parts = host_pub_key.split(" ").collect()
  let key_only = parts[0].to_owned() + " " + parts[1].to_owned()
  @fs.write_file(
    path,
    "#!/bin/sh\nhost=\"\"\nport=\"22\"\nwhile [ $# -gt 0 ]; do\n  case \"$1\" in\n    -p) port=\"$2\"; shift 2;;\n    -T|-t) shift 2;;\n    *) host=\"$1\"; shift;;\n  esac\ndone\nif [ \"$port\" = \"22\" ]; then\n  printf '%s %s\\n' \"$host\" '\{key_only}'\nelse\n  printf '[%s]:%s %s\\n' \"$host\" \"$port\" '\{key_only}'\nfi\n",
    permission=0o700,
  )
}

///|
async test "self-service SSH import initializes key, enforces host confirmation and outbound policy, imports branches and tags, and supports rotation revocation and retry" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let alice_team = @identity.get_team_by_name_key(pool, "alice").unwrap()
    let bob_team = @identity.get_team_by_name_key(pool, "bob").unwrap()

    // Prepare a real bare source repository with branches, tags, and HEAD
    let source_bare = root + "/external-source.git"
    ignore(
      @gitops.merge_git(root + "/alice/demo.git", [
        "clone",
        "--bare",
        root + "/alice/demo.git",
        source_bare,
      ]),
    )
    let master_sha = @gitops.branch_sha(source_bare, "master")
    let feature_sha = @test_support.merge_test_commit(
      source_bare,
      "feature",
      master_sha,
      "feature branch commit\n",
      preserve_files=true,
    )
    ignore(@gitops.merge_git(source_bare, ["tag", "v1.0.0", feature_sha]))

    // Generate two distinct real Ed25519 host keys to test pinning and host-key change rejection
    let host_key_a = generate_import_key(root)
    let host_key_b = generate_import_key(root)
    let keyscan_script = root + "/mock-keyscan.sh"
    write_import_keyscan_script(keyscan_script, host_key_a.public_key)

    // Mock SSH wrapper that enforces strict host-key match against expected server host key file
    let server_host_key_file = root + "/server-host-key.pub"
    @fs.write_file(
      server_host_key_file,
      host_key_a.public_key,
      permission=0o600,
    )
    let ssh_script = root + "/mock-import-ssh.sh"
    @fs.write_file(
      ssh_script,
      "#!/bin/sh\nset -e\ntest -f \"$MOONHUB_MIRROR_IDENTITY\"\ntest -f \"$MOONHUB_MIRROR_KNOWN_HOSTS\"\nexpected=$(awk '{print $1 \" \" $2}' '\{server_host_key_file}')\nif ! grep -Fq -- \"$expected\" \"$MOONHUB_MIRROR_KNOWN_HOSTS\"; then\n  echo 'Host key verification failed.' >&2\n  exit 255\nfi\nexec git upload-pack '\{source_bare}'\n",
      permission=0o700,
    )
    let mirror_config : MirrorConfig = {
      ..default_mirror_config,
      ssh_command: ssh_script,
      keyscan_command: keyscan_script,
      allowed_hosts: ["source.example"],
    }

    // Before setup, self-service import is unavailable (with config = None!)
    assert_false(namespace_ssh_import_available(pool, None, alice_team))

    // Unauthorized user (bob) cannot inspect or modify alice's namespace config
    try ignore(namespace_ssh_import_status(pool, bob, alice_team, None)) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("allowed unauthorized user to read alice's import config")
    }
    try initialize_namespace_ssh_import(pool, root, bob, alice_team) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("allowed unauthorized user to initialize alice's import key")
    }

    // 1. Initialize dedicated import identity for alice (private key never exposed in status)
    initialize_namespace_ssh_import(pool, root, alice, alice_team)
    let status1 = namespace_ssh_import_status(pool, alice, alice_team, None)
    assert_true(status1.configured)
    assert_true(status1.enabled)
    assert_eq(status1.key_version, 1L)
    let pub_key1 = status1.public_key.unwrap()
    assert_true(pub_key1.has_prefix("ssh-ed25519 "))
    assert_false(pub_key1.contains("PRIVATE KEY"))

    // Outbound network policy blocks unallowlisted loopback/private hosts
    try
      ignore(
        scan_namespace_ssh_import_host(
          pool, alice, alice_team, "git@127.0.0.1:org/repo.git", mirror_config,
        ),
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("public IPv4"))
      err => raise err
    } noraise {
      _ => fail("allowed scanning unallowlisted loopback host")
    }

    // 2. Scan allowed host -> pending check is created WITHOUT auto-trusting
    let pending = scan_namespace_ssh_import_host(
      pool, alice, alice_team, "git@source.example:org/repo.git", mirror_config,
    )
    assert_eq(pending.host, "source.example")
    assert_eq(pending.port, 22L)
    assert_eq(pending.fingerprints.length(), 1)
    assert_true(pending.fingerprints[0].has_prefix("SHA256:"))
    assert_false(namespace_ssh_import_available(pool, None, alice_team))

    // Wrong challenge cannot confirm trust
    try
      ignore(
        confirm_namespace_ssh_import_host(pool, alice, alice_team, "wrong"),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("confirmed host with wrong challenge")
    }

    // Bob confirming in bob's namespace does NOT authorize alice
    initialize_namespace_ssh_import(pool, root, bob, bob_team)
    let bob_pending = scan_namespace_ssh_import_host(
      pool, bob, bob_team, "git@source.example:org/repo.git", mirror_config,
    )
    ignore(
      confirm_namespace_ssh_import_host(
        pool,
        bob,
        bob_team,
        bob_pending.challenge,
      ),
    )
    assert_false(namespace_ssh_import_available(pool, None, alice_team))

    // 3. Alice explicitly confirms host fingerprint -> import now available WITHOUT MOONHUB_SSH_IMPORT_ROOT
    let host_id = confirm_namespace_ssh_import_host(
      pool,
      alice,
      alice_team,
      pending.challenge,
    )
    assert_true(namespace_ssh_import_available(pool, None, alice_team))

    // 4. Connectivity & read-access check verifies refs via strict host-key verification
    let visible_refs = check_namespace_ssh_import_access(
      pool, root, alice, alice_team, "git@source.example:org/repo.git", mirror_config,
    )
    assert_true(visible_refs >= 3) // master, feature, v1.0.0

    // Changed server host key MUST fail verification!
    @fs.write_file(
      server_host_key_file,
      host_key_b.public_key,
      permission=0o600,
    )
    try
      ignore(
        check_namespace_ssh_import_access(
          pool, root, alice, alice_team, "git@source.example:org/repo.git", mirror_config,
        ),
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("Host key verification failed"))
      err => raise err
    } noraise {
      _ => fail("silently accepted changed SSH host key")
    }
    // Restore expected host key
    @fs.write_file(
      server_host_key_file,
      host_key_a.public_key,
      permission=0o600,
    )

    // 5. Enqueue and run one-time import using ONLY self-service DB config (config = None)
    let imported = enqueue_repository(
      pool, root, alice, alice_team, "imported-self-service", "private", "git@source.example:org/repo.git",
    )
    assert_true(run_next_repository_job(pool, root, None, mirror_config~))
    let imported_dir = imported.git_dir(root)
    assert_eq(@gitops.branch_sha(imported_dir, "master"), master_sha)
    assert_eq(@gitops.branch_sha(imported_dir, "feature"), feature_sha)
    assert_eq(
      @gitops.commit_at_ref(imported_dir, "refs/tags/v1.0.0"),
      Some(feature_sha),
    )

    // 6. Key rotation updates key_version & public key
    rotate_namespace_ssh_import_key(pool, root, alice, alice_team)
    let status2 = namespace_ssh_import_status(pool, alice, alice_team, None)
    assert_eq(status2.key_version, 2L)
    assert_true(status2.public_key.unwrap() != pub_key1)

    // 7. Revoking host trust blocks new import; re-confirming + retrying failed job succeeds!
    revoke_namespace_ssh_import_host(pool, alice, alice_team, host_id)
    assert_false(namespace_ssh_import_available(pool, None, alice_team))
    let retry_repo = enqueue_repository(
      pool, root, alice, alice_team, "retry-self-service", "private", "git@source.example:org/repo.git",
    )
    assert_true(run_next_repository_job(pool, root, None, mirror_config~))
    let failed_job = require_repository_job(pool, alice_team, retry_repo.name)
    assert_eq(failed_job.status, "failed")

    // Re-scan, confirm, and retry -> succeeds cleanly
    let rescan = scan_namespace_ssh_import_host(
      pool, alice, alice_team, "git@source.example:org/repo.git", mirror_config,
    )
    ignore(
      confirm_namespace_ssh_import_host(
        pool,
        alice,
        alice_team,
        rescan.challenge,
      ),
    )
    ignore(retry_repository_job(pool, alice, alice_team, retry_repo.name))
    assert_true(run_next_repository_job(pool, root, None, mirror_config~))
    assert_eq(
      @gitops.branch_sha(retry_repo.git_dir(root), "feature"),
      feature_sha,
    )

    // 8. Disabling self-service imports disables availability
    set_namespace_ssh_import_enabled(pool, alice, alice_team, false)
    assert_false(namespace_ssh_import_available(pool, None, alice_team))
  })
}
