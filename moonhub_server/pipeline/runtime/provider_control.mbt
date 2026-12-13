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
  tx
  .query_all(
    "SELECT w.*, (SELECT count(*) FROM pipeline_job_attempt a WHERE a.worker_id=w.id AND a.status<>'completed') AS active FROM pipeline_worker w WHERE w.provider_id=? AND (w.state NOT IN ('drained','failed') OR EXISTS (SELECT 1 FROM pipeline_job_attempt a WHERE a.worker_id=w.id AND a.status<>'completed') OR w.id IN (SELECT id FROM pipeline_worker WHERE provider_id=? ORDER BY id DESC LIMIT 100)) ORDER BY w.id",
    params=[provider_id, provider_id],
  )
  .map(worker_view)
}

///|
fn worker_view(row : @database.DbRow) -> @protocol.WorkerView raise {
  {
    id: (row.get_name("id") : Int64).to_string(),
    key: row.get_name("worker_key"),
    state: row.get_name("state"),
    draining: row.get_name("draining"),
    applied_revision: (row.get_name("applied_revision") : Int64).to_string(),
    last_seen_ms: (row.get_name("last_seen_ms") : Int64).to_string(),
    idle_since_ms: (row.get_name("idle_since_ms") : Int64).to_string(),
    active_attempts: (row.get_name("active") : Int64).to_int(),
  }
}

///|
async fn control_snapshot(
  tx : @database.DbReadSnapshot,
  row : @database.DbRow,
) -> @protocol.ProviderSnapshot {
  let id : Int64 = row.get_name("id")
  let paused : Bool = row.get_name("paused")
  let environments = provider_environments(tx, id)
  let queued : Int64 = if paused {
    0L
  } else {
    tx
    .query_one(
      (
        $|SELECT count(*) AS count FROM (
        $|  \{provider_job_candidates}
        $|  AND EXISTS (\{provider_job_route_select} LIMIT 1 OFFSET 0)
        $|) AS eligible
      ),
      params=[id, @workflow.format_version.to_int64()],
    )
    .get_name("count")
  }
  {
    environments: if environments.is_empty() {
      None
    } else {
      Some(environments)
    },
    version: 1,
    id: id.to_string(),
    mode: row.get_name("mode"),
    paused,
    config_revision: (row.get_name("config_revision") : Int64).to_string(),
    schema: @json.from_json(
      @json.parse((row.get_name("config_schema") : String)),
    ),
    config: @json.from_json(@json.parse((row.get_name("config_json") : String))),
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
fn disposable_provider_os(row : @database.DbRow) -> String? raise {
  match @json.parse((row.get_name("config_json") : String)) {
    { "execution_mode": String(mode), .. } => disposable_runner_os(mode)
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
  } else if execution_os is Some(_) {
    raise @domain.BadRequest(
      message="Disposable EC2 profiles require ASG enrollment.",
    )
  }
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let hash = @identity.hash_token(registration_token)
        let credential_hash = @identity.hash_token(request.provider_token)
        let row = tx.query_opt(
          "SELECT * FROM pipeline_provider WHERE name=? AND (token_hash=? OR registration_hash=?) AND revoked=0",
          params=[request.name, hash, hash],
        )
        guard row is Some(row) else {
          raise @domain.Unauthorized(message="Invalid provider registration.")
        }
        let id : Int64 = row.get_name("id")
        let mode : String = row.get_name("mode")
        if execution_os == Some("macos") {
          validate_macos_asg_labels(
            tx
            .query_all(
              "SELECT label FROM pipeline_provider_label WHERE provider_id=?",
              params=[id],
            )
            .map(label => label.get_name("label")),
          )
        }
        if !mode.is_empty() {
          guard mode == request.mode &&
            (row.get_name("token_hash") : String) == credential_hash &&
            (row.get_name("config_schema") : String) ==
            ToJson::to_json(request.schema).stringify() else {
            raise Conflict(
              "Provider already registered with another identity, mode or schema.",
            )
          }
          return ()
        }
        guard tx.query_opt(
            "SELECT id FROM pipeline_provider WHERE token_hash=? OR registration_hash=? UNION SELECT id FROM pipeline_worker WHERE token_hash=? UNION SELECT id FROM pipeline_job_attempt WHERE token_hash=?",
            params=[
              credential_hash, credential_hash, credential_hash, credential_hash,
            ],
          )
          is None else {
          raise Conflict("Credential already in use.")
        }
        guard tx.query_opt(
            "SELECT id FROM pipeline_job_attempt WHERE provider_id=? AND status<>'completed'",
            params=[id],
          )
          is None else {
          raise Conflict("Drain the legacy provider before registration.")
        }
        ignore(
          tx.execute(
            "UPDATE pipeline_provider SET mode=?,registration_hash=?,token_hash=?,config_schema=?,config_json=?,config_revision=1,control_status='pending' WHERE id=?",
            params=[
              request.mode,
              hash,
              credential_hash,
              ToJson::to_json(request.schema).stringify(),
              ToJson::to_json(request.defaults).stringify(),
              id,
            ],
          ),
        )
      },
      immediate=true,
    )
    client.with_read_snapshot(snapshot => {
      control_snapshot(
        snapshot,
        authenticate_provider(snapshot, request.provider_token),
      )
    })
  })
}

