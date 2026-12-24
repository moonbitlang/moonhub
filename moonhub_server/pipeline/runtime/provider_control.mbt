///|
pub struct ProviderControl {
  linux_environments : Bool
  environment_protocol : Int32
  snapshot : @protocol.ProviderSnapshot
  observed_revision : Int64
  applied_revision : Int64
  status : String
}

///|
async fn worker_views(
  tx : @database.DbReadSnapshot,
  provider_id : Int64,
) -> Array[@protocol.WorkerView] {
  @queries.workers(tx, provider_id).map(worker_view)
}

///|
fn worker_view(row : @queries.WorkerViewRecord) -> @protocol.WorkerView {
  {
    id: (row.id : Int64).to_string(),
    key: row.worker_key,
    state: row.state,
    draining: row.draining,
    applied_revision: (row.applied_revision : Int64).to_string(),
    last_seen_ms: (row.last_seen_ms : Int64).to_string(),
    idle_since_ms: (row.idle_since_ms : Int64).to_string(),
    active_attempts: (row.active : Int64).to_int(),
  }
}

///|
async fn control_snapshot(
  tx : @database.DbReadSnapshot,
  row : @queries.ProviderRecord,
) -> @protocol.ProviderSnapshot {
  let id : Int64 = row.id
  let paused : Bool = row.paused
  let environments = provider_environments(tx, id)
  let queued : Int64 = if paused {
    0L
  } else {
    @queries.queued_job_count(tx, id, @workflow.format_version.to_int64())
  }
  {
    environments: if environments.is_empty() {
      None
    } else {
      Some(environments)
    },
    version: 1,
    id: id.to_string(),
    mode: row.mode,
    paused,
    config_revision: (row.config_revision : Int64).to_string(),
    schema: row.schema(),
    config: row.settings.values(),
    queued_jobs: queued.to_int(),
    workers: worker_views(tx, id),
  }
}

///|
fn disposable_runner_os(mode : String) -> String? {
  match mode {
    "linux-ci" => Some("linux")
    "windows-vm" => Some("windows")
    "macos-vm" => Some("macos")
    _ => None
  }
}

///|
pub async fn Coordinator::register_runner(
  self : Coordinator,
  registration_token : String,
  request : @protocol.RegisterProviderRequest,
) -> @protocol.ProviderSnapshot {
  check_version(request.version)
  check_token(registration_token)
  check_token(request.provider_token)
  guard @domain.valid_segment(request.mode) &&
    request.mode.length() <= 32 &&
    @domain.valid_segment(request.name) else {
    raise @domain.BadRequest(message="Invalid provider mode or name.")
  }
  guard registration_token != request.provider_token else {
    raise @domain.BadRequest(
      message="Registration and provider credentials must differ.",
    )
  }
  if @protocol.validate_config(request.schema, request.defaults)
    is Some(message) {
    raise @domain.BadRequest(message~)
  }
  let execution_mode = request.defaults.get("execution_mode")
  let execution_os = execution_mode.bind(disposable_runner_os)
  if request.mode == "asg" {
    guard execution_mode is Some(mode) &&
      execution_os is Some(_) &&
      request.schema.any(field => {
        field.name == "execution_mode" &&
        field.kind == "choice" &&
        field.required &&
        field.choices == [mode]
      }) else {
      raise @domain.BadRequest(
        message="A disposable Linux, Windows or macOS VM profile is required at ASG enrollment.",
      )
    }
  } else if request.mode == "tart" {
    guard execution_mode is None else {
      raise @domain.BadRequest(
        message="Local Tart providers use their local VM profile.",
      )
    }
  } else if request.mode == "vm" {
    guard execution_mode == Some("linux-vm") &&
      request.schema.any(field => {
        field.name == "execution_mode" &&
        field.kind == "choice" &&
        field.required &&
        field.choices == ["linux-vm"]
      }) else {
      raise @domain.BadRequest(
        message="Persistent VM providers require the Linux VM execution profile.",
      )
    }
  } else {
    raise @domain.BadRequest(
      message="Unsupported provider mode. Enroll persistent Linux VM providers with vm or disposable EC2 profiles with ASG.",
    )
  }
  self.pool.with_transaction(tx => {
    tx.lock(ProviderSet)
    let hash = @identity.hash_token(registration_token)
    let credential_hash = @identity.hash_token(request.provider_token)
    tx.lock_all(exclusive=[
      RunnerCredential(hash),
      RunnerCredential(credential_hash),
    ])
    let row = @queries.registration_provider(tx, request.name, hash)
    guard row is Some(row) else {
      raise @domain.Unauthorized(message="Invalid provider registration.")
    }
    let id : Int64 = row.id
    let mode : String = row.mode
    if execution_os == Some("macos") {
      validate_macos_asg_labels(
        @queries.provider_labels(tx, id).map(label => label.label),
      )
    }
    if !mode.is_empty() {
      guard mode == request.mode &&
        (row.token_hash : String) == credential_hash &&
        row.matches_schema(request.schema) else {
        raise Conflict(
          "Provider already registered with another identity, mode or schema.",
        )
      }
      return ()
    }
    guard @queries.unused_credentials(tx, credential_hash) else {
      raise Conflict("Credential already in use.")
    }
    guard @queries.active_attempt(tx, id) is None else {
      raise Conflict("Drain the legacy provider before registration.")
    }
    ignore(
      @queries.register_controller(
        tx,
        request.mode,
        hash,
        credential_hash,
        request.schema,
        request.defaults,
        id,
      ),
    )
  })
  self.pool.with_read_snapshot(snapshot => {
    control_snapshot(
      snapshot,
      authenticate_provider(snapshot, request.provider_token),
    )
  })
}

