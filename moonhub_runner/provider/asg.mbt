///|
async fn reconcile_group(
  options : ManagedOptions,
  token : String,
  snapshot : @protocol.ProviderSnapshot,
  group : CloudGroup,
  excess : Ref[Int32],
  runner_os : String,
  controller_id : String,
) -> Unit {
  let now = @env.now().reinterpret_as_int64()
  let idle_seconds = number(snapshot.config, "idle_seconds").to_int64()
  let timeout_ms = idle_seconds * 1000L
  for instance in group.instances {
    guard valid_cloud_name(instance.id) else {
      raise InvalidConfiguration("Invalid AWS instance identity.")
    }
    if instance.lifecycle != "InService" {
      continue
    }
    if !instance.scale_in_protected {
      ignore(
        aws_request(options, [
          "autoscaling",
          "set-instance-protection",
          "--auto-scaling-group-name",
          group.name,
          "--instance-ids",
          instance.id,
          "--protected-from-scale-in",
        ]),
      )
    }
    let worker = snapshot.workers.iter().find_first(w => w.key == instance.id)
    if worker is Some(worker) {
      let seen = @protocol.parse_decimal(worker.last_seen_ms).unwrap_or(0L)
      let idle = @protocol.parse_decimal(worker.idle_since_ms).unwrap_or(now)
      let obsolete = instance.instance_type !=
        snapshot.config.get("instance_type").unwrap_or("") ||
        instance.template_version !=
        snapshot.config.get("template_version").unwrap_or("")
      let expired = now - seen > 180000L
      if !worker.draining &&
        !expired &&
        !obsolete &&
        !snapshot.paused &&
        !["drained", "failed"].contains(worker.state) &&
        !@fs.exists(
          options.state_dir +
          "/" +
          instance.id +
          ".armed-" +
          snapshot.config_revision,
        ) {
        provision_worker(
          options,
          token,
          instance,
          runner_os,
          snapshot.config,
          snapshot.config_revision,
          controller_id,
        )
        continue
      }
      let retire = obsolete ||
        snapshot.paused ||
        (
          group.name == options.spot_asg &&
          snapshot.config.get("purchase_policy") !=
          Some("spot-with-on-demand-fallback")
        ) ||
        (
          excess.val > 0 &&
          worker.active_attempts == 0 &&
          worker.state == "ready" &&
          now - idle >= timeout_ms
        ) ||
        worker.state == "failed" ||
        expired
      if retire && !worker.draining {
        excess.val -= 1
        confirm_worker_update(
          control_request(
            options.base.server,
            "/workers/" + worker.id + "/drain",
            token,
            ToJson::to_json(@protocol.VersionRequest::{ version: 1, }),
            allow_http=options.base.allow_http,
          ),
        )
        continue
      }
      // Cleanup stays outside the guest and follows terminal attempt state.
      if worker.draining && worker.active_attempts == 0 {
        if options.base.mode == MacOSVM &&
          !expired &&
          !["drained", "failed"].contains(worker.state) &&
          !macos_cleanup_expired(options, instance.id, now) {
          continue
        }
        @fs.write_file(
          options.state_dir + "/" + instance.id + ".ci-retire",
          "retire",
          permission=0o600,
        )
        ignore(
          aws_request(options, [
            "autoscaling",
            "terminate-instance-in-auto-scaling-group",
            "--instance-id",
            instance.id,
            "--should-decrement-desired-capacity",
          ]),
        )
      }
    } else if instance.template_version !=
      snapshot.config.get("template_version").unwrap_or("") ||
      instance.instance_type !=
      snapshot.config.get("instance_type").unwrap_or("") {
      // A snapshot may lag a newly registered/busy worker. Recover its
      // identity and drain it before ordinary cleanup/lease-based retirement.
      let (worker, _) = register_instance_worker(options, token, instance.id)
      confirm_worker_update(
        control_request(
          options.base.server,
          "/workers/" + worker.id + "/drain",
          token,
          ToJson::to_json(@protocol.VersionRequest::{ version: 1, }),
          allow_http=options.base.allow_http,
        ),
      )
    } else {
      let startup = instance_startup(options, instance.id, now)
      if startup is Booting && !snapshot.paused {
        // Windows Sysprep can take more than the worker heartbeat lease.
        // EC2 capacity is counted, but no worker or bootstrap credential
        // exists until its management channel can deliver the runtime.
        continue
      }
      if startup is Online && !snapshot.paused {
        provision_worker(
          options,
          token,
          instance,
          runner_os,
          snapshot.config,
          snapshot.config_revision,
          controller_id,
        )
      } else {
        // No work was issued to an unreachable/paused instance. Recover
        // its identity and use ordinary active-attempt/drain safeguards.
        let (worker, _) = register_instance_worker(options, token, instance.id)
        confirm_worker_update(
          control_request(
            options.base.server,
            "/workers/" + worker.id + "/drain",
            token,
            ToJson::to_json(@protocol.VersionRequest::{ version: 1, }),
            allow_http=options.base.allow_http,
          ),
        )
      }
    }
  }
}

