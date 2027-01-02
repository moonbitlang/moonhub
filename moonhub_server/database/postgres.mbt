///|
async fn[G] open_postgres(
  group : @async.TaskGroup[G],
  host~ : String,
  port~ : Int32,
  user~ : String,
  database~ : String,
  password? : String,
  root_certificate? : String,
  use_tls~ : Bool = true,
  connections~ : Int32 = 8,
  schema? : String,
) -> @pgpool.Pool {
  let config = @pgpool.Config(
    [@pgpool.ConnectionTarget(host~, port~)],
    user~,
    dbname=database,
    password?,
    ssl_mode=if use_tls { VerifyFull } else { Disable },
    ssl_root_cert?=root_certificate,
    application_name="moonhub",
    options?=schema.map(schema => "-c search_path=" + schema),
    // MoonHub keeps all locks and SET overrides strictly transaction-scoped
    // (SET LOCAL / pg_advisory_xact_lock*), so preserving sessions avoids
    // per-query active health checks and DISCARD ALL while retaining prepared
    // statement caches across checkouts.
    pool=@pgpool.PoolConfig(
      connections,
      timeouts=@pgpool.Timeouts(wait_ms=Some(5000), create_ms=Some(5000)),
      queue_mode=@pgpool.QueueMode::lifo(),
      health_check=Passive,
      reset_policy=PreserveSession,
    ),
  )
  let (pool, executor) = @pgpool.Pool::create(config)
  group.spawn_bg(() => executor.run(), no_wait=true)
  errdefer pool.close()
  pool.check_connection()
  pool
}

///|
#derive(FromJson)
priv struct PostgresConfig {
  host : String
  user : String
  database : String
  port : Int32?
  tls : Bool?
  password : @v1.Nullable[String]?
  root_certificate : @v1.Nullable[String]?
  schema : String?
}

///|
pub async fn[G] open_configured_database(
  group : @async.TaskGroup[G],
  connections~ : Int32 = 8,
  postgres_config~ : String = @env.get_env_var("MOONHUB_POSTGRES_CONFIG").unwrap_or(
    "",
  ),
) -> Database {
  guard !postgres_config.is_empty() else {
    raise @domain.BadRequest(message="MOONHUB_POSTGRES_CONFIG is required")
  }
  let path = @fs.realpath(postgres_config)
  let value = @json.parse(@fs.read_file(path).text())
  guard value is Object(_) else {
    raise @domain.BadRequest(
      message="expected a PostgreSQL configuration object",
    )
  }
  let config : PostgresConfig = @json.from_json(value)
  if config.schema is Some(name) {
    guard name.length() > 0 &&
      !name.iter().next().unwrap().is_ascii_digit() &&
      name.length() <= 63 &&
      name
      .iter()
      .all(c => c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_') else {
      raise @domain.BadRequest(message="invalid PostgreSQL schema name")
    }
  }
  let pool = open_postgres(
    group,
    host=config.host,
    port=config.port.unwrap_or(5432),
    user=config.user,
    database=config.database,
    password?=config.password.unwrap_or(@v1.Nullable(None)).0,
    root_certificate?=config.root_certificate.unwrap_or(@v1.Nullable(None)).0,
    use_tls=config.tls.unwrap_or(true),
    connections~,
    schema?=config.schema,
  )
  { pool, config_path: path, }
}

