///|
async test "release pagination validates Int64 bounds before narrowing with protocol-specific errors" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, actor, "pagination", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let service = @releases.Service::new(pool, root)
    let sha = @gitops.branch_sha(repo.git_dir(root), "master")
    for i in 0..<31 {
      ignore(
        service.create(
          @releases.access(repo, Some(actor)),
          "page-" + i.to_string(),
          sha,
          "page",
          "",
        ),
      )
    }
    for prefix in ["/-/api/v1", "/api/v3"] {
      for
        (query, length) in [
          ("", 30),
          ("?page=1&per_page=1", 1),
          ("?page=2", 1),
          ("?page=1&per_page=100", 31),
          ("?page=100000&per_page=100", 0),
        ] {
        let (status, json) = @web_testkit.api_request(
          port,
          "/repos/alice/demo/releases" + query,
          token,
          None,
          prefix~,
        )
        assert_eq(status, 200, msg=prefix + query + json.stringify())
        let items = if prefix == "/api/v3" {
          guard json is Array(items) else {
            fail("expected GitHub release array")
          }
          items
        } else {
          guard json is { "items": Array(items), .. } else {
            fail("expected native items")
          }
          items
        }
        assert_eq(items.length(), length, msg=prefix + query)
      }
      for
        (key, values) in [
          (
            "page",
            [
              "0", "-1", "100001", "2147483648", "4294967297", "9223372036854775808",
              "18446744073709551617", "01", "abc",
            ],
          ),
          (
            "per_page",
            [
              "0", "-1", "101", "2147483648", "4294967297", "4294967326", "9223372036854775808",
              "18446744073709551617", "01", "abc",
            ],
          ),
        ] {
        for value in values {
          let (status, json) = @web_testkit.api_request(
            port,
            "/repos/alice/demo/releases?" + key + "=" + value,
            token,
            None,
            prefix~,
          )
          assert_eq(
            status,
            if prefix == "/api/v3" {
              422
            } else {
              400
            },
            msg=prefix + key + value,
          )
          if prefix == "/api/v3" {
            assert_true(json is { "message": String(_), .. })
            assert_false(json.stringify().contains("\"error\""))
          } else {
            assert_true(
              json
              is {
                "error": { "code": "invalid_request", "message": String(_), .. },
                ..
              },
            )
          }
        }
      }
      let (status, error) = @web_testkit.api_request(
        port,
        "/repos/alice/demo/releases/invalid",
        token,
        None,
        prefix~,
      )
      assert_eq(status, if prefix == "/api/v3" { 422 } else { 400 })
      assert_true(error.stringify().contains("invalid release number"))
      assert_false(error.stringify().contains("merge request"))
      // Resource IDs retain their earlier noncanonical decimal syntax.
      let (status, _) = @web_testkit.api_request(
        port,
        "/repos/alice/demo/releases/01",
        token,
        None,
        prefix~,
      )
      assert_eq(status, 200)
    }
  })
}