///|
pub async fn Coordinator::provider_control(
  self : Coordinator,
  actor : @domain.CurrentUser,
  id : Int64,
) -> ProviderControl {
  require_provider_admin(self.pool, actor)
  self.pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let row = tx.query_opt(
        "SELECT * FROM pipeline_provider WHERE id=? AND revoked=0",
        params=[id],
      )
      guard row is Some(row) else {
        raise @domain.NotFound(message="Provider not found.")
      }
      {
        linux_environments: configurable_environments(tx, row),
        environment_protocol: (row.get_name("environment_protocol") : Int64).to_int(),
        snapshot: control_snapshot(tx, row),
        observed_revision: row.get_name("observed_revision"),
        applied_revision: row.get_name("applied_revision"),
        status: row.get_name("control_status"),
      }
    })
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
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let row = tx.query_opt(
          "SELECT * FROM pipeline_provider WHERE id=? AND revoked=0",
          params=[id],
        )
        guard row is Some(row) else {
          raise @domain.NotFound(message="Provider not found.")
        }
        guard !(row.get_name("mode") : String).is_empty() else {
          raise @domain.BadRequest(
            message="Connect moonhub-runner before editing execution settings.",
          )
        }
        guard (row.get_name("config_revision") : Int64) == revision else {
          raise Conflict("Configuration changed. Reload before saving.")
        }
        let schema : Array[@protocol.ConfigField] = @json.from_json(
          @json.parse((row.get_name("config_schema") : String)),
        )
        if @protocol.validate_config(schema, config) is Some(message) {
          raise @domain.BadRequest(message~)
        }
        if (row.get_name("mode") : String) == "asg" {
          let old : Map[String, String] = @json.from_json(
            @json.parse((row.get_name("config_json") : String)),
          )
          guard config.get("execution_mode") == old.get("execution_mode") else {
            raise Conflict(
              "Changing the execution mode requires a separate provider enrollment.",
            )
          }
        }
        ignore(
          tx.execute(
            "UPDATE pipeline_provider SET config_json=?,config_revision=config_revision+1,control_status='pending' WHERE id=?",
            params=[ToJson::to_json(config).stringify(), id],
          ),
        )
      },
      immediate=true,
    )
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
  ignore(self.expire_attempts())
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let row = authenticate_provider(tx.reader(), token)
        let id : Int64 = row.get_name("id")
        guard [Some(1), Some(2)].contains(request.environment_protocol) ||
          provider_environments(tx.reader(), id).is_empty() else {
          raise Conflict(
            "This provider requires a controller with multiple-environment support.",
          )
        }
        let registered_revision : Int64 = row.get_name("config_revision")
        let now = (self.clock)()
        guard !(row.get_name("mode") : String).is_empty() &&
          applied <= observed &&
          observed <= registered_revision else {
          raise @domain.BadRequest(
            message="Invalid configuration acknowledgement.",
          )
        }
        let owner : String? = row.get_name("controller_id")
        guard owner is None ||
          owner == Some(request.controller_id) ||
          (row.get_name("controller_until_ms") : Int64) <= now else {
          raise Conflict("Another controller holds this provider lease.")
        }
        match (request.schema, request.defaults) {
          (Some(schema), Some(defaults)) => {
            if @protocol.validate_config(schema, defaults) is Some(message) {
              raise @domain.BadRequest(message~)
            }
            let old_schema : Array[@protocol.ConfigField] = @json.from_json(
              @json.parse((row.get_name("config_schema") : String)),
            )
            guard old_schema.length() <= schema.length() else {
              raise Conflict(
                "Controller schema can only append configuration fields.",
              )
            }
            for i in 0..<old_schema.length() {
              guard ToJson::to_json(old_schema[i]).stringify() ==
                ToJson::to_json(schema[i]).stringify() else {
                raise Conflict(
                  "Controller schema can only append configuration fields.",
                )
              }
            }
            if old_schema.length() < schema.length() {
              let config : Map[String, String] = @json.from_json(
                @json.parse((row.get_name("config_json") : String)),
              )
              for i in old_schema.length()..<schema.length() {
                let field = schema[i]
                guard field.name != "execution_mode" ||
                  (
                    (row.get_name("mode") : String) != "asg" &&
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
              ignore(
                tx.execute(
                  "UPDATE pipeline_provider SET config_schema=?,config_json=?,config_revision=config_revision+1,control_status='pending' WHERE id=?",
                  params=[
                    ToJson::to_json(schema).stringify(),
                    ToJson::to_json(config).stringify(),
                    id,
                  ],
                ),
              )
            }
          }
          (None, None) => ()
          _ =>
            raise @domain.BadRequest(
              message="Controller schema and defaults must be sent together.",
            )
        }
        let revision : Int64 = tx
          .query_one(
            "SELECT config_revision FROM pipeline_provider WHERE id=?",
            params=[id],
          )
          .get_name("config_revision")
        ignore(
          tx.execute(
            "UPDATE pipeline_worker SET draining=1,state='failed' WHERE provider_id=? AND last_seen_ms<? AND state NOT IN ('drained','failed') AND NOT EXISTS (SELECT 1 FROM pipeline_job_attempt a WHERE a.worker_id=pipeline_worker.id AND a.status<>'completed')",
            params=[id, now - 180000L],
          ),
        )
        ignore(
          tx.execute(
            "UPDATE pipeline_provider SET controller_id=?,controller_until_ms=?,last_seen_ms=?,observed_revision=?,applied_revision=?,control_status=?,environment_protocol=? WHERE id=?",
            params=[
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
            ],
          ),
        )
      },
      immediate=true,
    )
    client.with_read_snapshot(snapshot => {
      control_snapshot(snapshot, authenticate_provider(snapshot, token))
    })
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
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let parent = authenticate_provider(tx.reader(), token)
        let id : Int64 = parent.get_name("id")
        guard !(parent.get_name("mode") : String).is_empty() else {
          raise @domain.BadRequest(message="Not a managed provider.")
        }
        let hash = @identity.hash_token(request.token)
        if tx.query_opt(
            "SELECT token_hash FROM pipeline_worker WHERE provider_id=? AND worker_key=?",
            params=[id, request.key],
          )
          is Some(existing) {
          guard (existing.get_name("token_hash") : String) == hash else {
            raise Conflict("Worker key already registered.")
          }
        } else {
          guard tx.query_opt(
              "SELECT id FROM pipeline_provider WHERE token_hash=? OR registration_hash=? UNION SELECT id FROM pipeline_worker WHERE token_hash=? UNION SELECT id FROM pipeline_job_attempt WHERE token_hash=?",
              params=[hash, hash, hash, hash],
            )
            is None else {
            raise Conflict("Credential already in use.")
          }
          let now = (self.clock)()
          ignore(
            tx.execute(
              "INSERT INTO pipeline_worker(provider_id,worker_key,token_hash,last_seen_ms,idle_since_ms) VALUES(?,?,?,?,?)",
              params=[id, request.key, hash, now, now],
            ),
          )
        }
        worker_view(
          tx.query_one(
            "SELECT w.*, (SELECT count(*) FROM pipeline_job_attempt a WHERE a.worker_id=w.id AND a.status<>'completed') AS active FROM pipeline_worker w WHERE w.provider_id=? AND w.worker_key=?",
            params=[id, request.key],
          ),
        )
      },
      immediate=true,
    )
  })
}

