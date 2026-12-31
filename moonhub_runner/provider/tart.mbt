///|
let mac_guest_version = 2

///|
priv struct MacGuestHealth {
  version : Int32
  os : String
  arch : String
  clean : Bool
  administrator : Bool?
  assignment_version : Int32
  capabilities : Array[String]
  runtime : Int32
  product_version : String?
}

///|
impl @json.FromJson for MacGuestHealth with fn from_json(json, path) {
  guard json is Object(fields) else {
    raise @json.JsonDecodeError((path, "expected Mac guest health response"))
  }
  {
    version: @json.from_json(
      fields.get("version").unwrap_or(Json::null()),
      path=path.add_key("version"),
    ),
    os: @json.from_json(
      fields.get("os").unwrap_or(Json::null()),
      path=path.add_key("os"),
    ),
    arch: @json.from_json(
      fields.get("arch").unwrap_or(Json::null()),
      path=path.add_key("arch"),
    ),
    clean: @json.from_json(
      fields.get("clean").unwrap_or(Json::null()),
      path=path.add_key("clean"),
    ),
    administrator: match fields.get("administrator") {
      None | Some(Null) => None
      Some(value) =>
        Some(@json.from_json(value, path=path.add_key("administrator")))
    },
    assignment_version: match fields.get("assignment_version") {
      None => 0
      Some(value) =>
        @json.from_json(value, path=path.add_key("assignment_version"))
    },
    capabilities: match fields.get("capabilities") {
      None => []
      Some(value) => @json.from_json(value, path=path.add_key("capabilities"))
    },
    runtime: @json.from_json(
      fields.get("runtime").unwrap_or(Json::null()),
      path=path.add_key("runtime"),
    ),
    product_version: match fields.get("product_version") {
      None | Some(Null) => None
      Some(value) =>
        Some(@json.from_json(value, path=path.add_key("product_version")))
    },
  }
}

///|
fn MacGuestHealth::validate(
  result : Json,
  managed~ : Bool,
) -> Array[String] raise {
  let health : MacGuestHealth = @json.from_json(result) catch {
    _ => raise InvalidConfiguration("Invalid Mac guest health response")
  }
  guard health.version == mac_guest_version else {
    raise InvalidConfiguration(
      "Mac guest protocol mismatch (expected \{mac_guest_version}, received \{health.version}). Upgrade the worker and rebuild the Tart guest template from the same release.",
    )
  }
  guard health.os == "macos" &&
    health.arch == "arm64" &&
    health.clean &&
    health.administrator.unwrap_or(false) == managed &&
    health.runtime == 1 else {
    raise InvalidConfiguration("Mac guest is not a clean execution environment")
  }
  if managed {
    guard health.product_version is Some(version) && version.has_prefix("15.") else {
      raise InvalidConfiguration("The macOS ASG guest must run macOS 15.")
    }
  }
  negotiated_capabilities(
    health.assignment_version,
    health.capabilities,
    containers=false,
  )
}

///|
#derive(ToJson)
priv struct MacGuestRequest {
  version : Int32
  server : String
  allow_http : Bool
  administrator : Bool
  assignment : @protocol.Assignment
  token : String
}

///|
fn valid_vm_image(image : String) -> Bool {
  if image.strip_prefix("local:") is Some(name) {
    return !["", ".", ".."].contains(name.to_owned()) &&
      name.length() <= 100 &&
      !name.has_prefix("-") &&
      !name.has_prefix("moonhub-slot-") &&
      name
      .iter()
      .all(c => {
        c.is_ascii_alphabetic() ||
        c.is_ascii_digit() ||
        c == '-' ||
        c == '_' ||
        c == '.'
      })
  }
  // Resolve mutable remote tags during image preparation, never when claiming work.
  image.length() <= 256 &&
  image.split_once("@sha256:") is Some((repository, digest)) &&
  !repository.is_empty() &&
  !repository.has_prefix("-") &&
  repository
  .iter()
  .all(c => {
    c.is_ascii_alphabetic() ||
    c.is_ascii_digit() ||
    c == '/' ||
    c == '.' ||
    c == '-' ||
    c == '_'
  }) &&
  digest.length() == 64 &&
  digest.iter().all(c => c.is_ascii_digit() || (c >= 'a' && c <= 'f'))
}

