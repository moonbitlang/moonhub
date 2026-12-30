///|
#derive(ToJson, FromJson)
priv struct WorkerBootstrap {
  server : String
  token : String
  allow_http : Bool
  runner_image : String?
  runner_os : String?
  linux_ci : Bool?
  windows_vm : Bool?
  macos_vm : Bool?
}

///|
async fn register_instance_worker(
  options : ManagedOptions,
  token : String,
  instance_id : String,
) -> (@protocol.WorkerView, String) {
  let path = options.state_dir + "/" + instance_id + ".token"
  let worker_token = if @fs.exists(path) {
    private_token(path)
  } else {
    let secret = random_hex(32)
    @fs.write_file(path, secret, create_mode=@fs.CreateNew, permission=0o600)
    secret
  }
  let registration : @protocol.WorkerRegistration = {
    version: 1,
    key: instance_id,
    token: worker_token,
  }
  let worker : @protocol.WorkerView = @json.from_json(
    control_request(
      options.base.server,
      "/workers/register",
      token,
      ToJson::to_json(registration),
      allow_http=options.base.allow_http,
    ),
  )
  (worker, worker_token)
}

///|
async fn provision_worker(
  options : ManagedOptions,
  token : String,
  instance : CloudInstance,
  runner_os : String,
  config : Map[String, String],
  revision : String,
  controller_id : String,
) -> Unit {
  // Spot interruption or ASG health replacement can remove the instance
  // before the controller requests termination.
  @fs.write_file(
    options.state_dir + "/" + instance.id + ".ci-retire",
    "retire",
    permission=0o600,
  )
  let (worker, worker_token) = register_instance_worker(
    options,
    token,
    instance.id,
  )
  let parameter = options.parameter_prefix + "/" + instance.id
  let receipt = options.state_dir + "/" + instance.id + ".bootstrap-command"
  let command_id = if @fs.exists(receipt) {
    let id = @fs.read_file(receipt).text()
    guard valid_cloud_name(id) else {
      raise InvalidConfiguration("Invalid saved bootstrap command.")
    }
    id
  } else {
    let bootstrap : WorkerBootstrap = {
      server: options.base.server,
      token: worker_token,
      allow_http: options.base.allow_http,
      // Retained on the wire while workers boot from earlier VM AMIs.
      runner_image: Some(
        config.get("runner_image").unwrap_or(options.base.runner_image),
      ),
      runner_os: Some(runner_os),
      linux_ci: Some(options.base.mode == LinuxVM),
      windows_vm: if options.base.mode == WindowsVM {
        Some(true)
      } else {
        None
      },
      macos_vm: if options.base.mode == MacOSVM {
        Some(true)
      } else {
        None
      },
    }
    ignore(
      aws_request(
        options,
        ["ssm", "put-parameter"],
        body=Some(
          ToJson::to_json(SecureParameter::{
            name: parameter,
            kind: "SecureString",
            value: ToJson::to_json(bootstrap).stringify(),
            overwrite: true,
          }),
        ),
      ),
    )
    let identity = aws_request(options, ["sts", "get-caller-identity"])
    guard identity is { "Account": String(account), .. } &&
      account.length() == 12 &&
      account.iter().all(c => c.is_ascii_digit()) else {
      raise InvalidConfiguration("Cannot establish the bootstrap instance ARN.")
    }
    ignore(
      aws_request(options, [
        "ssm",
        "add-tags-to-resource",
        "--resource-type",
        "Parameter",
        "--resource-id",
        parameter,
        "--tags",
        "Key=MoonHubInstanceArn,Value=arn:aws:ec2:\{options.region}:\{account}:instance/\{instance.id}",
      ]),
    )
    // SSM history contains the parameter name. The guest retrieves its value
    // directly into a private file.
    let (document, command) = worker_bootstrap_command(
      options.region,
      parameter,
      runner_os,
    )
    let response = aws_request(
      options,
      ["ssm", "send-command"],
      body=Some(
        ToJson::to_json(SendCommand::{
          instance_ids: [instance.id],
          document_name: document,
          parameters: CommandParameters::{ commands: [command], },
          timeout_seconds: 60,
        }),
      ),
    )
    guard response is { "Command": { "CommandId": String(id), .. }, .. } &&
      valid_cloud_name(id) else {
      raise InvalidConfiguration("Invalid bootstrap command identity.")
    }
    @fs.write_file(receipt, id, create_mode=@fs.CreateNew, permission=0o600)
    id
  }
  // The worker waits without claiming while the controller cuts cloud access.
  let response = aws_request(options, [
    "ssm",
    "get-command-invocation",
    "--command-id",
    command_id,
    "--instance-id",
    instance.id,
  ])
  guard response is { "Status": "Success", .. } else { return }
  ignore(
    aws_request(options, [
      "ec2",
      "modify-instance-metadata-options",
      "--instance-id",
      instance.id,
      "--http-endpoint",
      "disabled",
      "--http-tokens",
      "required",
      "--http-put-response-hop-limit",
      "1",
    ]),
  )
  let metadata = aws_request(options, [
    "ec2",
    "describe-instances",
    "--instance-ids",
    instance.id,
    "--query",
    "Reservations[0].Instances[0].MetadataOptions",
  ])
  guard metadata is { "State": "applied", "HttpEndpoint": "disabled", .. } else {
    return
  }
  guard isolate_vm(options, instance.id, parameter) else { return }
  if !worker.draining && worker.active_attempts == 0 {
    confirm_worker_update(
      control_request(
        options.base.server,
        "/workers/" + worker.id + "/isolation",
        token,
        ToJson::to_json(@protocol.WorkerIsolationRequest::{
          version: 1,
          controller_id,
          revision,
        }),
        allow_http=options.base.allow_http,
      ),
    )
    @fs.write_file(
      options.state_dir + "/" + instance.id + ".armed-" + revision,
      "armed",
      permission=0o600,
    )
  }
}