///|
async fn authenticate_worker(
  tx : @database.DbTransaction,
  token : String,
) -> @database.DbRow {
  check_token(token)
  let row = tx.query_opt(
    "SELECT w.*, p.paused,p.revoked,p.config_revision,p.config_json,p.mode AS provider_mode, EXISTS (SELECT 1 FROM pipeline_provider_label l WHERE l.provider_id=p.id AND l.label='windows') AS windows_provider FROM pipeline_worker w JOIN pipeline_provider p ON p.id=w.provider_id WHERE w.token_hash=? AND p.revoked=0",
    params=[@identity.hash_token(token)],
  )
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
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let row = authenticate_worker(tx, token)
        let id : Int64 = row.get_name("id")
        let revision : Int64 = row.get_name("config_revision")
        let environments = provider_environments(
          tx.reader(),
          (row.get_name("provider_id") : Int64),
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
            (row.get_name("provider_id") : Int64),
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
                  tx.query_opt(
                    "SELECT 1 FROM pipeline_provider_environment WHERE id=? AND provider_id=? AND current_environment_id IS NOT NULL",
                    params=[
                      parse_protocol_int64(id, "Invalid environment identity."),
                      (row.get_name("provider_id") : Int64),
                    ],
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
        let active = tx.query_opt(
            "SELECT id FROM pipeline_job_attempt WHERE worker_id=? AND status<>'completed'",
            params=[id],
          )
          is Some(_)
        guard !active || ["busy", "failed"].contains(request.state) else {
          raise Conflict("Worker still has an active task.")
        }
        let old_state : String = row.get_name("state")
        let draining : Bool = row.get_name("draining")
        guard !["failed", "drained"].contains(old_state) ||
          request.state == old_state else {
          raise Conflict("Worker is terminal.")
        }
        let now = (self.clock)()
        // Prepared VMs and Windows workspace volumes remain owned while idle.
        // Wait for their workers to explicitly acknowledge resource cleanup.
        // Linux Docker/ASG workers retain the legacy ready acknowledgement.
        let state = if draining &&
          request.state == "ready" &&
          (row.get_name("provider_mode") : String) != "tart" &&
          disposable_provider_os(row) != Some("macos") &&
          !(row.get_name("windows_provider") : Bool) {
          "drained"
        } else {
          request.state
        }
        let idle = if old_state != "ready" && state == "ready" {
          now
        } else {
          (row.get_name("idle_since_ms") : Int64)
        }
        ignore(
          tx.execute(
            "UPDATE pipeline_worker SET state=?,last_seen_ms=?,applied_revision=?,idle_since_ms=?,environment_protocol=?,prepared_environments_json=? WHERE id=?",
            params=[
              state,
              now,
              applied,
              idle,
              protocol.to_int64(),
              ToJson::to_json(prepared).stringify(),
              id,
            ],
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
          provider_id: (row.get_name("provider_id") : Int64).to_string(),
          worker_id: id.to_string(),
          paused: row.get_name("paused"),
          draining,
          config_revision: revision.to_string(),
          isolation_revision: Some(
            (row.get_name("isolation_revision") : Int64).to_string(),
          ),
          config: @json.from_json(
            @json.parse((row.get_name("config_json") : String)),
          ),
        }
      },
      immediate=true,
    )
  })
}

