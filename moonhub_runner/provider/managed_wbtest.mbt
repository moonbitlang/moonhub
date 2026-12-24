///|
fn managed_test_options() -> ManagedOptions {
  {
    base: test_options(),
    name: "test",
    mode: "asg",
    state_dir: "/tmp/not-used",
    registration_token_file: "",
    aws: "aws",
    region: "us-west-2",
    asg: "test-on",
    spot_asg: "test-spot",
    launch_template: "lt-example",
    parameter_prefix: "/moonhub-runner/test",
    instance_types: ["m6a.large", "c6a.large"],
  }
}

///|
test "backend schema exposes only locally allowed instance types and purchase policy" {
  let base = { ..test_options(), mode: LinuxVM, }
  let options = { ..managed_test_options(), base, }
  let defaults = config_defaults(options)
  assert_eq(@protocol.validate_config(config_schema(options), defaults), None)
  assert_eq(defaults.get("instance_type"), Some("m6a.large"))
  assert_eq(defaults.get("standby_workers"), Some("0"))
  assert_eq(defaults.get("template_version"), None)
  assert_eq(defaults.get("runner_image"), None)
  assert_true(
    config_schema(options).all(field => {
      field.name != "template_version" && field.name != "runner_image"
    }),
  )
  let invalid_standby = config_defaults(options)
  invalid_standby["standby_workers"] = "21"
  assert_true(
    @protocol.validate_config(config_schema(options), invalid_standby)
    is Some(_),
  )
  invalid_standby["standby_workers"] = "-1"
  assert_true(
    @protocol.validate_config(config_schema(options), invalid_standby)
    is Some(_),
  )
  defaults["instance_type"] = "p5.48xlarge"
  assert_true(
    @protocol.validate_config(config_schema(options), defaults) is Some(_),
  )
  let vm = {
    ..options,
    mode: "tart",
    base: { ..options.base, mode: MacOSLocalVM, },
  }
  assert_eq(config_schema(vm).length(), 4)
  assert_eq(
    @protocol.validate_config(config_schema(vm), config_defaults(vm)),
    None,
  )
  let on_demand = { ..options, spot_asg: "", }
  let config = config_defaults(on_demand)
  config["purchase_policy"] = "spot-with-on-demand-fallback"
  assert_true(
    @protocol.validate_config(config_schema(on_demand), config) is Some(_),
  )
}

///|
test "ASG AWS diagnostics retain only the API error code" {
  assert_eq(
    aws_error_code(
      "\naws: [ERROR]: An error occurred (AccessDenied) when calling the UpdateAutoScalingGroup operation: sensitive details\n",
    ),
    Some("AccessDenied"),
  )
  assert_eq(
    aws_error_code(
      "An error occurred (Client.UnauthorizedOperation) when calling the RunInstances operation: sensitive details",
    ),
    Some("Client.UnauthorizedOperation"),
  )
  assert_eq(aws_error_code("aws: [ERROR]: an endpoint URL"), None)
  assert_eq(
    aws_error_code(
      "An error occurred (unexpected value) when calling the operation",
    ),
    None,
  )
}

///|
test "ASG resolves the launch template default only for initialization or new capacity" {
  assert_eq(
    parse_default_template_version(Json::array([Json::number(12.0)])),
    "12",
  )
  assert_eq(should_read_published_template(false, 1, 0, -1, -1), false)
  assert_eq(should_read_published_template(true, 1, 1, -1, -1), false)
  assert_eq(should_read_published_template(true, 1, 0, -1, -1), true)
  assert_eq(should_read_published_template(true, 1, 0, 1, 0), false)
  assert_eq(should_read_published_template(true, 2, 1, 1, 0), true)
  assert_eq(should_read_published_template(true, 2, 0, 2, 1), true)
  assert_eq(should_read_published_template(true, 1, 0, 2, 0), true)
  assert_eq(should_read_published_template(true, 2, 0, 1, 0), true)
  assert_eq(should_read_published_template(true, 2, 1, 2, 0), true)
  // A failed reconciliation resets the demand watermark so the same unmet
  // capacity demand reads the default again on its next attempt.
  assert_eq(should_read_published_template(true, 2, 1, -1, -1), true)
}

///|
test "ASG rejects invalid launch template default versions" {
  for
    result in [
      Json::array([]),
      Json::array([Json::number(0.0)]),
      Json::array([Json::number(1.5)]),
      Json::array([Json::number(1.0), Json::number(2.0)]),
    ] {
    ignore(parse_default_template_version(result)) catch {
      InvalidConfiguration(_) => continue
      _ => continue
    }
    assert_true(false)
  }
}

