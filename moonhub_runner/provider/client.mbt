///|
fn validate_origin(
  server : String,
  allow_http : Bool,
) -> Unit raise ProviderError {
  @client_io.validate_origin(server, allow_http) catch {
    @client_io.InvalidScheme =>
      raise InvalidConfiguration(
        "provider requires HTTPS; plain HTTP needs --allow-http",
      )
    @client_io.InvalidAuthority =>
      raise InvalidConfiguration(
        "server must be an origin without credentials or a path",
      )
  }
}

///|
fn validate_options(options : Options) -> Unit raise ProviderError {
  guard options.mode != WindowsVM || @platform.windows() else {
    raise InvalidConfiguration("Windows VM requires a Windows worker.")
  }
  guard options.mode != LinuxVM || @platform.os() == "linux" else {
    raise InvalidConfiguration("Linux VM execution is only available on Linux.")
  }
  guard options.mode != MacOSVM ||
    (@platform.macos() && @platform.architecture() == "arm64") else {
    raise InvalidConfiguration("Mac ASG requires an Apple Silicon worker.")
  }
  validate_origin(options.server, options.allow_http)
  validate_origin(options.runner_server, options.allow_http)
  if options.mode == WindowsVM {
    return
  }
  guard !options.runner_image.is_empty() &&
    options.runner_image.length() <= 256 &&
    options.runner_image
    .iter()
    .all(ch => {
      ch.to_int() >= 33 &&
      ch.to_int() < 127 &&
      ch != ' ' &&
      ch != '\t' &&
      ch != '\n' &&
      ch != '\r'
    }) else {
    raise InvalidConfiguration("invalid runner image")
  }
  guard options.poll_ms >= 100 &&
    options.poll_ms <= 60000 &&
    !options.memory.is_empty() &&
    !options.cpus.is_empty() else {
    raise InvalidConfiguration("invalid provider limits or polling interval")
  }
}

///|
async fn post_claim(
  options : Options,
  provider_token : String,
  request_id : String,
  attempt_token : String,
  runner_os : String,
  environments : Array[String]?,
  capabilities : Array[String],
) -> @protocol.Assignment? {
  let client = @http.ClientConnection(options.server)
  defer client.close()
  let request : @protocol.ClaimRequest = {
    assignment_version: @protocol.assignment_version,
    capabilities,
    environments,
    runner_os: Some(runner_os),
    version: @protocol.version,
    request_id,
    attempt_token,
  }
  let response = client
    ..request(Post, "/-/runner-api/v1/claims", extra_headers={
      "Authorization": "Bearer " + provider_token,
      "Content-Type": "application/json",
    })
    ..write(@utf8.encode(ToJson::to_json(request).stringify()))
    .end_request()
  guard response.code == 200 else {
    if response.code >= 500 || response.code == 429 {
      raise TransportFailure
    }
    raise Rejected(response.code)
  }
  guard @client_io.read_limited(client, 2097152) is Some(bytes) else {
    raise InvalidConfiguration("claim response is too large")
  }
  let json = @json.parse(@utf8.decode(bytes)) catch {
    _ => raise InvalidConfiguration("claim response is invalid JSON")
  }
  guard json is Object(fields) else {
    raise InvalidConfiguration("claim response is not an object")
  }
  guard fields.get("version") is Some(Number(_, ..)) else {
    raise InvalidConfiguration("claim response has no protocol version")
  }
  let response : @protocol.ClaimResponse = @json.from_json(json) catch {
    _ => raise InvalidConfiguration("claim response has an invalid assignment")
  }
  guard response.version == @protocol.version else {
    raise InvalidConfiguration("unsupported claim response version")
  }
  if response.assignment is Some(assignment) {
    guard assignment.version == @protocol.assignment_version &&
      assignment.job.supported_by(capabilities) else {
      raise InvalidConfiguration("claim requires unavailable capabilities")
    }
  }
  response.assignment
}

///|
async fn claim(
  options : Options,
  provider_token : String,
  capabilities : Array[String],
  runner_os~ : String = if @platform.windows() { "windows" } else { "linux" },
  environments~ : Array[String]? = None,
) -> ClaimedAssignment? {
  let request_id = random_hex(16)
  let attempt_token = random_hex(32)
  let deadline = @env.now().reinterpret_as_int64() + 10000L
  for ;; {
    let result = Some(
      post_claim(
        options, provider_token, request_id, attempt_token, runner_os, environments,
        capabilities,
      ),
    ) catch {
      Rejected(code) if code == 401 || code == 403 => raise Rejected(code)
      Rejected(code) => raise Rejected(code)
      _ => None
    }
    if result is Some(assignment) {
      if assignment is Some(assignment) {
        return Some({ assignment, attempt_token, })
      } else {
        return None
      }
    }
    guard @env.now().reinterpret_as_int64() < deadline else {
      raise TransportFailure
    }
    @async.sleep(100)
  }
}