///|
pub async fn initialize_db(pool : Database, pr_ref_evidence? : String) -> Unit {
  let create_schema_version_sql =
    // language = SQL
    #|CREATE TABLE IF NOT EXISTS moonhub_schema (version bigint PRIMARY KEY)
  let budget =
    // language = SQL
    #|SET LOCAL lock_timeout = '2min'
  let insert_moonhub_schema_sql =
    // language = SQL
    #|INSERT INTO moonhub_schema
    #|VALUES ($1)
  let upgrade_sql =
    // language = SQL
    #|UPDATE moonhub_schema SET version = $1 WHERE version = $2
  let preserve_reviews =
    // language = SQL
    #|CREATE TEMP TABLE previous_review ON COMMIT DROP AS TABLE merge_review;
    #|DROP TABLE merge_review;
  let counts = pool.with_transaction(tx => {
    tx.batch_execute(budget)
    tx.lock(SchemaInit)
    tx.batch_execute(create_schema_version_sql)
    match tx.query_opt(select_moonhub_schema_sql) {
      Some(row) => {
        let version : Int64 = row.get_name("version")
        if version == 84L || version == 85L {
          let counts = tx.query_one(
            @fs.read_file(
              database_asset_path("db/postgres/preflight-85-to-86.sql"),
            ).text(),
          )
          let outputs : Int64 = counts.get_name("pipeline_job_output")
          let latest : Int64 = counts.get_name("repository_release_latest")
          guard outputs == 0L && latest == 0L else {
            raise @domain.BadRequest(
              message="Schema \{version} ownership errors: pipeline_job_output=\{outputs}, repository_release_latest=\{latest}",
            )
          }
          if version == 84L {
            tx.batch_execute(
              @fs.read_file(
                database_asset_path("db/postgres/migrate-84-to-85.sql"),
              ).text(),
            )
          }
          tx.batch_execute(
            @fs.read_file(
              database_asset_path("db/postgres/migrate-85-to-86.sql"),
            ).text(),
          )
        }
        guard version >= 84L && version <= database_schema_version else {
          raise @domain.BadRequest(message="unsupported database version")
        }
        if version == database_schema_version {
          return None
        }
        let attribution = if version <= 86L {
          tx.batch_execute(
            @fs.read_file(
              database_asset_path("db/postgres/migrate-86-to-87.sql"),
            ).text(),
          )
          let counts = tx.query_one(
            @fs.read_file(
              database_asset_path("db/postgres/backfill-merge-actors.sql"),
            ).text(),
          )
          let attributed : Int64 = counts.get_name("attributed")
          let unknown : Int64 = counts.get_name("unknown")
          Some((attributed, unknown))
        } else {
          None
        }
        if version <= 87L {
          import_pr_evidence(tx, pr_ref_evidence)
          tx.batch_execute(preserve_reviews)
          install_sha_schema(tx)
        }
        if version <= 88L {
          install_oauth_schema(tx)
        }
        if version <= 89L {
          install_cas_schema(tx)
        }
        if version <= 90L {
          install_xet_schema(tx)
        }
        if version <= 91L {
          install_collaborator_schema(tx)
        }
        if version <= 92L {
          install_rebase_approval_schema(tx)
        }
        if version <= 93L {
          install_queue_batch_schema(tx)
        }
        if version <= 94L {
          install_acceptance_report_schema(tx)
        }
        if version <= 95L {
          install_oauth_sso_schema(tx)
        }
        if version <= 96L {
          install_meta_infra_schema(tx)
        }
        if version <= 97L {
          install_org_webhook_triggers_schema(tx)
        }
        if version <= 98L {
          install_org_team_model_schema(tx)
        }
        if version <= 99L {
          install_pr_assignee_schema(tx)
        }
        if version <= 100L {
          install_team_review_and_webhook_schema(tx)
        }
        if version <= 101L {
          install_pending_review_comments_schema(tx)
        }
        if version <= 102L {
          install_repository_retention_schema(tx)
        }
        if version <= 103L {
          install_package_publishing_schema(tx)
        }
        if version <= 104L {
          install_self_service_ssh_import_schema(tx)
        }
        if version <= 105L {
          install_external_commit_status_schema(tx)
        }
        if version <= 106L {
          install_fork_pr_checks_schema(tx)
        }
        install_org_cas_and_attachments_schema(tx)
        guard tx.execute(upgrade_sql, params=[database_schema_version, version]) ==
          1 else {
          raise @domain.BadRequest(
            message="schema version changed during migration",
          )
        }
        return attribution
      }
      None => {
        for
          file in [
            "db/postgres/schema.sql", "db/postgres/time.sql", "db/postgres/objects.sql",
          ] {
          tx.batch_execute(@fs.read_file(database_asset_path(file)).text())
        }
        import_pr_evidence(tx, pr_ref_evidence)
        tx.batch_execute(preserve_reviews)
        install_sha_schema(tx)
        install_oauth_schema(tx)
        install_cas_schema(tx)
        install_xet_schema(tx)
        install_collaborator_schema(tx)
        install_rebase_approval_schema(tx)
        install_queue_batch_schema(tx)
        install_acceptance_report_schema(tx)
        install_oauth_sso_schema(tx)
        install_meta_infra_schema(tx)
        install_org_webhook_triggers_schema(tx)
        install_org_team_model_schema(tx)
        install_pr_assignee_schema(tx)
        install_team_review_and_webhook_schema(tx)
        install_pending_review_comments_schema(tx)
        install_repository_retention_schema(tx)
        install_package_publishing_schema(tx)
        install_self_service_ssh_import_schema(tx)
        install_external_commit_status_schema(tx)
        install_fork_pr_checks_schema(tx)
        install_org_cas_and_attachments_schema(tx)
        ignore(
          tx.execute(insert_moonhub_schema_sql, params=[database_schema_version]),
        )
      }
    }
    None
  })
  if counts is Some((attributed, unknown)) {
    println(
      "Schema 87 merge attribution: attributed=\{attributed}, unknown=\{unknown}",
    )
  }
  require_current_schema(pool)
}

///|
async fn install_sha_schema(tx : DbTransaction) -> Unit {
  for
    file in [
      "sha-comparisons.sql", "reviews.sql", "migrate-87-to-88.sql", "sha-checks.sql",
      "sha-history.sql",
    ] {
    tx.batch_execute(
      @fs.read_file(database_asset_path("db/postgres/" + file)).text(),
    )
  }
}

