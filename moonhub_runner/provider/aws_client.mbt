///|
#derive(ToJson(fields(launch_template_id(rename="LaunchTemplateId"), version(rename="Version"))))
priv struct LaunchTemplateReference {
  launch_template_id : String
  version : String
}

///|
#derive(ToJson(fields(auto_scaling_group_name(rename="AutoScalingGroupName"), new_instances_protected_from_scale_in(rename="NewInstancesProtectedFromScaleIn"), launch_template(rename="LaunchTemplate"))))
priv struct GroupUpdate {
  auto_scaling_group_name : String
  new_instances_protected_from_scale_in : Bool
  launch_template : LaunchTemplateReference
}

///|
#derive(ToJson(fields(instance_type(rename="InstanceType"))))
priv struct InstanceOverride {
  instance_type : String
}

///|
#derive(ToJson(fields(launch_template_specification(rename="LaunchTemplateSpecification"), overrides(rename="Overrides"))))
priv struct LaunchTemplatePolicy {
  launch_template_specification : LaunchTemplateReference
  overrides : Array[InstanceOverride]
}

///|
#derive(ToJson(fields(on_demand_base_capacity(rename="OnDemandBaseCapacity"), on_demand_percentage_above_base_capacity(rename="OnDemandPercentageAboveBaseCapacity"), spot_allocation_strategy(rename="SpotAllocationStrategy"))))
priv struct InstanceDistribution {
  on_demand_base_capacity : Int32
  on_demand_percentage_above_base_capacity : Int32
  spot_allocation_strategy : String
}

///|
#derive(ToJson(fields(launch_template(rename="LaunchTemplate"), instances_distribution(rename="InstancesDistribution"))))
priv struct MixedInstancesPolicy {
  launch_template : LaunchTemplatePolicy
  instances_distribution : InstanceDistribution
}

///|
#derive(ToJson(fields(auto_scaling_group_name(rename="AutoScalingGroupName"), new_instances_protected_from_scale_in(rename="NewInstancesProtectedFromScaleIn"), mixed_instances_policy(rename="MixedInstancesPolicy"))))
priv struct MixedGroupUpdate {
  auto_scaling_group_name : String
  new_instances_protected_from_scale_in : Bool
  mixed_instances_policy : MixedInstancesPolicy
}

///|
#derive(ToJson(fields(name(rename="Name"), kind(rename="Type"), value(rename="Value"), overwrite(rename="Overwrite"))))
priv struct SecureParameter {
  name : String
  kind : String
  value : String
  overwrite : Bool
}

///|
#derive(ToJson)
priv struct CommandParameters {
  commands : Array[String]
}

///|
#derive(ToJson(fields(instance_ids(rename="InstanceIds"), document_name(rename="DocumentName"), parameters(rename="Parameters"), timeout_seconds(rename="TimeoutSeconds"))))
priv struct SendCommand {
  instance_ids : Array[String]
  document_name : String
  parameters : CommandParameters
  timeout_seconds : Int32
}

///|
#derive(FromJson)
priv struct CloudInstance {
  id : String
  lifecycle : String
  scale_in_protected : Bool
  instance_type : String
  template_version : String
}

///|
#derive(FromJson)
priv struct CloudGroup {
  name : String
  min : Int32
  max : Int32
  desired : Int32
  template_version : String?
  instances : Array[CloudInstance]
}

///|
fn valid_cloud_name(value : String) -> Bool {
  !value.is_empty() &&
  value.length() <= 200 &&
  value
  .iter()
  .all(c => {
    c.is_ascii_alphabetic() ||
    c.is_ascii_digit() ||
    c == '-' ||
    c == '_' ||
    c == '.'
  })
}

///|
fn aws_error_code(output : String) -> String? {
  for line in output.split("\n") {
    let line = line.trim().to_owned()
    let line = match line.strip_prefix("aws: [ERROR]: ") {
      Some(message) => message.to_owned()
      None => line
    }
    if line.strip_prefix("An error occurred (") is Some(details) &&
      details.to_owned().split_once(") when calling the ") is Some((code, _)) &&
      !code.is_empty() &&
      code.length() <= 80 &&
      code
      .iter()
      .all(c => {
        c.is_ascii_alphabetic() || c.is_ascii_digit() || c == '.' || c == '_'
      }) {
      return Some(code.to_owned())
    }
  }
  None
}