///|
pub async fn Coordinator::provider_control(
  self : Coordinator,
  actor : @domain.CurrentUser,
  id : Int64,
) -> ProviderControl {
  require_provider_admin(self.pool, actor)
  self.pool.with_read_snapshot(tx => {
    let row = @queries.control_provider(tx, id)
    guard row is Some(row) else {
      raise @domain.NotFound(message="Provider not found.")
    }
    {
      linux_environments: configurable_environments(tx, row),
      environment_protocol: (row.environment_protocol : Int64).to_int(),
      snapshot: control_snapshot(tx, row),
      observed_revision: row.observed_revision,
      applied_revision: row.applied_revision,
      status: row.control_status,
    }
  })
}

///|
pub async fn Coordinator::save_provider_config(
  self : Coordinator,
  actor : @domain.CurrentUser,
  id : Int64,
  revision : Int64,
  config : Map[String, String],
) -> Unit {
  require_provider_admin(self.pool, actor)
  self.pool.with_transaction(tx => {
    let row = @queries.configured_provider(tx, id)
    guard row is Some(row) else {
      raise @domain.NotFound(message="Provider not found.")
    }
    guard !(row.mode : String).is_empty() else {
      raise @domain.BadRequest(
        message="Connect moonhub-runner before editing execution settings.",
      )
    }
    guard (row.config_revision : Int64) == revision else {
      raise Conflict("Configuration changed. Reload before saving.")
    }
    let schema : Array[@protocol.ConfigField] = row.schema()
    if @protocol.validate_config(schema, config) is Some(message) {
      raise @domain.BadRequest(message~)
    }
    if ["asg", "vm"].contains((row.mode : String)) {
      let old : Map[String, String] = row.settings.values()
      guard config.get("execution_mode") == old.get("execution_mode") else {
        raise Conflict(
          "Changing the execution mode requires a separate provider enrollment.",
        )
      }
    }
    ignore(@queries.update_configuration(tx, config, id))
  })
}