///|
test "ASG capacity counts busy tasks and queued jobs, respects cap and pause" {
  let options = managed_test_options()
  let config = config_defaults(options)
  config["max_workers"] = "3"
  let busy : @protocol.WorkerView = {
    id: "1",
    key: "i-example",
    state: "busy",
    draining: false,
    applied_revision: "1",
    last_seen_ms: "1",
    idle_since_ms: "1",
    active_attempts: 1,
  }
  let snapshot : @protocol.ProviderSnapshot = {
    environments: None,
    version: 1,
    id: "1",
    mode: "asg",
    paused: false,
    config_revision: "1",
    schema: config_schema(options),
    config,
    queued_jobs: 1,
    workers: [busy],
  }
  assert_eq(desired_workers(snapshot), 2)
  assert_eq(desired_workers({ ..snapshot, queued_jobs: 10, }), 3)
  assert_eq(desired_workers({ ..snapshot, paused: true, }), 0)
  assert_eq(desired_workers({ ..snapshot, workers: [], queued_jobs: 0, }), 0)
  config["standby_workers"] = "1"
  assert_eq(desired_workers({ ..snapshot, workers: [], queued_jobs: 0, }), 1)
  assert_eq(desired_workers({ ..snapshot, queued_jobs: 0, }), 2)
  assert_eq(desired_workers(snapshot), 3)
  assert_eq(desired_workers({ ..snapshot, queued_jobs: 10, }), 3)
  assert_eq(desired_workers({ ..snapshot, paused: true, }), 0)
  config["standby_workers"] = "20"
  assert_eq(desired_workers({ ..snapshot, workers: [], queued_jobs: 0, }), 3)
}

///|
test "Windows ASG bootstrap uses PowerShell and keeps credentials out of history" {
  let (document, command) = worker_bootstrap_command(
    "us-west-2", "/moonhub-runner/windows/i-example", "windows",
  )
  assert_eq(document, "AWS-RunPowerShellScript")
  assert_true(command.contains("C:/moonhub/ci-host.ps1"))
  assert_true(
    command.contains("-BootstrapParameter '/moonhub-runner/windows/i-example'"),
  )
  assert_true(command.contains("-Region 'us-west-2'"))
  assert_true(!command.contains("systemd"))
  let (document, command) = worker_bootstrap_command(
    "us-west-2", "/moonhub-runner/linux/i-example", "linux",
  )
  assert_eq(document, "AWS-RunShellScript")
  assert_true(command.contains("systemd-run"))
  assert_true(command.contains("moonhub-ci-host"))
  let legacy : WorkerBootstrap = @json.from_json(
    @json.parse(
      "{\"server\":\"https://example.com\",\"token\":\"" +
      "a".repeat(64) +
      "\",\"allow_http\":false,\"runner_image\":\"runner:v1\"}",
    ),
  )
  assert_eq(legacy.linux_ci, None)
}

///|
test "AMI platform is optional for Linux and explicit for Windows" {
  let linux : Array[WorkerImage] = @json.from_json(
    @json.parse("[{\"architecture\":\"x86_64\",\"platform\":null}]"),
  )
  assert_eq(linux[0].architecture, "x86_64")
  assert_eq(linux[0].platform, None)
  let windows : Array[WorkerImage] = @json.from_json(
    @json.parse("[{\"architecture\":\"x86_64\",\"platform\":\"windows\"}]"),
  )
  assert_eq(windows[0].platform, Some("windows"))
}

///|
test "EC2 startup timestamps accept only valid UTC instants" {
  for
    value in [
      "1970-01-01T00:00:00Z", "1970-01-01T00:00:00+00:00", "1970-01-01T00:00:00.123Z",
      "1970-01-01T00:00:00.123456+00:00",
    ] {
    assert_eq(instance_launch_ms(value), 0L)
  }
  assert_eq(instance_launch_ms("1970-01-01T00:00:01Z"), 1000L)
  for
    value in [
      "", "1970-01-01", "1970-01-01T00:00:00+01:00", "1970-01-01T00:00:00.badZ",
      "1970-01-01T00:00:00.Z", "1970-13-01T00:00:00Z", "1970-01-01T25:00:00Z",
    ] {
    try instance_launch_ms(value) catch {
      _ => ()
    } noraise {
      _ => fail("accepted invalid EC2 launch timestamp")
    }
  }
}

///|
fn test_options() -> Options {
  {
    server: "https://moonhub.example",
    runner_server: "https://moonhub.example",
    runner_image: "registry.example/moonhub-runner:dev",
    workspace_root: "/tmp/moonhub-provider",
    poll_ms: 1000,
    allow_http: false,
    memory: "512m",
    cpus: "1",
    mode: LinuxVM,
    single_use: false,
  }
}
