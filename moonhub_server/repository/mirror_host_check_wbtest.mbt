///|
async test "host initialization binds confirmation to its scanned key saved address version and expiry" {
  mirror_fixture((pool, root, actor, repo, config, _) => {
    let scanner = root + "/keyscan"
    let key = @test_support.test_ssh_public_key
    @fs.write_file(
      scanner,
      "#!/bin/sh\nprintf '%s\\n' 'source.example \{key}'\n",
      permission=0o700,
    )
    let config = { ..config, keyscan_command: scanner, }
    let id = save_push_mirror(pool, root, actor, repo, Create, {
      url: "git@source.example:org/demo.git",
      active: false,
      force_push: false,
      prune: false,
      branch: None,
    })
    initialize_mirror_host(pool, root, actor, repo, id, 1L, config)
    let pending = push_mirrors(pool, actor, repo)[0]
    let first = pending.host_check.unwrap()
    assert_true(pending.host_keys.is_empty())
    assert_eq(first.fingerprints, [
      "SHA256:RXm/ruZ0eTzRXKwi1AQEDynB0VgHQ2ac9KPSFdf/YnA",
    ])
    // Reinitializing replaces the challenge, so another tab cannot trust an unseen result.
    initialize_mirror_host(pool, root, actor, repo, id, 1L, config)
    try
      confirm_mirror_host(pool, root, actor, repo, id, 1L, first.challenge)
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("confirmed superseded scan")
    }
    let second = push_mirrors(pool, actor, repo)[0].host_check.unwrap()
    ignore(@db_test.expire_host_check(pool))
    assert_true(push_mirrors(pool, actor, repo)[0].host_check is None)
    try
      confirm_mirror_host(pool, root, actor, repo, id, 1L, second.challenge)
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("confirmed expired scan")
    }
    initialize_mirror_host(pool, root, actor, repo, id, 1L, config)
    let third = push_mirrors(pool, actor, repo)[0].host_check.unwrap()
    confirm_mirror_host(pool, root, actor, repo, id, 1L, third.challenge)
    assert_eq(push_mirrors(pool, actor, repo)[0].host_keys, key)
    assert_false(push_mirrors(pool, actor, repo)[0].active)
    // Changing a port discards trust even if the DNS name is unchanged.
    ignore(
      save_push_mirror(pool, root, actor, repo, Update(id, 2L), {
        url: "ssh://git@source.example:2222/org/demo.git",
        active: false,
        force_push: false,
        prune: false,
        branch: None,
      }),
    )
    assert_true(push_mirrors(pool, actor, repo)[0].host_keys.is_empty())
    try
      confirm_mirror_host(pool, root, actor, repo, id, 3L, third.challenge)
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("reused trust for a changed endpoint")
    }
    @fs.write_file(
      scanner,
      "#!/bin/sh\nprintf '%s\\n' '[source.example]:2222 \{key}'\n",
      permission=0o700,
    )
    initialize_mirror_host(pool, root, actor, repo, id, 3L, config)
    let fourth = push_mirrors(pool, actor, repo)[0].host_check.unwrap()
    ignore(
      save_push_mirror(pool, root, actor, repo, Update(id, 3L), {
        url: "git@different.example:org/demo.git",
        active: false,
        force_push: false,
        prune: false,
        branch: None,
      }),
    )
    try
      confirm_mirror_host(pool, root, actor, repo, id, 4L, fourth.challenge)
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("confirmed a scan for another saved address")
    }
    for
      output in [
        "different.example ssh-ed25519 invalid",
        "wrong.example " + key,
        "",
      ] {
      @fs.write_file(
        scanner,
        "#!/bin/sh\nprintf '%s\\n' '\{output}'\n",
        permission=0o700,
      )
      try
        initialize_mirror_host(pool, root, actor, repo, id, 4L, config)
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted invalid scanner output")
      }
      assert_true(push_mirrors(pool, actor, repo)[0].host_check is None)
    }
  })
}