///|
pub async fn Coordinator::sync_provider(
  self : Coordinator,
  token : String,
  request : @protocol.ProviderSyncRequest,
) -> @protocol.ProviderSnapshot {
  check_version(request.version)
  guard request.environment_protocol is None ||
    [Some(1), Some(2)].contains(request.environment_protocol) else {
    raise @domain.BadRequest(message="Unsupported environment protocol.")
  }
  guard @domain.valid_segment(request.controller_id) &&
    request.controller_id.length() <= 64 &&
    ["pending", "applied", "failed", "replacing"].contains(request.status) else {
    raise @domain.BadRequest(message="Invalid controller state.")
  }
  let observed = parse_protocol_int64(
    request.observed_revision,
    "Invalid observed revision.",
  )
  let applied = parse_protocol_int64(
    request.applied_revision,
    "Invalid applied revision.",
  )
  check_token(token)
  match @queries.runner_role(self.pool, @identity.hash_token(token)) {
    Some(Controller) => ()
    Some(Standalone) =>
      raise @domain.BadRequest(message="Invalid configuration acknowledgement.")
    _ => raise @domain.Unauthorized(message="invalid runner credentials")
  }
  ignore(self.expire_attempts())
  self.advance_all_runs()
  self.pool.with_transaction(tx => {
    @queries.lock_provider_credentials(tx, @identity.hash_token(token))
    let row = authenticate_provider(tx.reader(), token)
    let id : Int64 = row.id
    guard [Some(1), Some(2)].contains(request.environment_protocol) ||
      provider_environments(tx.reader(), id).is_empty() else {
      raise Conflict(
        "This provider requires a controller with multiple-environment support.",
      )
    }
    let registered_revision : Int64 = row.config_revision
    let now = (self.clock)()
    guard !(row.mode : String).is_empty() &&
      applied <= observed &&
      observed <= registered_revision else {
      raise @domain.BadRequest(message="Invalid configuration acknowledgement.")
    }
    let owner : String? = row.controller_id
    guard owner is None ||
      owner == Some(request.controller_id) ||
      (row.controller_until_ms : Int64) <= now else {
      raise Conflict("Another controller holds this provider lease.")
    }
    match (request.schema, request.defaults) {
      (Some(schema), Some(defaults)) => {
        if @protocol.validate_config(schema, defaults) is Some(message) {
          raise @domain.BadRequest(message~)
        }
        let old_schema : Array[@protocol.ConfigField] = row.schema()
        let retired_launch_template_field = (row.mode : String) == "asg" &&
          schema.any(field => field.name == "instance_type") &&
          old_schema.any(field => field.name == "template_version") &&
          !schema.any(field => field.name == "template_version")
        let retired_linux_runner_image_field = (row.mode : String) == "asg" &&
          defaults.get("execution_mode").bind(disposable_runner_os) ==
          Some("linux") &&
          old_schema.any(field => field.name == "runner_image") &&
          !schema.any(field => field.name == "runner_image")
        let saved_config : Map[String, String] = row.settings.values()
        let retired_fields = if retired_launch_template_field {
          if retired_linux_runner_image_field {
            ["template_version", "runner_image"]
          } else {
            ["template_version"]
          }
        } else if retired_linux_runner_image_field {
          ["runner_image"]
        } else {
          []
        }
        let compatible_old_schema = old_schema.filter(field => {
          !retired_fields.contains(field.name)
        })
        guard compatible_old_schema.length() <= schema.length() else {
          raise Conflict(
            "Controller schema can only append configuration fields.",
          )
        }
        for i in 0..<compatible_old_schema.length() {
          guard ToJson::to_json(compatible_old_schema[i]).stringify() ==
            ToJson::to_json(schema[i]).stringify() else {
            raise Conflict(
              "Controller schema can only append configuration fields.",
            )
          }
        }
        if compatible_old_schema.length() < schema.length() ||
          !retired_fields.is_empty() {
          let config : Map[String, String] = saved_config
          for field in retired_fields {
            config.remove(field)
          }
          for i in compatible_old_schema.length()..<schema.length() {
            let field = schema[i]
            guard field.name != "execution_mode" ||
              (
                (row.mode : String) != "asg" &&
                defaults.get(field.name).bind(disposable_runner_os) is None
              ) else {
              raise Conflict(
                "A disposable VM profile must be set at ASG enrollment.",
              )
            }
            config[field.name] = defaults.get(field.name).unwrap_or("")
          }
          if @protocol.validate_config(schema, config) is Some(message) {
            raise @domain.BadRequest(message~)
          }
          ignore(@queries.publish_configuration(tx, schema, config, id))
        }
      }
      (None, None) => ()
      _ =>
        raise @domain.BadRequest(
          message="Controller schema and defaults must be sent together.",
        )
    }
    let revision : Int64 = @queries.config_revision(tx, id)
    ignore(@queries.drain_stale_workers(tx, id, now - 180000L))
    ignore(
      @queries.sync_controller(
        tx,
        request.controller_id,
        now + 60000L,
        now,
        observed,
        applied,
        if observed < revision {
          "pending"
        } else {
          request.status
        },
        request.environment_protocol.unwrap_or(0).to_int64(),
        id,
      ),
    )
    // A zero-standby controller cannot rely on a worker claim to expose demand.
  })
  self.pool.with_read_snapshot(snapshot => {
    control_snapshot(snapshot, authenticate_provider(snapshot, token))
  })
}

