///|
const RESPONSE_LIMIT_MIB : Int32 = 8

///|
pub suberror CliError {
  Invalid(String)
  Rejected(Int32, String, String)
  InvalidResponse
  InvalidHttpResponse(Int32)
  ResponseTooLarge(Int32)
  TimedOut
  WatchTimedOut
  StaleWatch(String)
}

///|
pub fn validate_server(
  value : String,
  allow_http : Bool,
) -> String raise CliError {
  let server = value.trim_end(chars="/").to_owned()
  @client_io.validate_origin(server, allow_http) catch {
    @client_io.InvalidScheme =>
      raise Invalid(
        "HTTPS server required; --allow-http is for trusted local development",
      )
    @client_io.InvalidAuthority =>
      raise Invalid(
        "server must be an origin without credentials, path, query or fragment",
      )
  }
  server
}

///|
fn check_token(token : String) -> Unit raise CliError {
  let prefix = if token.has_prefix("mh_") {
    3
  } else if token.has_prefix("mhr_") {
    4
  } else {
    0
  }
  guard prefix > 0 &&
    token.length() == prefix + 64 &&
    token[prefix:]
    .iter()
    .all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f')) else {
    raise Invalid(
      "a valid MoonHub access token is required; create one in Account > Access tokens, then use auth login --server SERVER --token-file FILE (see auth setup)",
    )
  }
}

///|
pub async fn request_with_method(
  server : String,
  token : String,
  verb : @http.RequestMethod,
  path : String,
  body : Json?,
  allow_http~ : Bool = false,
) -> Json {
  let payload = body.map(value => @utf8.encode(value.stringify()))
  let response = exchange_api(
    server, token, verb, path, payload, "application/json", allow_http,
  ) catch {
    Rejected(status, code, message) as err => {
      let secret = match body {
        Some({ "secret": String(value), .. }) => value
        Some({ "value": String(value), .. }) if path.contains("/secrets/") =>
          value
        _ => ""
      }
      if [token, secret].any(value => {
          !value.is_empty() && (message.contains(value) || code.contains(value))
        }) {
        raise rejected_response(status, Json::null())
      }
      raise err
    }
    err => raise err
  }
  guard response is Some(result) else { raise InvalidResponse }
  result
}

///|
pub async fn request(
  server : String,
  token : String,
  path : String,
  body : Json?,
  allow_http~ : Bool = false,
  raw_body? : Bytes,
) -> Json {
  let (verb, payload, content_type) = match (body, raw_body) {
    (None, None) => (@http.Get, None, "application/json")
    (None, Some(bytes)) => (@http.Post, Some(bytes), "application/octet-stream")
    (Some(body), None) =>
      (@http.Post, Some(@utf8.encode(body.stringify())), "application/json")
    (Some(_), Some(_)) => raise Invalid("choose JSON or a raw request body")
  }
  let response = exchange_api(
    server, token, verb, path, payload, content_type, allow_http,
  ) catch {
    Rejected(status, code, message) as err => {
      // A rejected write may echo the supplied credential in either field.
      let secret = match body {
        Some({ "secret": String(value), .. }) => value
        Some({ "value": String(value), .. }) if path.contains("/secrets/") =>
          value
        _ => ""
      }
      if [token, secret].any(value => {
          !value.is_empty() && (message.contains(value) || code.contains(value))
        }) {
        raise rejected_response(status, Json::null())
      }
      raise err
    }
    err => raise err
  }
  guard response is Some(result) else { raise InvalidResponse }
  result
}

///|
async fn exchange_api(
  server : String,
  token : String,
  verb : @http.RequestMethod,
  path : String,
  payload : Bytes?,
  content_type : String,
  allow_http : Bool,
  passthrough~ : Bool = false,
  upload? : (@fs.File, Int64),
) -> Json? {
  let server = validate_server(server, allow_http)
  check_token(token)
  guard path.has_prefix("/") &&
    !path.has_prefix("//") &&
    !path.contains("\r") &&
    !path.contains("\n") else {
    raise Invalid("invalid API path")
  }
  @async.with_timeout(
    if upload is Some(_) {
      630000
    } else {
      30000
    },
    () => {
      let client = @http.Client(server)
      defer client.close()
      let headers : @http.Headers = {
        "Authorization": "Bearer " + token,
        "Content-Type": content_type,
      }
      if passthrough {
        headers["Accept"] = "application/json"
      }
      if upload is Some((_, size)) {
        headers["Content-Length"] = size.to_string()
      }
      client.request(verb, "/-/api/v1" + path, extra_headers=headers)
      if upload is Some((file, _)) {
        client.write_reader(file)
      } else if payload is Some(bytes) {
        client.write(bytes)
      }
      let response = client.end_request()
      let status = response.code
      let success = status >= 200 && status < 300
      guard @client_io.read_limited(client, RESPONSE_LIMIT_MIB * 1024 * 1024)
        is Some(bytes) else {
        if !success {
          raise rejected_response(status, Json::null())
        }
        raise ResponseTooLarge(status)
      }
      if passthrough && success && bytes.is_empty() {
        return None
      }
      let json = @json.parse(@utf8.decode(bytes), preserve_number_repr=true) catch {
        _ if !success => raise rejected_response(status, Json::null())
        _ => raise InvalidHttpResponse(status)
      }
      guard success else { raise rejected_response(status, json) }
      Some(json)
    },
    error=TimedOut,
  )
}

