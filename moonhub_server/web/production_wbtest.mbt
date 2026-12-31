///|
let test_auth_name_key : String = "moonhub_test_root"

///|
let test_auth_password : String = "initialPassword123"

///|
async fn with_production_test_app(
  f : async (@moonback.App, Int32, @database.Database) -> Unit,
) -> Unit {
  @db_test.database_test_slot.acquire()
  defer @db_test.database_test_slot.release()
  @async.with_task_group(group => {
    let pool = @db_test.open_test_database(group)
    defer pool.close()
    @db_test.reset_auth_test_data(pool)
    @identity.ensure_root_invitation(pool, {
      name_key: test_auth_name_key,
      initial_password: test_auth_password,
    })
    let app = @moonback.App(
      app_module,
      config=@moonback.Config(custom=[
        @moonback.Config::custom(
          @web_context.config_root, @web_testkit.test_repo_root,
        ),
        @moonback.Config::custom(
          @web_context.config_assets_root, @http_test.test_assets_root,
        ),
        @moonback.Config::custom(@web_context.config_db_pool, pool),
      ]),
    )
    defer app.close()
    let server = @moonback.listen(port=0)
    let task = group.spawn(() => app.serve(server))
    defer task.cancel()
    f(app, server.local_addr().port.to_int(), pool)
  })
}