///|
async fn cleanup_retired_ci(
  options : ManagedOptions,
  live : Array[String],
) -> Unit {
  for name in @fs.readdir(options.state_dir) {
    guard name.strip_suffix(".ci-retire") is Some(raw) else { continue }
    let id = raw.to_owned()
    guard id.has_prefix("i-") && valid_cloud_name(id) else {
      raise InvalidConfiguration("Invalid CI retirement journal.")
    }
    if live.contains(id) {
      continue
    }
    let state = aws_request(options, [
      "ec2",
      "describe-instances",
      "--filters",
      "Name=instance-id,Values=" + id,
      "--query",
      "Reservations[].Instances[].State.Name",
    ])
    guard state is ["terminated"] || state == Json::array([]) else { continue }
    let parameter = options.parameter_prefix + "/" + id
    delete_ci_parameter(options, parameter)
    let receipt = options.state_dir + "/" + id + ".ci-volumes"
    if @fs.exists(receipt) {
      let volumes : Array[String] = @json.from_json(
        @json.parse(@fs.read_file(receipt).text()),
      )
      let present = aws_request(options, [
        "ec2",
        "describe-volumes",
        "--filters",
        "Name=volume-id,Values=" + volumes.join(","),
        "--query",
        "Volumes[].VolumeId",
      ])
      guard present == Json::array([]) else { continue }
      @fs.remove(receipt)
    }
    for file in @fs.readdir(options.state_dir) {
      if file == id + ".token" ||
        file == id + ".bootstrap-command" ||
        file == id + ".mac-cleanup" ||
        file.has_prefix(id + ".armed-") {
        @fs.remove(options.state_dir + "/" + file)
      }
    }
    @fs.remove(options.state_dir + "/" + name)
  }
}