///|
async fn request_oauth_json(
  server : String,
  path : String,
  body : Json,
  allow_http~ : Bool = false,
) -> (Int32, Json) {
  let server = validate_server(server, allow_http)
  guard path.has_prefix("/-/oauth/") &&
    !path.contains("\r") &&
    !path.contains("\n") else {
    raise Invalid("invalid OAuth path")
  }
  let payload = @utf8.encode(body.stringify())
  @async.with_timeout(
    30000,
    () => {
      let client = @http.Client(server)
      defer client.close()
      let headers : @http.Headers = {
        "Content-Type": "application/json",
        "Accept": "application/json",
      }
      client.request(@http.Post, path, extra_headers=headers)
      client.write(payload)
      let response = client.end_request()
      let status = response.code
      let success = status >= 200 && status < 300
      guard @client_io.read_limited(client, RESPONSE_LIMIT_MIB * 1024 * 1024)
        is Some(bytes) else {
        if !success {
          raise rejected_response(status, Json::null())
        }
        raise ResponseTooLarge(status)
      }
      let json = @json.parse(@utf8.decode(bytes), preserve_number_repr=true) catch {
        _ if !success => raise rejected_response(status, Json::null())
        _ => raise InvalidHttpResponse(status)
      }
      (status, json)
    },
    error=TimedOut,
  )
}

///|
fn rejected_response(status : Int32, body : Json) -> CliError {
  let fallback_code = match status {
    400 => "invalid_request"
    401 => "unauthorized"
    403 => "forbidden"
    404 => "not_found"
    409 => "conflict"
    413 => "limit_exceeded"
    429 => "rate_limited"
    503 => "service_unavailable"
    _ => "http_error"
  }
  let standard : @v1.ErrorResponse? = Some(decode_response(body)) catch {
    _ => None
  }
  if standard is Some(response) {
    return Rejected(status, response.error.code, response.error.message)
  }
  let (code, message) = match body {
    { "error": { "message": String(message), .. }, .. } =>
      (fallback_code, message)
    { "message": String(message), .. } => (fallback_code, message)
    _ => (fallback_code, "request rejected")
  }
  Rejected(status, code, message)
}

///|
fn escape(value : String) -> String {
  let output = StringBuilder()
  for byte in @utf8.encode(value) {
    let ch = byte.to_int()
    if (ch >= 48 && ch <= 57) ||
      (ch >= 65 && ch <= 90) ||
      (ch >= 97 && ch <= 122) ||
      [45, 46, 95, 126].contains(ch) {
      output.write_char(ch.unsafe_to_char())
    } else {
      let hex = "0123456789ABCDEF"
      output.write_char('%')
      output.write_char(hex[ch / 16].to_int().unsafe_to_char())
      output.write_char(hex[ch % 16].to_int().unsafe_to_char())
    }
  }
  output.to_string()
}

///|
fn decimal(value : String) -> String raise CliError {
  guard !value.is_empty() &&
    value.length() <= 19 &&
    value.iter().all(ch => ch.is_ascii_digit()) &&
    !value.has_prefix("0") else {
    raise Invalid("positive decimal number required")
  }
  ignore(
    @string.parse_int64(value) catch {
      _ => raise Invalid("number out of range")
    },
  )
  value
}

///|
// Terminal display must not execute control sequences from repository content.
pub fn terminal_text(value : String, multiline~ : Bool = false) -> String {
  let result = StringBuilder()
  for ch in value.iter() {
    result.write_char(
      if (ch.to_int() < 32 && !(multiline && (ch == '\n' || ch == '\t'))) ||
        (ch.to_int() >= 127 && ch.to_int() <= 159) {
        ' '
      } else {
        ch
      },
    )
  }
  result.to_string()
}

///|
fn[T : @json.FromJson] decode_response(value : Json) -> T raise CliError {
  @json.from_json(value) catch {
    _ => raise InvalidResponse
  }
}