///|
async fn aws_request(
  options : ManagedOptions,
  args : Array[String],
  body~ : Json? = None,
) -> Json {
  let operation = args[0] + " " + args[1]
  let args = args.copy()
  args.append([
    "--region",
    options.region,
    "--output",
    "json",
    "--no-cli-pager",
    "--cli-connect-timeout",
    "5",
    "--cli-read-timeout",
    "15",
  ])
  let path = options.state_dir + "/aws-" + random_hex(16) + ".json"
  if body is Some(body) {
    @fs.write_text(
      path,
      body.stringify(),
      create_mode=@fs.CreateNew,
      permission=0o600,
    )
    args.append(["--cli-input-json", "file://" + path])
  }
  defer (@fs.remove(path) catch { _ => () })
  @async.with_timeout(25000, () => {
    let output_result = @process.run(
      options.aws,
      args,
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = output_result.exit_code
    // Log only the API error code. SSM values and user data can contain credentials.
    guard code == 0 else {
      let reason = aws_error_code(output_result.stdout_text()).unwrap_or(
        "no AWS error code",
      )
      println("runner: aws \{operation} failed (exit \{code}, \{reason})")
      raise InvalidConfiguration(
        "AWS request failed; inspect AWS permissions and resource configuration.",
      )
    }
    let text = output_result.stdout_text().trim()
    if text.is_empty() {
      Json::null()
    } else {
      @json.parse(text)
    }
  })
}

///|
async fn cloud_group(options : ManagedOptions, name : String) -> CloudGroup {
  let result = aws_request(options, [
    "autoscaling", "describe-auto-scaling-groups", "--auto-scaling-group-names",
    name, "--query", "AutoScalingGroups[].{name:AutoScalingGroupName,min:MinSize,max:MaxSize,desired:DesiredCapacity,template_version:MixedInstancesPolicy.LaunchTemplate.LaunchTemplateSpecification.Version || LaunchTemplate.Version,instances:Instances[].{id:InstanceId,lifecycle:LifecycleState,scale_in_protected:ProtectedFromScaleIn,instance_type:InstanceType,template_version:LaunchTemplate.Version}}",
  ])
  let groups : Array[CloudGroup] = @json.from_json(result)
  guard groups.length() == 1 &&
    groups[0].name == name &&
    groups[0].min == 0 &&
    groups[0].max >= 1 else {
    raise InvalidConfiguration(
      "Use an existing dedicated ASG with minimum zero.",
    )
  }
  groups[0]
}

///|
fn parse_default_template_version(result : Json) -> String raise ProviderError {
  guard result is Array(versions) && versions.length() == 1 else {
    raise InvalidConfiguration(
      "Could not resolve the published launch template version.",
    )
  }
  guard versions[0] is Number(version, ..) &&
    version > 0.0 &&
    version == version.floor() &&
    version <= 9007199254740991.0 else {
    raise InvalidConfiguration(
      "Could not resolve the published launch template version.",
    )
  }
  versions[0].stringify()
}

///|
fn validate_numeric_template_version(
  version : String,
) -> String raise ProviderError {
  guard @protocol.parse_decimal(version) is Some(parsed) && parsed > 0L else {
    raise InvalidConfiguration(
      "ASG must use a numeric launch template version.",
    )
  }
  version
}

///|
async fn default_template_version(options : ManagedOptions) -> String {
  let result = aws_request(options, [
    "ec2",
    "describe-launch-templates",
    "--launch-template-ids",
    options.launch_template,
    "--query",
    "LaunchTemplates[].DefaultVersionNumber",
  ])
  parse_default_template_version(result)
}

///|
fn should_read_published_template(
  published_ami : Bool,
  desired : Int32,
  actual : Int32,
  checked_desired : Int32,
  checked_actual : Int32,
) -> Bool {
  published_ami &&
  desired > actual &&
  (desired != checked_desired || actual != checked_actual)
}

///|
fn number(
  config : Map[String, String],
  name : String,
) -> Int32 raise ProviderError {
  guard config.get(name) is Some(value) &&
    @protocol.parse_decimal(value) is Some(value) &&
    value <= 1000000L else {
    raise InvalidConfiguration("Invalid numeric backend setting.")
  }
  value.to_int()
}

///|
async fn set_capacity(
  options : ManagedOptions,
  group : CloudGroup,
  desired : Int32,
) -> Unit {
  if desired == group.desired {
    return
  }
  guard desired >= group.instances.length() && desired <= group.max else {
    raise InvalidConfiguration(
      "Capacity change would bypass worker draining or exceed the ASG limit.",
    )
  }
  ignore(
    aws_request(options, [
      "autoscaling",
      "set-desired-capacity",
      "--auto-scaling-group-name",
      group.name,
      "--desired-capacity",
      desired.to_string(),
    ]),
  )
}

///|
async fn ensure_group_maximum(
  options : ManagedOptions,
  group : CloudGroup,
  maximum : Int32,
) -> CloudGroup {
  if group.max >= maximum {
    return group
  }
  // Lowering MaxSize can trigger AWS scale-in. The controller drains excess
  // workers through its regular lifecycle when the scheduling limit decreases.
  ignore(
    aws_request(options, [
      "autoscaling",
      "update-auto-scaling-group",
      "--auto-scaling-group-name",
      group.name,
      "--max-size",
      maximum.to_string(),
    ]),
  )
  let updated = cloud_group(options, group.name)
  guard updated.max >= maximum else {
    raise InvalidConfiguration("Waiting for the ASG maximum to update.")
  }
  updated
}

///|
async fn configure_group(
  options : ManagedOptions,
  name : String,
  config : Map[String, String],
  spot : Bool,
) -> Unit {
  let instance_type = config.get("instance_type").unwrap_or("")
  guard options.instance_types.contains(instance_type) else {
    raise InvalidConfiguration("Instance type is outside the local allowlist.")
  }
  let version = config.get("template_version").unwrap_or("")
  if options.base.mode == MacOSVM {
    // EC2 Mac uses the instance type and Dedicated Host placement pinned in
    // the launch template. Do not install a mixed purchase policy.
    ignore(
      aws_request(
        options,
        ["autoscaling", "update-auto-scaling-group"],
        body=Some(
          ToJson::to_json(GroupUpdate::{
            auto_scaling_group_name: name,
            new_instances_protected_from_scale_in: true,
            launch_template: LaunchTemplateReference::{
              launch_template_id: options.launch_template,
              version,
            },
          }),
        ),
      ),
    )
    return
  }
  // Preserve AMI, networking, instance profile and boot data in the locally
  // pinned template. Only the permitted instance type is overridden remotely.
  let policy = MixedInstancesPolicy::{
    launch_template: LaunchTemplatePolicy::{
      launch_template_specification: LaunchTemplateReference::{
        launch_template_id: options.launch_template,
        version,
      },
      overrides: [InstanceOverride::{ instance_type, }],
    },
    instances_distribution: InstanceDistribution::{
      on_demand_base_capacity: 0,
      on_demand_percentage_above_base_capacity: if spot {
        0
      } else {
        100
      },
      spot_allocation_strategy: "price-capacity-optimized",
    },
  }
  ignore(
    aws_request(
      options,
      ["autoscaling", "update-auto-scaling-group"],
      body=Some(
        ToJson::to_json(MixedGroupUpdate::{
          auto_scaling_group_name: name,
          new_instances_protected_from_scale_in: true,
          mixed_instances_policy: policy,
        }),
      ),
    ),
  )
}

///|
async fn delete_ci_parameter(
  options : ManagedOptions,
  parameter : String,
) -> Unit {
  let parameters = aws_request(options, [
    "ssm",
    "describe-parameters",
    "--parameter-filters",
    "Key=Name,Option=Equals,Values=" + parameter,
    "--query",
    "Parameters[].Name",
  ])
  if parameters != Json::array([]) {
    guard parameters == Json::array([Json(parameter)]) else {
      raise InvalidConfiguration("Unexpected CI cleanup parameter.")
    }
    ignore(
      aws_request(options, ["ssm", "delete-parameter", "--name", parameter]),
    )
  }
}

///|
// EC2 LaunchTime is RFC3339 UTC. Parse the calendar through the time library,
// and reject non-UTC offsets rather than silently extending startup leases.
fn instance_launch_ms(value : String) -> Int64 raise {
  guard value.length() >= 20 &&
    value[4:5] == "-" &&
    value[7:8] == "-" &&
    value[10:11] == "T" &&
    value[13:14] == ":" &&
    value[16:17] == ":" else {
    raise InvalidConfiguration("Invalid EC2 launch timestamp.")
  }
  let suffix = value[19:]
  let fraction = if suffix.has_suffix("Z") {
    suffix.strip_suffix("Z").unwrap()
  } else if suffix.has_suffix("+00:00") {
    suffix.strip_suffix("+00:00").unwrap()
  } else {
    raise InvalidConfiguration("EC2 launch timestamp must use UTC.")
  }
  guard fraction.is_empty() ||
    (
      fraction.strip_prefix(".") is Some(digits) &&
      !digits.is_empty() &&
      digits.length() <= 9 &&
      digits.iter().all(c => c.is_ascii_digit())
    ) else {
    raise InvalidConfiguration("EC2 launch timestamp must use UTC.")
  }
  @time.date_time(
    @string.parse_int(value[:4].to_owned()),
    @string.parse_int(value[5:7].to_owned()),
    @string.parse_int(value[8:10].to_owned()),
    hour=@string.parse_int(value[11:13].to_owned()),
    minute=@string.parse_int(value[14:16].to_owned()),
    second=@string.parse_int(value[17:19].to_owned()),
    zone=@time.utc_zone,
  ).to_unix_second() *
  1000L
}

///|
priv enum InstanceStartup {
  Online
  Booting
  TimedOut
}

///|
async fn instance_startup(
  options : ManagedOptions,
  instance_id : String,
  now : Int64,
) -> InstanceStartup {
  let online : Array[String] = @json.from_json(
    aws_request(options, [
      "ssm",
      "describe-instance-information",
      "--filters",
      "Key=InstanceIds,Values=" + instance_id,
      "Key=PingStatus,Values=Online",
      "--query",
      "InstanceInformationList[].InstanceId",
    ]),
  )
  if online.contains(instance_id) {
    return Online
  }
  let launches : Array[String] = @json.from_json(
    aws_request(options, [
      "ec2", "describe-instances", "--instance-ids", instance_id, "--query", "Reservations[].Instances[].LaunchTime",
    ]),
  )
  guard launches.length() == 1 else {
    raise InvalidConfiguration("Cannot establish the EC2 startup deadline.")
  }
  let launch = instance_launch_ms(launches[0])
  guard launch <= now + 30000L else {
    raise InvalidConfiguration("EC2 launch timestamp is in the future.")
  }
  // EC2 Mac cold launches can take 20 minutes even with an AWS base AMI.
  let startup_ms = if options.base.mode == MacOSVM { 1800000L } else { 900000L }
  if now - launch < startup_ms {
    Booting
  } else {
    TimedOut
  }
}

///|
async fn macos_cleanup_expired(
  options : ManagedOptions,
  instance_id : String,
  now : Int64,
) -> Bool {
  // Give the trusted worker time to delete the guest after the server marks
  // the job terminal. An independent deadline bounds cleanup even if the
  // worker remains online or the controller restarts.
  let path = options.state_dir + "/" + instance_id + ".mac-cleanup"
  if @fs.exists(path) {
    guard @protocol.parse_decimal(@fs.read_text(path)) is Some(started) else {
      return true
    }
    now - started >= 60000L
  } else {
    @fs.write_text(path, now.to_string(), permission=0o600)
    false
  }
}