///|
pub async fn Coordinator::register_worker(
  self : Coordinator,
  token : String,
  request : @protocol.WorkerRegistration,
) -> @protocol.WorkerView {
  check_version(request.version)
  check_token(request.token)
  guard @domain.valid_segment(request.key) && request.key.length() <= 100 else {
    raise @domain.BadRequest(message="Invalid worker key.")
  }
  self.pool.with_transaction(tx => {
    let hash = @identity.hash_token(request.token)
    tx.lock(RunnerCredential(hash))
    @queries.lock_provider_credentials(tx, @identity.hash_token(token))
    let parent = authenticate_provider(tx.reader(), token)
    let id : Int64 = parent.id
    guard !(parent.mode : String).is_empty() else {
      raise @domain.BadRequest(message="Not a managed provider.")
    }
    if @queries.worker_key(tx, id, request.key) is Some(existing) {
      guard (existing.token_hash : String) == hash else {
        raise Conflict("Worker key already registered.")
      }
    } else {
      guard @queries.unused_credentials(tx, hash) else {
        raise Conflict("Credential already in use.")
      }
      let now = (self.clock)()
      ignore(@queries.register_worker(tx, id, request.key, hash, now))
    }
    worker_view(@queries.worker_view(tx, id, request.key))
  })
}

///|
async fn authenticate_worker(
  tx : @database.DbTransaction,
  token : String,
) -> @queries.WorkerRecord {
  check_token(token)
  let row = @queries.worker_by_token(tx, @identity.hash_token(token))
  guard row is Some(row) else {
    raise @domain.Unauthorized(message="Invalid worker credentials.")
  }
  row
}

