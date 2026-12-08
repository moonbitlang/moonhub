///|
test "configuration schema rejects unknown values, duplicates and unsafe integer input" {
  let count : @protocol.ConfigField = {
    name: "count",
    title: "Count",
    kind: "integer",
    required: true,
    minimum: 1,
    maximum: 20,
    choices: [],
    help: "Workers",
  }
  let mode : @protocol.ConfigField = {
    name: "mode",
    title: "Mode",
    kind: "choice",
    required: true,
    minimum: 0,
    maximum: 0,
    choices: ["spot", "on-demand"],
    help: "Policy",
  }
  assert_eq(
    @protocol.validate_config([count, mode], { "count": "2", "mode": "spot" }),
    None,
  )
  for value in ["0", "21", "01", "-1", "1.5", "2\n", "9223372036854775808"] {
    assert_true(
      @protocol.validate_config([count], { "count": value }) is Some(_),
    )
  }
  assert_true(
    @protocol.validate_config([count, count], { "count": "2" }) is Some(_),
  )
  assert_true(
    @protocol.validate_config([mode], { "mode": "unknown" }) is Some(_),
  )
  assert_true(
    @protocol.validate_config([count], { "count": "2", "aws_secret": "hidden" })
    is Some(_),
  )
  assert_true(
    @protocol.validate_config([{ ..count, name: "bad-name", }], {}) is Some(_),
  )
}

///|
test "legacy worker messages omit version 2 environment fields" {
  let legacy_request =
    #|{"version":1,"state":"ready","applied_revision":"4","environments":["1"]}
  let request : @protocol.WorkerSyncRequest = @json.from_json(
    @json.parse(legacy_request),
  )
  assert_eq(request.environment_protocol, None)
  assert_eq(request.environments, Some(["1"]))
  assert_eq(request.historical_environment_after, None)
  let legacy_snapshot =
    #|{"version":1,"provider_id":"1","worker_id":"2","paused":false,"draining":false,"config_revision":"4","config":{}}
  let snapshot : @protocol.WorkerSnapshot = @json.from_json(
    @json.parse(legacy_snapshot),
  )
  assert_true(snapshot.historical_environment is None)
  assert_true(snapshot.environments is None)
  assert_eq(snapshot.historical_environment_after, None)
}

///|
test "version 2 messages accept absent cursors and preserve decimal cursor precision" {
  let request : @protocol.WorkerSyncRequest = @json.from_json(
    @json.parse(
      (
        #|{"version":1,"state":"ready","applied_revision":"4","environment_protocol":2,"environments":["1"]}
      ),
    ),
  )
  assert_eq(request.historical_environment_after, None)
  let request = {
    ..request,
    historical_environment_after: Some("9223372036854775807"),
  }
  let decoded : @protocol.WorkerSyncRequest = @json.from_json(
    ToJson::to_json(request),
  )
  assert_eq(
    decoded.historical_environment_after,
    request.historical_environment_after,
  )
  let snapshot : @protocol.WorkerSnapshot = @json.from_json(
    @json.parse(
      (
        #|{"version":1,"provider_id":"1","worker_id":"2","paused":false,"draining":false,"config_revision":"4","config":{},"historical_environment_after":"0"}
      ),
    ),
  )
  assert_eq(snapshot.historical_environment_after, Some("0"))
}