///|
async fn isolate_vm(
  options : ManagedOptions,
  id : String,
  parameter : String,
) -> Bool {
  let associations = aws_request(options, [
    "ec2",
    "describe-iam-instance-profile-associations",
    "--filters",
    "Name=instance-id,Values=" + id,
    "--query",
    "IamInstanceProfileAssociations[].{id:AssociationId,state:State}",
  ])
  guard associations is Array(associations) else {
    raise InvalidConfiguration(
      "Cannot verify the VM bootstrap role was removed.",
    )
  }
  for association in associations {
    match association {
      { "state": "disassociated", .. } => ()
      { "state": "associated", "id": String(association), .. } if valid_cloud_name(
          association,
        ) => {
        ignore(
          aws_request(options, [
            "ec2", "disassociate-iam-instance-profile", "--association-id", association,
          ]),
        )
        return false
      }
      _ => return false
    }
  }
  delete_ci_parameter(options, parameter)
  let result = aws_request(options, [
    "ec2", "describe-instances", "--instance-ids", id, "--query", "Reservations[].Instances[].BlockDeviceMappings[].Ebs.[VolumeId,DeleteOnTermination]",
  ])
  guard result is Array(mappings) && !mappings.is_empty() else {
    raise InvalidConfiguration("Cannot verify the VM has disposable disks.")
  }
  let volumes = mappings.map(mapping => {
    guard mapping is [String(volume), true] &&
      volume.has_prefix("vol-") &&
      valid_cloud_name(volume) else {
      raise InvalidConfiguration("Cannot verify the VM has disposable disks.")
    }
    volume
  })
  @fs.write_file(
    options.state_dir + "/" + id + ".ci-volumes",
    ToJson::to_json(volumes).stringify(),
    permission=0o600,
  )
  true
}

