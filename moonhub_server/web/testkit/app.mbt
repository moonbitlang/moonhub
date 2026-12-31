///|
pub let test_repo_root : String = "../testdata/repos"

///|
pub async fn test_app_config(
  group : @async.TaskGroup,
  repo_root~ : String = test_repo_root,
  assets_root~ : String = @http_test.test_assets_root,
) -> @moonback.Config {
  let pool = @db_test.open_test_database(group)
  group.add_defer(() => pool.close())
  @moonback.Config(custom=[
    @moonback.Config::custom(@web_context.config_db_pool, pool),
    @moonback.Config::custom(@web_context.config_root, repo_root),
    @moonback.Config::custom(@web_context.config_assets_root, assets_root),
  ])
}

///|
pub async fn latest_invited_admin_outbox_id(pool : @database.Database) -> Int64 {
  let row = @db_test.browser_invitation_mail(pool)
  row.id
}

///|
pub(all) struct TestSessions {
  alice : @http.Cookie
  bob : @http.Cookie
  admin : @http.Cookie
}

///|
pub async fn with_server(
  module_ : @moonback.Module,
  f : async (Int32, @database.Database, TestSessions) -> Unit,
  legacy~ : Bool = false,
  repo_root~ : String = test_repo_root,
  addresses~ : @repository.SshAddressConfig = @repository.no_ssh_address_config,
  import_config~ : @repository.RepoImportConfig? = None,
  mirror_config~ : @repository.MirrorConfig = @repository.default_mirror_config,
  body_read_started? : @async.Semaphore,
  configure~ : (Int32) -> Array[@moonback.CustomConfigEntry] raise = _ => [],
) -> Unit {
  @db_test.with_ssh_test_db(legacy~, pool => {
    let sessions = pool.with_transaction(tx => {
      async fn session(id : Int64) -> @http.Cookie {
        @web_context.session_cookie(
          @identity.create_session_token(tx, @domain.UserId::new(id)),
        )
      }
      TestSessions::{
        alice: session(1L),
        bob: session(2L),
        admin: session(3L),
      }
    })
    let listener = @moonback.listen(port=0)
    defer listener.close()
    let port = listener.local_addr().port.to_int()
    let custom = configure(port)
    custom.push(@moonback.Config::custom(@web_context.config_root, repo_root))
    custom.push(
      @moonback.Config::custom(
        @web_context.config_assets_root, @http_test.test_assets_root,
      ),
    )
    custom.push(@moonback.Config::custom(@web_context.config_db_pool, pool))
    custom.push(
      @moonback.Config::custom(@web_context.config_mirror, mirror_config),
    )
    custom.push(
      @moonback.Config::custom(@web_context.config_ssh_addresses, addresses),
    )
    if import_config is Some(config) {
      custom.push(
        @moonback.Config::custom(@web_context.config_repo_import, config),
      )
    }
    let app = @moonback.App(
      @moonback.Module(ctx => {
        if body_read_started is Some(started) {
          ctx.add_middleware(
            @moonback.Middleware(next => {
              (req, res) => {
                if req.headers.get("X-Moonhub-Test-Partial-Body") == Some("1") {
                  req.ctx.set_userdata(@web_context.body_read_observer, () => {
                    started.release()
                  })
                }
                next(req, res)
              }
            }),
          )
        }
        ctx.use_(module_)
      }),
      config=@moonback.Config(custom~),
    )
    defer app.close()
    @async.with_task_group(group => {
      let task = group.spawn(() => app.serve(listener, take_ownership=false))
      defer task.cancel()
      f(port, pool, sessions)
    })
  })
}

///|
pub async fn seed_browser_catalog(
  pool : @database.Database,
  repos : Array[@domain.RepoId],
) -> Unit {
  for repo in repos {
    @db_test.seed_browser_repository_entry(pool, repo.owner, repo.name)
  }
}

///|
pub fn[T] require_config(
  config : @moonback.Config,
  key : @moonback.TypedKey[T],
) -> T raise {
  guard config.get_custom(key) is Some(value) else {
    raise @domain.BadRequest(message="missing " + key.name())
  }
  value
}