///|
fn tart_environment(macos : MacOptions) -> Map[String, String] {
  {
    "PATH": if macos.softnet_dir.is_empty() {
      "/usr/bin:/bin:/usr/sbin:/sbin"
    } else {
      macos.softnet_dir + ":/usr/bin:/bin:/usr/sbin:/sbin"
    },
    "HOME": if !macos.softnet_dir.is_empty() {
      @env.get_env_var("HOME").unwrap_or(macos.home)
    } else {
      macos.home
    },
    "TART_HOME": macos.home,
  }
}

///|
async fn tart_control(
  macos : MacOptions,
  args : Array[String],
  timeout~ : Int32 = 15000,
) -> String {
  @async.with_timeout(timeout, () => {
    let output_result = @process.run(
      macos.tart,
      args,
      inherit_env=false,
      extra_env=tart_environment(macos),
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = output_result.exit_code
    guard code == 0 else {
      raise InvalidConfiguration(
        "Mac VM backend command failed; inspect the dedicated backend log.",
      )
    }
    let text = output_result.stdout_text()
    guard @utf8.encode(text).length() <= 65536 else {
      raise InvalidConfiguration("Mac VM backend response exceeds limits")
    }
    text
  })
}

///|
fn vm_names(json : String) -> Array[String] raise {
  let rows : Array[Json] = @json.from_json(@json.parse(json)) catch {
    _ => raise InvalidConfiguration("Tart inventory is not a JSON array")
  }
  let names : Array[String] = []
  for row in rows {
    guard row is Object(fields) && fields.get("Name") is Some(String(name)) else {
      raise InvalidConfiguration("Invalid VM inventory")
    }
    if name.has_prefix("moonhub-slot-") {
      guard name.length() == 45 &&
        name[13:].iter().all(c => c.is_ascii_digit() || (c >= 'a' && c <= 'f')) else {
        raise InvalidConfiguration("Invalid managed VM identity")
      }
      names.push(name)
    }
  }
  names
}

///|
async fn remove_vm(macos : MacOptions, name : String) -> Unit {
  let names = vm_names(
    tart_control(macos, ["list", "--source", "local", "--format", "json"]),
  )
  if !names.contains(name) {
    return
  }
  // stop may report an already stopped VM. Deletion and a fresh inventory are
  // the authoritative cleanup acknowledgement, never a swallowed stop error.
  ignore(tart_control(macos, ["stop", name, "--timeout", "0"])) catch {
    _ => ()
  }
  for _ in 0..<100 {
    let info = @json.parse(
      tart_control(macos, ["get", name, "--format", "json"]),
    )
    if info is Object(fields) && fields.get("Running") is Some(False) {
      break
    }
    @async.sleep(100)
  }
  ignore(tart_control(macos, ["delete", name]))
  guard !vm_names(
    tart_control(macos, ["list", "--source", "local", "--format", "json"]),
  ).contains(name) else {
    raise CleanupFailure
  }
}

///|
fn validate_vm_template(text : String) -> Unit raise {
  let template = @json.parse(text)
  guard template is Object(fields) &&
    fields.get("OS") is Some(String("darwin")) &&
    fields.get("State") is Some(String("stopped")) else {
    raise InvalidConfiguration(
      "Use a stopped macOS template, never a running or suspended guest",
    )
  }
}

///|
async fn run_tart_worker(
  base : Options,
  token : String,
  macos : MacOptions,
) -> Unit {
  guard @platform.macos() &&
    macos.home.has_prefix("/") &&
    !macos.tart.is_empty() &&
    macos.prepare_timeout_ms >= 10000 &&
    macos.prepare_timeout_ms <= 900000 else {
    raise InvalidConfiguration(
      "Use a dedicated absolute Tart home on an Apple Silicon Mac",
    )
  }
  if base.mode == MacOSVM {
    validate_options(base)
    guard macos.softnet_dir.has_prefix("/") &&
      !macos.softnet_dir.contains(":") &&
      @fs.can_execute(macos.softnet_dir + "/softnet") else {
      raise InvalidConfiguration(
        "Mac ASG requires the host's Softnet executable.",
      )
    }
  }
  @platform.private_directory(macos.home)
  @fs.chmod(macos.home, 0o700)
  let file = @fs.open(
    macos.home + "/worker.lock",
    mode=ReadWrite,
    create_mode=OpenOrCreate,
    permission=0o600,
  )
  let lock = @filelock.acquire(file, timeout_ms=1000) catch {
    _ => raise InvalidConfiguration("Cannot acquire exclusive Tart home lock")
  }
  defer lock.close()
  let slot = Ref("")
  let started = Ref(0L)
  let running : Ref[@async.Task[Int32]?] = Ref(None)
  @async.with_task_group(tasks => {
    async fn cleanup() -> Unit {
      if slot.val.is_empty() {
        return
      }
      let before = @env.now().reinterpret_as_int64()
      // Join the actual VM process before deleting its directory: a shutdown
      // finalizer can otherwise recreate NVRAM/config after `tart delete`.
      ignore(tart_control(macos, ["stop", slot.val, "--timeout", "0"])) catch {
        _ => ()
      }
      if running.val is Some(task) {
        @async.with_timeout(15000, () => {
          ignore(task.wait()) catch {
            // Process::run waits for native termination before propagating
            // cancellation. A cancelled joined task is still safe to delete.
            @async.WaitedTaskAlreadyCancelled => ()
            err => raise err
          }
        }) catch {
          _ => raise CleanupFailure
        }
      }
      remove_vm(macos, slot.val) catch {
        _ => raise CleanupFailure
      }
      let directory = macos.home + "/vms/" + slot.val
      if @fs.exists(directory) {
        guard @fs.kind(directory, follow_symlink=false) is Directory else {
          raise CleanupFailure
        }
        @fs.remove(directory, recursive=true)
      }
      guard !@fs.exists(directory) else { raise CleanupFailure }
      slot.val = ""
      running.val = None
      @stdio.stderr.text.write(
        "runner: macOS VM cleanup_ms=" +
        (@env.now().reinterpret_as_int64() - before).to_string() +
        "\n",
      )
    }
    let capabilities = Ref([])
    async fn health(booting : Bool) -> Unit {
      let result = for ;; {
        guard running.val is Some(task) && task.try_wait() is None else {
          raise InvalidConfiguration("Prepared Mac VM stopped")
        }
        break @json.parse(
          tart_control(macos, [
            "exec",
            slot.val,
            "/usr/bin/sudo",
            "-n",
            "/usr/local/libexec/moonhub-macos-guest",
            "health",
          ]),
        ) catch {
          err if !booting || @async.is_being_cancelled() => raise err
          _ => {
            @async.sleep(500)
            continue
          }
        }
      }
      // Once RPC responds, an incompatible template cannot recover by retrying.
      capabilities.val = MacGuestHealth::validate(
        result,
        managed=base.mode == MacOSVM,
      )
    }
    run_backend_worker(base, token, {
      capabilities,
      os: "macos",
      fresh_each_job: true,
      prepare_claim: _ => (),
      initialize: () => {
        guard tart_control(macos, ["--version"]).trim() == "2.41.1" else {
          raise InvalidConfiguration("Use verified Tart 2.41.1")
        }
        let names = vm_names(
          tart_control(macos, ["list", "--source", "local", "--format", "json"]),
        )
        for name in names {
          remove_vm(macos, name)
        }
        // Inventory can omit incomplete/corrupt VM directories. Refuse reuse
        // instead of silently overlooking a possibly live orphan.
        let directory = macos.home + "/vms"
        if @fs.exists(directory) {
          guard !@fs.readdir(directory).any(name => {
            name.has_prefix("moonhub-slot-")
          }) else {
            raise CleanupFailure
          }
        }
      },
      prepare: current => {
        cleanup()
        guard valid_vm_image(current.runner_image) &&
          (base.mode != MacOSVM || current.runner_image == base.runner_image) else {
          raise InvalidConfiguration(
            "Use a pinned OCI VM digest or an operator-owned local:template",
          )
        }
        let begin = @env.now().reinterpret_as_int64()
        // Download the pinned image before the bounded boot deadline; a cache
        // miss is preparation, never standby or an already leased attempt.
        let image = if current.runner_image.strip_prefix("local:") is Some(name) {
          let name = name.to_owned()
          validate_vm_template(
            tart_control(macos, ["get", name, "--format", "json"]),
          )
          name
        } else {
          ignore(
            tart_control(macos, ["pull", current.runner_image], timeout=900000),
          )
          current.runner_image
        }
        slot.val = "moonhub-slot-" + random_hex(16)
        ignore(tart_control(macos, ["clone", image, slot.val], timeout=120000))
        // `tart get` accepts local VMs only. Inspect the clone for OCI sources,
        // while local templates were also checked before copying live disks.
        validate_vm_template(
          tart_control(macos, ["get", slot.val, "--format", "json"]),
        )
        ignore(
          tart_control(macos, [
            "set",
            slot.val,
            "--cpu",
            current.cpus,
            "--memory",
            current.memory.strip_suffix("m").unwrap().to_owned(),
          ]),
        )
        let log = @process.redirect_to_file(
          macos.home + "/vm.log",
          permission=0o600,
        )
        defer log.close()
        let name = slot.val
        let args = [
          "run", name, "--no-graphics", "--no-audio", "--no-clipboard", "--no-usb-accessories",
        ]
        if base.mode == MacOSVM {
          args.append([
            "--net-softnet", "--net-softnet-block", "@host,169.254.0.0/16",
          ])
        }
        running.val = Some(
          tasks.spawn(no_wait=true, () => {
            @process.run(
              macos.tart,
              args,
              inherit_env=false,
              extra_env=tart_environment(macos),
              stdin=Empty,
              stdout=Shared(log),
              stderr=Shared(log),
              cancel_handler=@process.hard_cancel(),
            ).exit_code catch {
              _ => 125
            }
          }),
        )
        @async.with_timeout(macos.prepare_timeout_ms, () => health(true))
        started.val = @env.now().reinterpret_as_int64()
        @stdio.stderr.text.write(
          "runner: macOS VM prepared_ms=" +
          (started.val - begin).to_string() +
          "\n",
        )
      },
      health: () => health(false),
      execute: (current, assignment, credential, events) => {
        guard @platform.job_os(assignment.job.runs_on) == "macos" &&
          assignment.has_valid_numbers() else {
          raise InvalidConfiguration("Invalid Mac assignment")
        }
        let payload : Json = ToJson::to_json(MacGuestRequest::{
          version: mac_guest_version,
          server: current.runner_server,
          allow_http: current.allow_http,
          administrator: base.mode == MacOSVM,
          assignment,
          token: credential,
        })
        let name = slot.val
        let begin = @env.now().reinterpret_as_int64()
        defer @async.protect_from_cancel(cleanup)
        @async.with_timeout(assignment.job.timeout_minutes * 60000 + 30000, () => {
          @async.with_task_group(group => {
            let child = @process.spawn(
              group,
              macos.tart,
              [
                "exec", "-i", name, "/usr/bin/sudo", "-n", "/usr/local/libexec/moonhub-macos-guest",
                "execute",
              ],
              inherit_env=false,
              extra_env=tart_environment(macos),
              stdin=FeedFromParent,
              stdout=Collect,
              stderr=Collect,
              cancel_handler=@process.hard_cancel(),
            )
            let writer = child.stdin
            group.add_defer(() => writer.close())
            let stdout = child.stdout
            group.add_defer(() => stdout.close())
            let stderr = child.stderr
            group.add_defer(() => stderr.close())
            let result = group.spawn(() => read_bounded(stdout, 65537))
            let errors = group.spawn(() => read_bounded(stderr, 8192))
            writer.text.write(payload.stringify() + "\n") catch {
              _ => ()
            }
            writer.close()
            let code = child.wait()
            let text = result.wait()
            ignore(errors.wait())
            check_completion(text, code, events, guest=true)
          })
        })
        @stdio.stderr.text.write(
          "runner: macOS VM attempt_ms=" +
          (@env.now().reinterpret_as_int64() - begin).to_string() +
          " standby_age_ms=" +
          (begin - started.val).to_string() +
          "\n",
        )
      },
      cleanup,
    })
  })
}