///|
test "public_mirror_address rejects private, loopback, link-local, reserved and IPv6 addresses" {
  for
    ip in [
      "0.0.0.0", "10.0.0.1", "100.64.0.1", "127.0.0.1", "169.254.169.254", "172.16.0.1",
      "192.0.0.1", "192.0.2.1", "192.168.1.1", "198.18.0.1", "198.51.100.1", "203.0.113.1",
      "224.0.0.1", "240.0.0.1",
    ] {
    assert_false(public_mirror_address(@socket.Addr::parse(ip + ":22")))
  }
  assert_false(public_mirror_address(@socket.Addr::parse("[::1]:22")))
  assert_false(public_mirror_address(@socket.Addr::parse("[2001:db8::1]:22")))
  assert_true(public_mirror_address(@socket.Addr::parse("8.8.8.8:22")))
  assert_true(public_mirror_address(@socket.Addr::parse("140.82.121.4:22")))
}

///|
async test "mirror host initialization and transfer reject private and metadata targets unless allowlisted" {
  mirror_fixture((pool, root, actor, repo, base_config, _) => {
    let scanner = root + "/keyscan-ssrf"
    let invoked = root + "/keyscan-invoked"
    let key = @test_support.test_ssh_public_key
    @fs.write_file(
      scanner,
      "#!/bin/sh\ntouch '\{invoked}'\nprintf '%s\\n' \"$6 \{key}\"\n",
      permission=0o700,
    )
    let strict_config : MirrorConfig = {
      ..base_config,
      keyscan_command: scanner,
      allowed_hosts: [],
    }
    for
      url in [
        "git@127.0.0.1:org/demo.git", "ssh://git@169.254.169.254:22/org/demo.git",
        "git@10.0.0.5:org/demo.git", "git@172.16.0.9:org/demo.git", "git@192.168.1.2:org/demo.git",
        "ssh://git@[::1]:2222/org/demo.git", "git@localhost:org/demo.git", "git@db.internal:org/demo.git",
        "git@printer.local:org/demo.git",
      ] {
      let id = save_push_mirror(pool, root, actor, repo, Create, {
        url,
        active: false,
        force_push: false,
        prune: false,
        branch: None,
      })
      try
        initialize_mirror_host(pool, root, actor, repo, id, 1L, strict_config)
      catch {
        @domain.BadRequest(message~) =>
          assert_true(message.contains("public IPv4"))
        err => raise err
      } noraise {
        _ => fail("allowed non-public mirror scan for \{url}")
      }
      assert_false(@fs.exists(invoked))
      push_mirror_action(pool, root, actor, repo, id, 1L, "delete")
    }
    // Verify sync_next_mirror also enforces the same SSRF guard before SSH push.
    let ssh_invoked = root + "/ssh-invoked"
    let blocked_ssh = root + "/blocked-mirror-ssh"
    @fs.write_file(
      blocked_ssh,
      "#!/bin/sh\ntouch '\{ssh_invoked}'\nexit 1\n",
      permission=0o700,
    )
    let blocked_id = save_fixture_mirror(
      pool,
      root,
      actor,
      repo,
      0L,
      0L,
      "git@169.254.169.254:org/demo.git",
      true,
      false,
      false,
      host_keys=key,
    )
    assert_true(
      sync_next_mirror(pool, root, {
        ..strict_config,
        ssh_command: blocked_ssh,
      }),
    )
    assert_false(@fs.exists(ssh_invoked))
    let failed_mirror = push_mirror(pool, actor, repo, blocked_id)
    assert_eq(failed_mirror.attempts, 1L)
    assert_true(failed_mirror.error.contains("public IPv4"))
    let history = mirror_history(pool, actor, repo, blocked_id)
    assert_eq(history[0].status, "failed")
    push_mirror_action(
      pool,
      root,
      actor,
      repo,
      blocked_id,
      failed_mirror.version,
      "delete",
    )
    // Explicitly allowlisted private endpoint is permitted for administrator-approved targets.
    let allowed_id = save_push_mirror(pool, root, actor, repo, Create, {
      url: "ssh://git@127.0.0.1:2222/org/demo.git",
      active: false,
      force_push: false,
      prune: false,
      branch: None,
    })
    let allow_scanner = root + "/keyscan-allowed"
    @fs.write_file(
      allow_scanner,
      "#!/bin/sh\nprintf '%s\\n' '[127.0.0.1]:2222 \{key}'\n",
      permission=0o700,
    )
    let allowed_config : MirrorConfig = {
      ..strict_config,
      keyscan_command: allow_scanner,
      allowed_hosts: ["127.0.0.1:2222"],
    }
    initialize_mirror_host(
      pool, root, actor, repo, allowed_id, 1L, allowed_config,
    )
    let pending = push_mirror(pool, actor, repo, allowed_id)
    assert_true(pending.host_check is Some(_))
  })
}