///|
pub async fn run_bootstrap_worker(
  path : String,
  base : Options,
  macos? : MacOptions,
) -> Unit {
  guard @fs.kind(path, follow_symlink=false) is Regular &&
    @fs.file_size(path) <= 8192L else {
    raise InvalidConfiguration("Invalid worker bootstrap.")
  }
  let bootstrap : WorkerBootstrap = @json.from_json(
    @json.parse(@fs.read_file(path).text()),
  )
  guard bootstrap.runner_os.unwrap_or("linux") == @platform.os() else {
    raise InvalidConfiguration("Worker OS does not match its launch template.")
  }
  let base = {
    ..base,
    server: bootstrap.server,
    runner_server: bootstrap.server,
    allow_http: bootstrap.allow_http,
    runner_image: bootstrap.runner_image.unwrap_or(base.runner_image),
    single_use: true,
    mode: ExecutionMode::from_flags(
      linux_vm=bootstrap.linux_ci.unwrap_or(false),
      windows_vm=bootstrap.windows_vm.unwrap_or(false),
      macos_vm=bootstrap.macos_vm.unwrap_or(false),
    ),
  }
  guard !@fs.exists(base.workspace_root + "/ci-consumed") else {
    raise InvalidConfiguration("This VM has already executed a job.")
  }
  @fs.remove(path)
  if base.mode == MacOSVM {
    guard macos is Some(settings) else {
      raise InvalidConfiguration(
        "Mac ASG bootstrap requires Tart worker settings.",
      )
    }
    run_tart_worker(base, bootstrap.token, settings)
  } else {
    run_worker(base, bootstrap.token)
  }
}

///|
#derive(FromJson(fields(delete_on_termination(rename="DeleteOnTermination"), encrypted(rename="Encrypted"))))
priv struct WorkerDisk {
  delete_on_termination : Bool?
  encrypted : Bool?
}

///|
#derive(FromJson(fields(tenancy(rename="Tenancy"), host_group(rename="HostResourceGroupArn"))))
priv struct WorkerPlacement {
  tenancy : String?
  host_group : String?
}

///|
#derive(FromJson)
priv struct WorkerTemplate {
  image : String
  tokens : String?
  hop : Int32?
  disks : Array[WorkerDisk]?
  disk_devices : Array[String]?
  instance_type : String?
  placement : WorkerPlacement?
  market : String?
}

///|
priv struct WorkerImage {
  architecture : String
  platform : String?
  root_device : String?
}

///|
// Resource identifiers are validated before interpolation; credentials stay in
// SecureString and are never placed in SSM command history or process arguments.
fn worker_bootstrap_command(
  region : String,
  parameter : String,
  runner_os : String,
) -> (String, String) {
  if runner_os == "windows" {
    (
      "AWS-RunPowerShellScript",
      "$ErrorActionPreference='Stop'; & 'C:/moonhub/ci-host.ps1' -BootstrapParameter '\{parameter}' -Region '\{region}'",
    )
  } else if runner_os == "macos" {
    (
      "AWS-RunShellScript",
      "exec /usr/local/libexec/moonhub-macos-asg-host bootstrap '\{region}' '\{parameter}'",
    )
  } else {
    (
      "AWS-RunShellScript",
      "set -eu; test -x /usr/local/libexec/moonhub-ci-host; " +
      "install -d -m 700 /run/moonhub-runner; umask 077; aws ssm get-parameter --region " +
      region +
      " --name " +
      parameter +
      " --with-decryption --query Parameter.Value --output text > /run/moonhub-runner/bootstrap.json; " +
      "systemctl is-active --quiet moonhub-runner-worker || systemd-run --unit=moonhub-runner-worker --collect " +
      "/usr/local/libexec/moonhub-ci-host /run/moonhub-runner/bootstrap.json",
    )
  }
}

///|
impl @json.FromJson for WorkerImage with fn from_json(json, path) {
  guard json is Object(fields) else {
    raise @json.JsonDecodeError((path, "AMI must be an object"))
  }
  {
    architecture: @json.from_json(
      fields.get("architecture").unwrap_or(Json::null()),
      path=path.add_key("architecture"),
    ),
    platform: match fields.get("platform") {
      None | Some(Null) => None
      Some(value) => Some(@json.from_json(value, path=path.add_key("platform")))
    },
    root_device: match fields.get("root_device") {
      None | Some(Null) => None
      Some(value) =>
        Some(@json.from_json(value, path=path.add_key("root_device")))
    },
  }
}

///|
// AWS query projections include explicit nulls for missing optional values.
// Keep null distinct from a malformed non-null value.
fn WorkerTemplate::decode_all(value : Json) -> Array[WorkerTemplate] raise {
  if value is Array(items) {
    for item in items {
      if item is Object(fields) {
        for
          key in [
            "tokens", "hop", "disks", "disk_devices", "instance_type", "placement",
            "market",
          ] {
          if fields.get(key) is Some(Null) {
            fields.remove(key)
          }
        }
      }
    }
  }
  @json.from_json(value)
}
