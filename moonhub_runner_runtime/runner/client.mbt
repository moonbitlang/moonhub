///|
fn validate_server(
  server : String,
  allow_http : Bool,
) -> Unit raise RunnerError {
  @client_io.validate_origin(server, allow_http) catch {
    @client_io.InvalidScheme =>
      raise InvalidConfiguration(
        "runner requires HTTPS; --allow-http is only for trusted development networks",
      )
    @client_io.InvalidAuthority =>
      raise InvalidConfiguration(
        "server must be an origin without credentials, path, query or fragment",
      )
  }
}

///|
async fn post_once(
  server : String,
  id : String,
  token : String,
  operation : String,
  body : Json,
) -> @protocol.LeaseState {
  let client = @http.ClientConnection(server)
  defer client.close()
  let response = client
    ..request(Post, "/-/runner-api/v1/attempts/\{id}/\{operation}", extra_headers={
      "Authorization": "Bearer " + token,
      "Content-Type": "application/json",
    })
    ..write(@utf8.encode(body.stringify()))
    .end_request()
  guard response.code == 200 else { raise Rejected(response.code) }
  guard @client_io.read_limited(client, 65536) is Some(bytes) else {
    raise InvalidResponse
  }
  let state : @protocol.LeaseState = @json.from_json(
    @json.parse(@utf8.decode(bytes)),
  ) catch {
    _ => raise InvalidResponse
  }
  guard state.version == @protocol.version &&
    state.attempt_id == id &&
    ["leased", "running", "completed"].contains(state.state) else {
    raise InvalidResponse
  }
  state
}

///|
async fn post_retry(
  server : String,
  id : String,
  token : String,
  operation : String,
  body : Json,
  until : Int64,
  attempts : Map[String, (Int32, Int32?)],
) -> (@protocol.LeaseState, Int64) {
  let mut retries = 0
  for ;; {
    attempts[operation] = (retries, None)
    let sent = monotonic_ms()
    guard sent < until else { raise TransportFailure }
    let timeout = Int64::min(5000L, until - sent).to_int()
    let result = Some(
      @async.with_timeout(timeout, () => {
        post_once(server, id, token, operation, body)
      }),
    ) catch {
      Rejected(code) if code < 500 && code != 429 => raise Rejected(code)
      Rejected(code) => {
        attempts[operation] = (retries, Some(code))
        None
      }
      InvalidResponse => raise InvalidResponse
      _ => None
    }
    if result is Some(state) {
      return (state, sent)
    }
    guard monotonic_ms() + 100L < until else { raise TransportFailure }
    @async.sleep(100)
    retries += 1
  }
}

///|
async fn fetch_secrets(
  server : String,
  id : String,
  token : String,
  request : @protocol.SecretRequest,
) -> @protocol.SecretResponse {
  let client = @http.ClientConnection(server)
  defer client.close()
  let response = client
    ..request(Post, "/-/runner-api/v1/attempts/\{id}/secrets", extra_headers={
      "Authorization": "Bearer " + token,
      "Content-Type": "application/json",
    })
    ..write(@utf8.encode(ToJson::to_json(request).stringify()))
    .end_request()
  guard response.code == 200 else { raise Rejected(response.code) }
  // 256 KiB of raw secrets may expand sixfold when JSON escapes controls.
  guard @client_io.read_limited(client, 2097152) is Some(bytes) else {
    raise InvalidResponse
  }
  @json.from_json(@json.parse(@utf8.decode(bytes))) catch {
    _ => raise InvalidResponse
  }
}

///|
async fn read_source_error(
  client : @http.ClientConnection,
  code : Int32,
) -> Unit {
  guard code == 200 else {
    if code < 400 || code >= 500 || [401, 408, 409, 425, 429].contains(code) {
      raise Rejected(code)
    }
    let body = FixedArray::make(4096, b'\x00')
    let mut length = 0
    while length < body.length() {
      let n = client.read_into(body.mut_view(start=length))
      if n == 0 {
        break
      }
      length += n
    }
    let detail = @utf8.decode_lossy(Bytes::from_array(body[:length]))
      .replace_all(old="\r", new=" ")
      .replace_all(old="\n", new=" ")
    raise ServiceFailure(code, detail)
  }
}

