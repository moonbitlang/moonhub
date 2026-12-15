///|
async fn mirror_request(
  port : Int32,
  token : String,
  path : String,
  body? : Json,
  status~ : Int32 = 200,
) -> Json {
  let (code, response) = @web_testkit.api_request(
    port,
    "/repos/alice/demo/mirrors" + path,
    token,
    body,
    prefix="/-/api/v1",
  )
  assert_eq(code, status)
  let text = response.stringify()
  for
    forbidden in [
      "private_key", "PRIVATE KEY", "\"host_keys\":", @test_support.test_ssh_public_key,
    ] {
    assert_false(text.contains(forbidden))
  }
  response
}

///|
async test "mirror API protects keys and enforces management, token scopes, versions and trust" {
  @test_support.with_git_test_repo((root, _) => {
    let scanner = root + "/keyscan"
    @fs.write_file(
      scanner,
      "#!/bin/sh\nprintf '%s\\n' 'source.example " +
      @test_support.test_ssh_public_key +
      "'\n",
      permission=0o700,
    )
    @web_testkit.with_ssh_settings_app(
      (port, pool, _, _, _) => {
        let alice = @identity.active_user_by_name(pool, "alice")
        let bob = @identity.active_user_by_name(pool, "bob")
        let read = @identity.create_access_token(pool, alice, "read", "read", 1)
        let write = @identity.create_access_token(
          pool, alice, "write", "write", 1,
        )
        let other = @identity.create_access_token(
          pool, bob, "other", "write", 1,
        )
        let repo : @domain.RepoId = { owner: "alice", name: "demo", }
        let child = @identity.issue_repository_token(
          pool, write, repo, "agent", "write", 20L,
        )
        let create : Json = {
          "url": "git@source.example:org/demo.git",
          "branch": "main",
        }
        ignore(mirror_request(port, child.token, "", status=401))
        ignore(mirror_request(port, child.token, "", body=create, status=401))
        ignore(mirror_request(port, other, "", status=404))
        pool.with_client(client => {
          ignore(
            client.execute(
              "INSERT INTO team_member(team_id,user_id,role) VALUES(1,2,'member')",
            ),
          )
        })
        ignore(mirror_request(port, other, "", status=403))
        ignore(mirror_request(port, other, "", body=create, status=403))
        ignore(mirror_request(port, read, "", body=create, status=403))
        assert_true(
          mirror_request(port, read, "")
          is { "items": [], "can_write": False, .. },
        )
        let created = mirror_request(port, write, "", body=create)
        guard created
          is {
            "id": String(id),
            "version": String("1"),
            "public_key": String(key),
            "branch": String("main"),
            "status": String("disabled"),
            "active": False,
            "host_check": Null,
            "fingerprints": [],
            ..
          } else {
          fail("unexpected mirror creation response")
        }
        assert_true(key.has_prefix("ssh-ed25519 "))
        let path = "/" + id
        assert_eq(mirror_request(port, read, path), created)
        assert_true(
          mirror_request(port, write, "")
          is { "items": [item], "can_write": True, .. } &&
          item == created,
        )
        ignore(mirror_request(port, other, path, status=403))
        ignore(mirror_request(port, other, path + "/history", status=403))
        let v1 : Json = { "version": "1" }
        for action in ["sync", "delete", "initialize-host", "confirm-host"] {
          ignore(
            mirror_request(port, read, path + "/" + action, body=v1, status=403),
          )
          ignore(
            mirror_request(
              port,
              other,
              path + "/" + action,
              body=v1,
              status=403,
            ),
          )
        }
        for
          invalid in (
            [
              { "active": true },
              { "version": "1", "active": true },
              { "version": "1", "host_keys": "forged" },
              { "version": "1", "force_push": true },
              { "version": "1", "prune": true },
              { "version": "1", "branch": "release/*" },
              { "version": "2", "branch": null },
            ] : Array[Json]) {
          ignore(mirror_request(port, write, path, body=invalid, status=400))
        }
        let scan = mirror_request(
          port,
          write,
          path + "/initialize-host",
          body=v1,
        )
        guard scan
          is {
            "version": String("1"),
            "fingerprints": [],
            "host_check": {
              "challenge": String(challenge),
              "fingerprints": [String(fingerprint)],
              ..
            },
            ..
          } else {
          fail("expected an untrusted scanner result")
        }
        assert_eq(
          fingerprint, "SHA256:RXm/ruZ0eTzRXKwi1AQEDynB0VgHQ2ac9KPSFdf/YnA",
        )
        let confirm = path + "/confirm-host"
        ignore(
          mirror_request(
            port,
            write,
            confirm,
            body={ "version": "1", "challenge": "forged" },
            status=400,
          ),
        )
        let proof : Json = { "version": "1", "challenge": challenge }
        let trusted = mirror_request(port, write, confirm, body=proof)
        assert_true(
          trusted
          is {
            "version": String("2"),
            "active": False,
            "host_check": Null,
            "fingerprints": [String(trusted_key)],
            ..
          } &&
          trusted_key == fingerprint,
        )
        ignore(mirror_request(port, write, confirm, body=proof, status=400))
        let enabled = mirror_request(port, write, path, body={
          "version": "2",
          "active": true,
        })
        assert_true(
          enabled
          is {
            "active": True,
            "branch": String("main"),
            "public_key": String(saved_key),
            "version": String("3"),
            "status": String("pending"),
            ..
          } &&
          saved_key == key,
        )
        let sync = mirror_request(port, write, path + "/sync", body={
          "version": "3",
        })
        assert_true(
          sync is { "version": String("4"), "status": String("pending"), .. },
        )
        assert_true(
          mirror_request(port, read, path + "/history") is { "items": [], .. },
        )
        pool.with_client(client => {
          ignore(
            client.execute(
              "INSERT INTO mirror_attempt(mirror_id,generation,status,completed_at) VALUES(?,1,'succeeded',datetime('now'))",
              params=[@common.number(id)],
            ),
          )
        })
        assert_true(
          mirror_request(port, read, path + "/history")
          is {
            "items": [
              { "status": String("succeeded"), "completed_at": String(_), .. },
            ],
            ..
          },
        )
        ignore(
          mirror_request(port, write, path + "/delete", body=v1, status=400),
        )
        let full = mirror_request(port, write, path, body={
          "version": "4",
          "branch": null,
          "active": false,
        })
        assert_true(full is { "branch": Null, "version": String("5"), .. })
        ignore(
          mirror_request(port, write, path + "/delete", body={ "version": "5" }),
        )
        ignore(mirror_request(port, read, path, status=404))
        ignore(mirror_request(port, read, path + "/history", status=404))
      },
      repo_root=root,
      mirror_config={
        ..@repository.default_mirror_config,
        keyscan_command: scanner,
      },
    )
  })
}

///|
async test "mirror API checks revocation after authentication before writing" {
  let started = @async.Semaphore(1, initial_value=0)
  @web_testkit.with_repository_test_app(
    (port, pool, _, _, _) => {
      let alice = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, alice, "write", "write", 1,
      )
      let id = @identity.access_tokens(pool, alice)[0].id
      assert_eq(
        partial_authenticated_api_request(
          port,
          started,
          token,
          "/-/api/v1/repos/alice/demo/mirrors",
          "{\"url\":\"git@source.example:org/demo.git\"}",
          () => @identity.revoke_access_token(pool, alice, id),
        ),
        401,
      )
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      assert_true(@repository.push_mirrors(pool, alice, repo).is_empty())
    },
    body_read_started=started,
  )
}