///|
async fn run_asg(
  options : ManagedOptions,
  token : String,
  controller_id : String,
) -> Unit {
  guard valid_cloud_name(options.region) &&
    valid_cloud_name(options.asg) &&
    valid_cloud_name(options.launch_template) &&
    (
      options.spot_asg.is_empty() ||
      (valid_cloud_name(options.spot_asg) && options.spot_asg != options.asg)
    ) &&
    options.parameter_prefix.has_prefix("/moonhub-runner/") &&
    options.parameter_prefix.length() < 160 &&
    options.parameter_prefix
    .iter()
    .all(c => {
      c.is_ascii_alphabetic() ||
      c.is_ascii_digit() ||
      c == '/' ||
      c == '-' ||
      c == '_'
    }) else {
    raise InvalidConfiguration("Invalid ASG bootstrap settings.")
  }
  let runner_os = Ref("linux")
  let observed = Ref("0")
  let applied = Ref("0")
  let published_template = Ref("")
  let applied_template = Ref("")
  let checked_demand = Ref(-1)
  let checked_capacity = Ref(-1)
  let status = Ref("pending")
  let spot_wait = Ref(0L)
  let latest : Ref[@protocol.ProviderSnapshot?] = Ref(None)
  @async.with_task_group(tasks => {
    tasks.spawn_bg(() => {
      for ;; {
        let request : @protocol.ProviderSyncRequest = {
          environment_protocol: Some(1),
          version: 1,
          controller_id,
          observed_revision: observed.val,
          applied_revision: applied.val,
          schema: Some(config_schema(options)),
          defaults: Some(config_defaults(options)),
          status: status.val,
        }
        let snapshot : @protocol.ProviderSnapshot = @json.from_json(
          control_request(
            options.base.server,
            "/providers/sync",
            token,
            ToJson::to_json(request),
            allow_http=options.base.allow_http,
          ),
        )
        guard snapshot.mode == "asg" &&
          ToJson::to_json(snapshot.schema).stringify() ==
          ToJson::to_json(config_schema(options)).stringify() else {
          raise InvalidConfiguration("Registered mode differs.")
        }
        latest.val = Some(snapshot)
        @async.sleep(5000)
      }
    })
    for ;; {
      guard latest.val is Some(snapshot) else {
        @async.sleep(100)
        continue
      }
      observed.val = snapshot.config_revision
      try {
        let provider_config = snapshot.config.copy()
        if options.base.mode != MacOSVM &&
          provider_config.contains("template_version") {
          provider_config.remove("template_version")
        }
        if @protocol.validate_config(config_schema(options), provider_config)
          is Some(message) {
          raise InvalidConfiguration(message)
        }
        let on_demand = cloud_group(options, options.asg)
        let spot = if options.spot_asg.is_empty() {
          None
        } else {
          Some(cloud_group(options, options.spot_asg))
        }
        let desired = desired_workers(snapshot)
        let actual = on_demand.instances.length() +
          spot.map(g => g.instances.length()).unwrap_or(0)
        let has_new_demand = desired > actual
        let published_ami = options.base.mode == LinuxVM ||
          options.base.mode == WindowsVM
        if !has_new_demand {
          checked_demand.val = -1
          checked_capacity.val = -1
        }
        if should_read_published_template(
            published_ami,
            desired,
            actual,
            checked_demand.val,
            checked_capacity.val,
          ) {
          published_template.val = default_template_version(options)
          checked_demand.val = desired
          checked_capacity.val = actual
        }
        let effective_config = provider_config
        if !published_ami {
          effective_config["template_version"] = snapshot.config
            .get("template_version")
            .unwrap_or("")
        } else if published_template.val.is_empty() {
          effective_config["template_version"] = match
            on_demand.template_version {
            Some(version) => version
            None =>
              raise InvalidConfiguration(
                "ASG must use a numeric launch template version.",
              )
          }
        } else {
          effective_config["template_version"] = published_template.val
        }
        if published_ami {
          effective_config["template_version"] = validate_numeric_template_version(
            effective_config.get("template_version").unwrap_or(""),
          )
        }
        if applied.val != observed.val ||
          applied_template.val !=
          effective_config.get("template_version").unwrap_or("") {
          runner_os.val = validate_cloud_configuration(
            options, effective_config,
          )
          configure_group(options, on_demand.name, effective_config, false)
          if spot is Some(spot) {
            configure_group(options, spot.name, effective_config, true)
          }
          applied_template.val = effective_config
            .get("template_version")
            .unwrap_or("")
        }
        let effective_snapshot = { ..snapshot, config: effective_config, }
        let desired = desired_workers(effective_snapshot)
        let live_keys = on_demand.instances.map(i => i.id)
        if spot is Some(spot) {
          live_keys.append(spot.instances.map(i => i.id))
        }
        let excess = Ref(
          actual -
          desired -
          effective_snapshot.workers
          .filter(w => w.draining && live_keys.contains(w.key))
          .length(),
        )
        reconcile_group(
          options,
          token,
          effective_snapshot,
          on_demand,
          excess,
          runner_os.val,
          controller_id,
        )
        if spot is Some(spot) {
          reconcile_group(
            options,
            token,
            effective_snapshot,
            spot,
            excess,
            runner_os.val,
            controller_id,
          )
        }
        // Termination decrements desired capacity. Always refresh before scaling
        // so a stale count cannot recreate the instance just retired.
        let maximum = number(effective_config, "max_workers")
        let fresh_on = ensure_group_maximum(
          options,
          cloud_group(options, on_demand.name),
          maximum,
        )
        let fresh_spot = if spot is Some(spot) {
          Some(
            ensure_group_maximum(
              options,
              cloud_group(options, spot.name),
              maximum,
            ),
          )
        } else {
          None
        }
        let remaining = fresh_on.instances.map(instance => instance.id)
        if fresh_spot is Some(group) {
          remaining.append(group.instances.map(instance => instance.id))
        }
        cleanup_retired_ci(options, remaining)
        let count = fresh_on.instances.length() +
          fresh_spot.map(g => g.instances.length()).unwrap_or(0)
        let now = @env.now().reinterpret_as_int64()
        let prefer_spot = effective_config.get("purchase_policy") ==
          Some("spot-with-on-demand-fallback") &&
          fresh_spot is Some(_)
        if count < desired {
          if prefer_spot && fresh_spot is Some(spot) {
            if spot_wait.val == 0L {
              spot_wait.val = now
            }
            if now - spot_wait.val >=
              number(effective_config, "spot_wait_seconds").to_int64() * 1000L {
              cancel_pending_capacity(options, spot)
              let checked_spot = cloud_group(options, spot.name)
              let checked_on = cloud_group(options, fresh_on.name)
              let missing = if desired >
                checked_spot.instances.length() + checked_on.instances.length() {
                desired -
                checked_spot.instances.length() -
                checked_on.instances.length()
              } else {
                0
              }
              set_capacity(
                options,
                checked_on,
                checked_on.instances.length() + missing,
              )
            } else {
              cancel_pending_capacity(options, fresh_on)
              set_capacity(
                options,
                spot,
                spot.instances.length() + desired - count,
              )
            }
          } else {
            if fresh_spot is Some(spot) {
              cancel_pending_capacity(options, spot)
            }
            set_capacity(
              options,
              fresh_on,
              fresh_on.instances.length() + desired - count,
            )
          }
        } else {
          spot_wait.val = 0L
          cancel_pending_capacity(options, fresh_on)
          if fresh_spot is Some(spot) {
            cancel_pending_capacity(options, spot)
          }
        }
        applied.val = observed.val
        status.val = if effective_snapshot.workers.any(w => {
            w.draining && live_keys.contains(w.key)
          }) {
          "replacing"
        } else {
          "applied"
        }
      } catch {
        _ => {
          checked_demand.val = -1
          checked_capacity.val = -1
          status.val = "failed"
          println(
            "runner: ASG reconciliation failed; check resource permissions, launch template and task limits",
          )
        }
      }
      @async.sleep(5000)
    }
  })
}