///|
async fn fetch_source(server : String, id : String, token : String) -> Bytes {
  let client = @http.ClientConnection(server)
  defer client.close()
  let response = client
    ..request(Get, "/-/runner-api/v1/attempts/\{id}/source", extra_headers={
      "Authorization": "Bearer " + token,
    })
    .end_request()
  read_source_error(client, response.code)
  let bytes = @buffer.Buffer()
  while client.read() is Some(chunk) {
    guard bytes.length().to_int64() + chunk.length().to_int64() <=
      @protocol.max_source_bytes else {
      raise InvalidResponse
    }
    bytes.write_bytesview(chunk[:])
  }
  bytes.to_bytes()
}

///|
async fn fetch_implicit_source(
  server : String,
  id : String,
  token : String,
  path : String,
) -> Unit {
  let client = @http.ClientConnection(server)
  defer client.close()
  let response = client
    ..request(Get, "/-/runner-api/v1/attempts/\{id}/source?format=archive", extra_headers={
      "Authorization": "Bearer " + token,
    })
    .end_request()
  read_source_error(client, response.code)
  let file = @fs.open(
    path,
    mode=WriteOnly,
    create_mode=CreateNew,
    permission=0o600,
  )
  defer file.close()
  while client.read() is Some(chunk) {
    file.write(chunk)
  }
}

///|
fn Runtime::accept(
  self : Runtime,
  state : @protocol.LeaseState,
  sent : Int64,
) -> Unit raise {
  guard state.version == @protocol.version &&
    state.attempt_id == self.assignment.attempt_id &&
    state.execution_id == self.execution_id else {
    raise InvalidResponse
  }
  let lease_until_ms = parse_runner_int64(state.lease_until_ms)
  let server_time_ms = parse_runner_int64(state.server_time_ms)
  let deadline_ms = parse_runner_int64(state.deadline_ms)
  guard parse_runner_int64(state.log_sequence) <= @protocol.max_log_chunks else {
    raise InvalidResponse
  }
  if state.state == "completed" {
    return
  }
  guard lease_until_ms >= server_time_ms &&
    lease_until_ms - server_time_ms <= @protocol.lease_ms else {
    raise InvalidResponse
  }
  let lease = sent + (lease_until_ms - server_time_ms) - 1000L
  self.lease_until = lease
  if deadline_ms > 0L {
    let remaining = deadline_ms - server_time_ms
    guard remaining <= self.assignment.job.timeout_minutes.to_int64() * 60000L else {
      raise InvalidResponse
    }
    let deadline = sent + Int64::max(0L, remaining) - 1000L
    self.deadline = Int64::min(self.deadline, deadline)
  }
  if state.cancel_requested {
    self.stopped = "cancelled"
  }
}

///|
fn Runtime::check_live(self : Runtime) -> Unit raise RunnerError {
  let stopped = if !self.stopped.is_empty() {
    self.stopped
  } else if monotonic_ms() >= self.deadline {
    "timed_out"
  } else if monotonic_ms() >= self.lease_until {
    "lost"
  } else {
    ""
  }
  if !stopped.is_empty() {
    raise Stopped(stopped)
  }
}

///|
async fn Runtime::request(
  self : Runtime,
  operation : String,
  body : Json,
) -> @protocol.LeaseState {
  let until = if self.reporting_until > 0L {
    self.reporting_until
  } else {
    self.lease_until
  }
  let state = try {
    let (state, sent) = (self.post)(operation, body, until)
    self.accept(state, sent)
    state
  } catch {
    err if @async.is_being_cancelled() => raise err
    err => {
      self.communication_error(operation, err)
      raise err
    }
  }
  if state.state == "completed" && operation != "complete" {
    raise Stopped("lost")
  }
  state
}

///|
async fn[T : @json.FromJson] fetch_action_grant(
  server : String,
  id : String,
  token : String,
  operation : String,
  request : Json,
) -> T {
  let client = @http.ClientConnection(server)
  defer client.close()
  let response = client
    ..request(Post, "/-/runner-api/v1/attempts/" + id + "/" + operation, extra_headers={
      "Authorization": "Bearer " + token,
      "Content-Type": "application/json",
    })
    ..write(@utf8.encode(request.stringify()))
    .end_request()
  guard response.code == 200 else { raise Rejected(response.code) }
  guard @client_io.read_limited(client, 16384) is Some(bytes) else {
    raise InvalidResponse
  }
  @json.from_json(@json.parse(@utf8.decode(bytes))) catch {
    _ => raise InvalidResponse
  }
}