///|
async fn install_oauth_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-88-to-89.sql")).text(),
  )
}

///|
async fn install_cas_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-89-to-90.sql")).text(),
  )
}

///|
async fn install_xet_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-90-to-91.sql")).text(),
  )
}

///|
async fn install_collaborator_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-91-to-92.sql")).text(),
  )
}

///|
async fn install_rebase_approval_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-92-to-93.sql")).text(),
  )
}

///|
async fn install_queue_batch_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-93-to-94.sql")).text(),
  )
}

///|
async fn install_acceptance_report_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-94-to-95.sql")).text(),
  )
}

///|
async fn install_oauth_sso_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-95-to-96.sql")).text(),
  )
}

///|
async fn install_meta_infra_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-96-to-97.sql")).text(),
  )
}

///|
async fn install_org_webhook_triggers_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-97-to-98.sql")).text(),
  )
}

///|
async fn install_org_team_model_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-98-to-99.sql")).text(),
  )
}

///|
async fn install_pr_assignee_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-99-to-100.sql")).text(),
  )
}

///|
async fn install_team_review_and_webhook_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-100-to-101.sql")).text(),
  )
}

///|
async fn install_pending_review_comments_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-101-to-102.sql")).text(),
  )
}

///|
async fn install_repository_retention_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-102-to-103.sql")).text(),
  )
}

///|
async fn install_package_publishing_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-103-to-104.sql")).text(),
  )
}

///|
async fn install_self_service_ssh_import_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-104-to-105.sql")).text(),
  )
}

///|
async fn install_external_commit_status_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-105-to-106.sql")).text(),
  )
}

///|
async fn install_fork_pr_checks_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-106-to-107.sql")).text(),
  )
}

///|
async fn install_org_cas_and_attachments_schema(tx : DbTransaction) -> Unit {
  tx.batch_execute(
    @fs.read_file(database_asset_path("db/postgres/migrate-107-to-108.sql")).text(),
  )
}

///|
// Hash the exact rows streamed by the read-only probe. Retain the server's
// classifications in this transaction so the file cannot prescribe CI policy.
async fn frozen_pr_inventory(tx : DbTransaction) -> String {
  let identity = @fs.read_file(
    database_asset_path("db/postgres/pr-inventory-identity.sql"),
  ).text()
  let sql = @fs.read_file(
    database_asset_path("db/postgres/preflight-87-to-88.sql"),
  ).text()
  guard sql.split_once("-- BEGIN FROZEN INVENTORY") is Some((_, rest)) &&
    rest.split_once("-- END FROZEN INVENTORY") is Some((rows, _)) else {
    raise @domain.BadRequest(message="missing PR migration inventory query")
  }
  tx.batch_execute(
    "CREATE TEMP TABLE pr_inventory ON COMMIT DROP AS " + rows.to_owned(),
  )
  tx.query_one(identity).get_name("identity")
}

///|
async fn import_pr_evidence(tx : DbTransaction, evidence : String?) -> Unit {
  let sites =
    // language = SQL
    #|SELECT EXISTS (SELECT FROM repository) AS populated
  let create =
    // language = SQL
    #|CREATE TEMP TABLE verified_candidate (
    #|  repository bigint NOT NULL, mr bigint PRIMARY KEY, number bigint NOT NULL,
    #|  comparison bigint NOT NULL, generation bigint NOT NULL, head text NOT NULL,
    #|  target text NOT NULL, ancestor text NOT NULL, branch text NOT NULL,
    #|  tree text NOT NULL, candidate text NOT NULL CHECK(candidate ~ '^([0-9a-f]{40}|[0-9a-f]{64})$')
    #|) ON COMMIT DROP
  let validate =
    // language = SQL
    #|SELECT (($1::text::jsonb - 'candidates') = $2::text::jsonb
    #|  AND jsonb_typeof($1::text::jsonb->'candidates') = 'array') IS TRUE AS valid
  let load =
    // language = SQL
    #|INSERT INTO verified_candidate
    #|SELECT * FROM jsonb_populate_recordset(NULL::verified_candidate, $1::text::jsonb->'candidates')
  tx.batch_execute(create)
  if !(tx.query_one(sites).get_name("populated") : Bool) {
    tx.batch_execute(
      "CREATE TEMP TABLE pr_inventory (item json) ON COMMIT DROP",
    )
    return
  }
  guard evidence is Some(data) else {
    raise @domain.BadRequest(
      message="Existing repositories require --pr-ref-evidence. Run scripts/pr-sha-refs.py upgrade with writers stopped.",
    )
  }
  let identity = frozen_pr_inventory(tx)
  guard (
    tx.query_one(validate, params=[data, identity]).get_name("valid") : Bool) else {
    raise @domain.BadRequest(
      message="PR evidence does not match this database, schema or frozen inventory",
    )
  }
  ignore(tx.execute(load, params=[data]))
}