///|
fn desired_workers(
  snapshot : @protocol.ProviderSnapshot,
) -> Int32 raise ProviderError {
  if snapshot.paused {
    return 0
  }
  let requested = snapshot.workers.filter(w => w.active_attempts > 0).length() +
    snapshot.queued_jobs +
    number(snapshot.config, "standby_workers")
  let maximum = number(snapshot.config, "max_workers")
  if requested > maximum {
    maximum
  } else {
    requested
  }
}

///|
async fn cancel_pending_capacity(
  options : ManagedOptions,
  group : CloudGroup,
) -> Unit {
  if group.desired > group.instances.length() {
    set_capacity(options, group, group.instances.length())
  }
}

///|
#derive(FromJson)
priv struct InstanceCapacity {
  cpus : Int32
  memory_mib : Int32
  architectures : Array[String]
}

///|
async fn validate_cloud_configuration(
  options : ManagedOptions,
  config : Map[String, String],
) -> String {
  let instance_type = config.get("instance_type").unwrap_or("")
  guard options.instance_types.contains(instance_type) else {
    raise InvalidConfiguration("Instance type outside local allowlist.")
  }
  let result = aws_request(options, [
    "ec2", "describe-instance-types", "--instance-types", instance_type, "--query",
    "InstanceTypes[].{cpus:VCpuInfo.DefaultVCpus,memory_mib:MemoryInfo.SizeInMiB,architectures:ProcessorInfo.SupportedArchitectures}",
  ])
  let capacities : Array[InstanceCapacity] = @json.from_json(result)
  guard capacities.length() == 1 else {
    raise InvalidConfiguration("Could not verify the selected instance type.")
  }
  if options.base.mode == WindowsVM {
    guard capacities[0].cpus >= 2 && capacities[0].memory_mib >= 8192 else {
      raise InvalidConfiguration(
        "Windows VM requires at least two vCPUs and 8 GiB of RAM.",
      )
    }
  } else if options.base.mode == MacOSVM {
    guard capacities[0].architectures.contains("arm64_mac") &&
      number(config, "cpus") < capacities[0].cpus &&
      number(config, "memory_mib") + 4096 <= capacities[0].memory_mib else {
      raise InvalidConfiguration(
        "macOS VM requires an Apple Silicon Mac with at least one host CPU and 4 GiB of host memory available.",
      )
    }
  } else if number(config, "cpus") > capacities[0].cpus ||
    number(config, "memory_mib") + 512 > capacities[0].memory_mib {
    raise InvalidConfiguration(
      "Task limits exceed instance resources; reserve at least 512 MiB for the host.",
    )
  }
  let templates = aws_request(options, [
    "ec2",
    "describe-launch-template-versions",
    "--launch-template-id",
    options.launch_template,
    "--versions",
    config.get("template_version").unwrap_or(""),
    "--query",
    "LaunchTemplateVersions[].{image:LaunchTemplateData.ImageId,tokens:LaunchTemplateData.MetadataOptions.HttpTokens,hop:LaunchTemplateData.MetadataOptions.HttpPutResponseHopLimit,disks:LaunchTemplateData.BlockDeviceMappings[].Ebs,disk_devices:LaunchTemplateData.BlockDeviceMappings[].DeviceName,instance_type:LaunchTemplateData.InstanceType,placement:LaunchTemplateData.Placement,market:LaunchTemplateData.InstanceMarketOptions.MarketType}",
  ])
  let templates = WorkerTemplate::decode_all(templates)
  guard templates.length() == 1 &&
    templates[0].tokens == Some("required") &&
    templates[0].hop == Some(1) else {
    raise InvalidConfiguration(
      "Pin an AMI and require IMDSv2 with hop limit one to keep host credentials outside job containers.",
    )
  }
  guard templates[0].disks is Some(disks) &&
    !disks.is_empty() &&
    disks.all(disk => {
      disk.delete_on_termination == Some(true) && disk.encrypted == Some(true)
    }) else {
    raise InvalidConfiguration(
      "ASG VM launch templates require explicit encrypted, disposable EBS mappings.",
    )
  }
  let images = aws_request(options, [
    "ec2",
    "describe-images",
    "--image-ids",
    templates[0].image,
    "--query",
    "Images[].{architecture:Architecture,platform:Platform,root_device:RootDeviceName}",
  ])
  let images : Array[WorkerImage] = @json.from_json(images)
  guard images.length() == 1 &&
    capacities[0].architectures.contains(images[0].architecture) else {
    raise InvalidConfiguration("AMI and instance architectures differ.")
  }
  if options.base.mode == MacOSVM {
    guard images[0].architecture == "arm64_mac" &&
      templates[0].instance_type == Some(instance_type) &&
      templates[0].market is None &&
      templates[0].disk_devices is Some(devices) &&
      images[0].root_device is Some(root_device) &&
      devices.contains(root_device) &&
      templates[0].placement
      is Some({ tenancy: Some("host"), host_group: Some(group), }) &&
      group.has_prefix("arn:") &&
      group.contains(":resource-groups:" + options.region + ":") else {
      raise InvalidConfiguration(
        "macOS VM requires an ARM64 Mac AMI, matching On-Demand instance type, and a Dedicated Host resource group in the launch template.",
      )
    }
    return "macos"
  }
  guard ["x86_64", "arm64"].contains(images[0].architecture) else {
    raise InvalidConfiguration("Unsupported worker AMI architecture.")
  }
  if images[0].platform == Some("windows") {
    guard options.base.mode != LinuxVM else {
      raise InvalidConfiguration(
        "Linux CI cannot use a Windows launch template.",
      )
    }
    guard images[0].architecture == "x86_64" else {
      raise InvalidConfiguration("Windows workers require an x86_64 AMI.")
    }
    "windows"
  } else {
    guard options.base.mode != WindowsVM else {
      raise InvalidConfiguration(
        "Windows VM requires a Windows launch template.",
      )
    }
    "linux"
  }
}