///|
pub async fn Coordinator::sync_worker(
  self : Coordinator,
  token : String,
  request : @protocol.WorkerSyncRequest,
) -> @protocol.WorkerSnapshot {
  check_version(request.version)
  guard ["starting", "ready", "busy", "drained", "failed"].contains(
    request.state,
  ) else {
    raise @domain.BadRequest(message="Invalid worker state.")
  }
  let applied = parse_protocol_int64(
    request.applied_revision,
    "Invalid worker revision.",
  )
  let historical_after = request.historical_environment_after.map(value => {
    parse_protocol_int64(value, "Invalid historical environment cursor.")
  })
  self.pool.with_transaction(tx => {
    @queries.lock_provider_credentials(tx, @identity.hash_token(token))
    let row = authenticate_worker(tx, token)
    let id : Int64 = row.id
    let revision : Int64 = row.config_revision
    let environments = provider_environments(
      tx.reader(),
      (row.provider_id : Int64),
    )
    guard applied <= revision else {
      raise @domain.BadRequest(message="Unknown worker revision.")
    }
    let protocol = request.environment_protocol.unwrap_or(1)
    guard protocol == 1 || protocol == 2 else {
      raise @domain.BadRequest(message="Unsupported environment protocol.")
    }
    let historical = if protocol == 2 {
      next_historical_environment(
        tx,
        (row.provider_id : Int64),
        historical_after,
      )
    } else {
      None
    }
    let prepared = request.environments.unwrap_or([])
    guard prepared.length() <= (if protocol == 2 { 9 } else { 8 }) &&
      prepared.all(id => {
        @protocol.parse_decimal(id) is Some(value) && value > 0L
      }) else {
      raise @domain.BadRequest(message="Invalid prepared environments.")
    }
    if request.state == "ready" &&
      applied == revision &&
      !environments.is_empty() {
      let seen : Map[String, Bool] = Map([])
      for id in prepared {
        seen[id] = true
      }
      let complete = seen.length() == prepared.length() &&
        environments.all(profile => prepared.contains(profile.id))
      let mut valid = complete
      if complete {
        for id in prepared {
          if !environments.any(profile => profile.id == id) &&
            (
              protocol != 2 ||
              @queries.has_environment(
                tx,
                parse_protocol_int64(id, "Invalid environment identity."),
                (row.provider_id : Int64),
              )
              is None
            ) {
            valid = false
            break
          }
        }
      }
      guard valid &&
        prepared.length() <=
        environments.length() + (if protocol == 2 { 1 } else { 0 }) else {
        raise Conflict(
          "Prepare every current environment and at most one historical environment before reporting readiness.",
        )
      }
    }
    let active = @queries.worker_busy(tx, id) is Some(_)
    guard !active || ["busy", "failed"].contains(request.state) else {
      raise Conflict("Worker still has an active task.")
    }
    let old_state : String = row.state
    let draining : Bool = row.draining
    guard !["failed", "drained"].contains(old_state) ||
      request.state == old_state else {
      raise Conflict("Worker is terminal.")
    }
    let now = (self.clock)()
    // Prepared VMs and Windows workspace volumes remain owned while idle.
    // Wait for their workers to explicitly acknowledge resource cleanup.
    // Linux Docker/ASG workers retain the legacy ready acknowledgement.
    let persistent_linux_vm = (row.provider_mode : String) == "vm" &&
      row.settings.execution_mode() == Some("linux-vm")
    let state = if draining &&
      request.state == "ready" &&
      (row.provider_mode : String) != "tart" &&
      row.settings.execution_mode().bind(disposable_runner_os) != Some("macos") &&
      !(row.windows_provider : Bool) &&
      !persistent_linux_vm {
      "drained"
    } else {
      request.state
    }
    let idle = if old_state != "ready" && state == "ready" {
      now
    } else {
      (row.idle_since_ms : Int64)
    }
    ignore(
      @queries.sync_worker(
        tx,
        state,
        now,
        applied,
        idle,
        protocol.to_int64(),
        prepared,
        id,
      ),
    )
    {
      historical_environment_after: request.historical_environment_after,
      historical_environment: historical,
      environments: if environments.is_empty() {
        None
      } else {
        Some(environments)
      },
      version: 1,
      provider_id: (row.provider_id : Int64).to_string(),
      worker_id: id.to_string(),
      paused: row.paused,
      draining,
      config_revision: revision.to_string(),
      isolation_revision: Some((row.isolation_revision : Int64).to_string()),
      config: row.settings.values(),
    }
  })
}

///|
pub async fn Coordinator::drain_worker(
  self : Coordinator,
  token : String,
  worker_id : Int64,
) -> Unit {
  self.pool.with_transaction(tx => {
    @queries.lock_provider_credentials(tx, @identity.hash_token(token))
    let parent = authenticate_provider(tx.reader(), token)
    let id : Int64 = parent.id
    guard @queries.drain_worker(tx, worker_id, id) == 1 else {
      raise @domain.NotFound(message="Worker not found.")
    }
  })
}

///|
pub async fn Coordinator::arm_ci_worker(
  self : Coordinator,
  token : String,
  controller_id : String,
  worker_id : Int64,
  revision : Int64,
) -> Unit {
  self.pool.with_transaction(tx => {
    @queries.lock_provider_credentials(tx, @identity.hash_token(token))
    let parent = authenticate_provider(tx.reader(), token)
    guard (parent.mode : String) == "asg" &&
      parent.settings.execution_mode().bind(disposable_runner_os) is Some(_) &&
      parent.controller_id == Some(controller_id) &&
      (parent.controller_until_ms : Int64) > (self.clock)() &&
      (parent.config_revision : Int64) == revision else {
      raise Conflict("CI isolation acknowledgement is stale or unauthorized.")
    }
    guard @queries.isolate_worker(tx, revision, worker_id, (parent.id : Int64)) ==
      1 else {
      raise Conflict("CI worker has already been used or retired.")
    }
  })
}

///|
async fn next_historical_environment(
  tx : @database.DbTransaction,
  provider_id : Int64,
  after : Int64?,
) -> @environment.Profile? {
  let row = @queries.queued_environment(
    tx,
    provider_id,
    @workflow.format_version.to_int64(),
    after.unwrap_or(-1L),
  )
  row.map(row => {
    id: (row.id : Int64).to_string(),
    environment: row.environment,
    is_default: false,
  })
}
