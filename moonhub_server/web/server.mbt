///|
pub async fn serve(config : Config) -> Unit {
  let started_minute = @env.now().reinterpret_as_int64() / 60000L
  let diff_executor = diff_executor_from_env(observe=event => {
    println(event.stringify())
  })
  @signal.set_global_cancellation_signals([SIGINT, SIGTERM])
  let executable = @env.args()[0]
  let git_hook_binary = if @config.env_value("MOONHUB_BIN") is Some(binary) {
    binary
  } else if executable.contains("/") {
    @fs.realpath(executable) catch {
      _ => "/usr/local/bin/moonhub"
    }
  } else {
    "/usr/local/bin/moonhub"
  }
  let diff_enabled = @config.env_value("MOONHUB_WEB_MOONDIFF").unwrap_or("true") !=
    "false"
  @async.with_task_group(group => {
    @identity.configure_password_worker(git_hook_binary, group)
    group.add_defer(() => @identity.close_password_worker())
    @storage.configure_s3_bridge_pool(group)
    group.add_defer(() => @storage.close_s3_bridge_pool())
    if diff_enabled {
      start_diff_pool(diff_executor, group)
    }
    let pool = @database.open_configured_database(group)
    group.add_defer(() => pool.close())
    @database.require_current_schema(pool)
    @repository.start_repository_cleanup_worker(pool, config.root, group)
    @repository.start_repository_maintenance_worker(pool, config.root, group)
    @attachments.start_cleanup_worker(pool, config.root, group)
    @identity.ensure_root_invitation(pool, config.root_user)
    @mail.start_mail_worker(pool, group)
    @webhooks.start_worker(pool, config.root, webhook_policy(), group)
    let import_config = @repository.repo_import_config_from_env()
    let mirror_config = @repository.mirror_config_from_env()
    @repository.start_mirror_worker(pool, config.root, mirror_config, group)
    let addresses = @repository.ssh_address_config_from_env()
    @repository.start_repository_worker(
      pool,
      config.root,
      import_config,
      group,
      addresses~,
      mirror_config~,
    )
    @collaboration.start_merge_worker(
      pool,
      config.root,
      group,
      on_queue_group=@pipeline.wake_ref_event_worker,
    )
    @collaboration.start_merge_comparison_worker(
      pool,
      config.root,
      group,
      request_run_cancellation=@pipeline.request_merge_check_run_cancellation,
    )
    let oidc = if @config.env_value("MOONHUB_OIDC_CONFIG") is Some(path) {
      Some(
        @oidc.OidcIssuer::load(
          path,
          node=@config.env_value("MOONHUB_OIDC_NODE").unwrap_or("node"),
        ),
      )
    } else {
      None
    }
    let human_oidc = if @config.env_value("MOONHUB_HUMAN_OIDC_CONFIG")
      is Some(path) {
      Some(
        @identity.HumanOidcSigner::load(
          path,
          node=@config.env_value("MOONHUB_OIDC_NODE").unwrap_or("node"),
        ),
      )
    } else {
      None
    }
    let storage = if @config.env_value("MOONHUB_STORAGE_CONFIG") is Some(path) {
      Some(
        @storage.Config::load(
          path,
          node=@config.env_value("MOONHUB_STORAGE_NODE").unwrap_or("node"),
          helper=@config.env_value("MOONHUB_S3_HELPER").unwrap_or(
            "moonhub_server/storage/s3/bridge.mjs",
          ),
        ),
      )
    } else {
      None
    }
    let releases = @releases.Service::new(pool, config.root, storage?)
    let cas_service = @cas.Service::new(pool, config.root, storage?)
    let release_origin = @config.env_value("MOONHUB_RELEASE_ORIGIN").unwrap_or(
      "",
    )
    if !release_origin.is_empty() {
      guard release_origin.has_prefix("https://") &&
        !release_origin.has_suffix("/") &&
        !release_origin[8:].contains("/") &&
        !release_origin.contains("@") &&
        !release_origin.contains("?") &&
        !release_origin.contains("#") else {
        raise @domain.BadRequest(
          message="MOONHUB_RELEASE_ORIGIN requires an HTTPS origin",
        )
      }
    }
    let git_https_origin = @config.env_value("MOONHUB_GIT_HTTPS_ORIGIN").map(origin => {
      let invalid = @domain.BadRequest(
        message="MOONHUB_GIT_HTTPS_ORIGIN requires an HTTPS origin",
      )
      guard origin.strip_prefix("https://") is Some(authority) &&
        !authority.is_empty() &&
        authority
        .iter()
        .all(ch => {
          ch.is_ascii_alphabetic() ||
          ch.is_ascii_digit() ||
          ".-:[]".contains(ch.to_string())
        }) else {
        raise invalid
      }
      origin
    })
    group.spawn_bg(no_wait=true, () => {
      for ;; {
        releases.cleanup() catch {
          _ => println("release cleanup failed; will retry")
        }
        @async.sleep(60000)
      }
    })
    let coordinator = @runtime.Coordinator::new(pool, storage?)
    let results = @results.Service::new(pool, storage?)
    let oidc_service = @oidc.Service::new(pool, oidc?)
    coordinator.start_lease_worker(group)
    group.spawn_bg(no_wait=true, () => {
      for ;; {
        ignore(cas_service.run_gc_once()) catch {
          _ => println("CAS GC failed; will retry")
        }
        @async.sleep(300000)
      }
    })
    group.spawn_bg(no_wait=true, () => {
      for ;; {
        results.cleanup_artifacts(config.root) catch {
          _ => println("artifact cleanup failed; will retry")
        }
        ignore(@runtime.process_repository_ref_garbage(pool, config.root)) catch {
          _ => println("repository ref cleanup failed; will retry")
        }
        @async.sleep(60000)
      }
    })
    group.spawn_bg(no_wait=true, () => {
      for ;; {
        ignore(@identity.cleanup_expired_device_codes(pool)) catch {
          _ => println("device code cleanup failed; will retry")
        }
        @async.sleep(300000)
      }
    })
    let (schedule_epoch, schedule_membership, schedule_scan_path) = join_schedule_epoch(
      config.root,
      started_minute,
    )
    group.add_defer(() => schedule_membership.close())
    group.spawn_bg(no_wait=true, () => {
      for ;; {
        try {
          if @gitops.try_file_lock(schedule_scan_path) is Some(scan) {
            defer scan.close()
            @pipeline.run_due_schedules(
              pool,
              config.root,
              started_minute=schedule_epoch,
            )
          }
        } catch {
          err if @async.is_being_cancelled() => raise err
          _ => println("scheduled workflow scan failed; will retry")
        }
        @async.sleep(15000)
      }
    })
    @pipeline.start_ref_event_worker(pool, config.root, group)
    @pipeline.start_merge_checks_worker(pool, config.root, group)
    let custom = [
      @moonback.Config::custom(@web_context.pipeline_results_key, results),
      @moonback.Config::custom(@web_context.pipeline_oidc_key, oidc_service),
      @moonback.Config::custom(@web_context.human_oidc_signer_key, human_oidc),
      @moonback.Config::custom(@web_context.release_service_key, releases),
      @moonback.Config::custom(@web_context.cas_service_key, cas_service),
      @moonback.Config::custom(@web_context.release_origin_key, release_origin),
      @moonback.Config::custom(
        @web_context.git_hook_binary_key, git_hook_binary,
      ),
      @moonback.Config::custom(
        @web_context.git_https_origin_key, git_https_origin,
      ),
      @moonback.Config::custom(@web_context.diff_executor_key, diff_executor),
      @moonback.Config::custom(@web_context.diff_enabled_key, diff_enabled),
      @moonback.Config::custom(
        @web_context.pipeline_coordinator_key, coordinator,
      ),
      @moonback.Config::custom(@web_context.config_root, config.root),
      @moonback.Config::custom(
        @web_context.config_assets_root,
        config.assets_root,
      ),
      @moonback.Config::custom(@web_context.config_db_pool, pool),
      @moonback.Config::custom(@web_context.config_mirror, mirror_config),
      @moonback.Config::custom(@web_context.config_ssh_addresses, addresses),
    ]
    if import_config is Some(config) {
      custom.push(
        @moonback.Config::custom(@web_context.config_repo_import, config),
      )
    }
    let app = @moonback.App(app_module, config=Config(custom~))
    defer app.close()
    let listener = @moonback.listen(host=config.host, port=config.port)
    println(
      "moonhub serving \{config.root} at http://\{config.host}:\{config.port}",
    )
    app.serve(listener)
  })
}
