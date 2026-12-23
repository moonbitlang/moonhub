///|
async fn run_management_cli(args : ArrayView[String]) -> Int32 {
  let (name, options) = moonhub_command().parse(argv=args).subcommand.unwrap()
  run_management(name, options)
}

///|
test "provider CLI scope defaults are conservative and ensure can preserve scope" {
  for command in ["pipeline-provider-create", "pipeline-provider-ensure"] {
    let args = [command, "--name", "dind", "--token-file", "/token"]
    let (_, options) = moonhub_command().parse(argv=args).subcommand.unwrap()
    assert_eq(
      single_value(options, "scope"),
      if command == "pipeline-provider-create" {
        Some("selected")
      } else {
        None
      },
    )
    for scope in ["selected", "all"] {
      let (_, options) = moonhub_command().parse(argv=args + ["--scope", scope]).subcommand.unwrap()
      assert_eq(single_value(options, "scope"), Some(scope))
    }
  }
}

///|
async test "provider management CLI forwards explicit scope and preserves omitted scope" {
  @test_support.with_git_test_repo((root, _) => {
    let token = root + "/token"
    @fs.write_file(token, "a".repeat(64), permission=0o600)
    @async.with_task_group(group => {
      let db = @db_test.test_database_config(group)
      let pool = @database.open_configured_database(group, postgres_config=db)
      defer pool.close()
      @database.initialize_db(pool)
      @db_test.seed_management_admin(pool)
      let actor = @identity.active_user_by_name(pool, "admin")
      let coordinator = @runtime.Coordinator::new(pool)
      let options = [
        "--db", db, "--name", "cli", "--token-file", token, "--admin", "admin",
      ]
      assert_eq(run_management_cli(["pipeline-provider-create"] + options), 0)
      assert_eq(coordinator.list_providers(actor)[0].scope.value(), "selected")
      assert_true(coordinator.list_providers(actor)[0].repositories.is_empty())
      let ensure = ["pipeline-provider-ensure"] + options
      assert_eq(run_management_cli(ensure + ["--scope", "all"]), 0)
      assert_eq(coordinator.list_providers(actor)[0].scope.value(), "all")
      assert_eq(run_management_cli(ensure), 0)
      assert_eq(coordinator.list_providers(actor)[0].scope.value(), "all")
      assert_eq(
        run_management_cli(
          ensure + ["--preserve-existing", "--scope", "selected"],
        ),
        0,
      )
      assert_eq(coordinator.list_providers(actor)[0].scope.value(), "all")
      assert_eq(
        run_management_cli(
          ensure + ["--scope", "selected", "--repositories", "admin/demo"],
        ),
        0,
      )
      assert_eq(coordinator.list_providers(actor)[0].scope.value(), "selected")
      assert_eq(coordinator.list_providers(actor)[0].repositories, [
        "admin/demo",
      ])
      for
        invalid in [
          ["--scope", "invalid"],
          ["--scope", "all", "--repositories", "admin/demo"],
        ] {
        try run_management_cli(ensure + invalid) catch {
          @domain.BadRequest(_) => ()
          err => raise err
        } noraise {
          _ => fail("invalid scope was accepted")
        }
        assert_eq(
          coordinator.list_providers(actor)[0].scope.value(),
          "selected",
        )
        assert_eq(coordinator.list_providers(actor)[0].repositories, [
          "admin/demo",
        ])
      }
      @fs.write_file(token, "b".repeat(64), permission=0o600)
      assert_eq(
        run_management_cli([
          "pipeline-provider-create", "--db", db, "--name", "shared", "--token-file",
          token, "--admin", "admin", "--scope", "all",
        ]),
        0,
      )
      assert_eq(coordinator.list_providers(actor)[1].scope.value(), "all")
    })
  })
}

///|
async test "migrate initializes an empty database and can be repeated without serving" {
  @async.with_task_group(group => {
    let db = @db_test.test_database_config(group)
    let pool = @database.open_configured_database(group, postgres_config=db)
    defer pool.close()
    try @database.require_current_schema(pool) catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("moonhub migrate"))
      err => raise err
    } noraise {
      _ => fail("empty database passed the startup check")
    }
    for _ in 0..<2 {
      assert_eq(
        run_management_cli(["migrate", "--db", db, "--timeout-seconds", "60"]),
        0,
      )
      @database.require_current_schema(pool)
      assert_eq(
        @db_test.schema_version(pool),
        @database.database_schema_version,
      )
    }
  })
}