///|
pub async fn Coordinator::drain_worker(
  self : Coordinator,
  token : String,
  worker_id : Int64,
) -> Unit {
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let parent = authenticate_provider(tx.reader(), token)
        let id : Int64 = parent.get_name("id")
        guard tx.execute(
            "UPDATE pipeline_worker SET draining=1 WHERE id=? AND provider_id=?",
            params=[worker_id, id],
          ) ==
          1 else {
          raise @domain.NotFound(message="Worker not found.")
        }
      },
      immediate=true,
    )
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
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let parent = authenticate_provider(tx.reader(), token)
        guard (parent.get_name("mode") : String) == "asg" &&
          disposable_provider_os(parent) is Some(_) &&
          (parent.get_name("controller_id") : String) == controller_id &&
          (parent.get_name("controller_until_ms") : Int64) > (self.clock)() &&
          (parent.get_name("config_revision") : Int64) == revision else {
          raise Conflict(
            "CI isolation acknowledgement is stale or unauthorized.",
          )
        }
        guard tx.execute(
            "UPDATE pipeline_worker SET isolation_revision=? WHERE id=? AND provider_id=? AND draining=0 AND state NOT IN ('failed','drained') AND NOT EXISTS (SELECT 1 FROM pipeline_job_attempt WHERE worker_id=pipeline_worker.id)",
            params=[revision, worker_id, (parent.get_name("id") : Int64)],
          ) ==
          1 else {
          raise Conflict("CI worker has already been used or retired.")
        }
      },
      immediate=true,
    )
  })
}

///|
async fn next_historical_environment(
  tx : @database.DbTransaction,
  provider_id : Int64,
  after : Int64?,
) -> @environment.Profile? {
  let row = tx.query_opt(
    (
      $|SELECT e.id, e.environment_json
      $|FROM (\{provider_job_candidates}) queued
      $|JOIN pipeline_provider_environment e ON e.provider_id=? AND e.current_environment_id IS NOT NULL
      $|WHERE EXISTS (
      $|  SELECT 1 FROM pipeline_provider_job_routing route
      $|  WHERE route.provider_id=e.provider_id AND route.job_id=queued.id AND route.environment_id=e.id
      $|  LIMIT 1 OFFSET 0
      $|)
      $|ORDER BY CASE WHEN CAST(? AS BIGINT)<0 THEN queued.id ELSE CASE WHEN e.id>? THEN 0 ELSE 1 END END, e.id
      $|LIMIT 1
    ),
    params=[
      provider_id,
      @workflow.format_version.to_int64(),
      provider_id,
      after.unwrap_or(-1L),
      after.unwrap_or(-1L),
    ],
  )
  row.map(row => {
    id: (row.get_name("id") : Int64).to_string(),
    environment: @json.from_json(
      @json.parse((row.get_name("environment_json") : String)),
    ),
    is_default: false,
  })
}
