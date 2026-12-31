///|
pub fn field(
  fields : Map[String, Json],
  key : String,
  fallback? : String,
) -> String raise {
  match fields.get(key) {
    Some(String(value)) => value
    None if fallback is Some(value) => value
    _ => raise @domain.BadRequest(message="string field required: \{key}")
  }
}

///|
pub fn number(value : String, zero~ : Bool = false) -> Int64 raise {
  guard !value.is_empty() &&
    value.length() <= 19 &&
    value.iter().all(ch => ch.is_ascii_digit()) &&
    (value == "0" || !value.has_prefix("0")) else {
    raise @domain.BadRequest(message="canonical decimal number required")
  }
  let parsed = @string.parse_int64(value) catch {
    _ => raise @domain.BadRequest(message="invalid number")
  }
  guard parsed > 0L || (zero && parsed == 0L) else {
    raise @domain.BadRequest(message="positive number required")
  }
  parsed
}

///|
pub fn page(req : @moonback.Request) -> Int64 raise {
  let page = number(req.query().get("page").unwrap_or("1"))
  guard page <= @domain.max_page else {
    raise @domain.BadRequest(message="invalid page")
  }
  page
}

///|
pub async fn json_body(
  req : @moonback.Request,
  allowed : Array[String],
  body_limit~ : Int32 = 65536,
  preserve_number_repr~ : Bool = false,
  allow_empty~ : Bool = false,
  on_read? : () -> Unit,
) -> Map[String, Json] {
  let mime = req.headers
    .get("content-type")
    .unwrap_or("")
    .split(";")
    .next()
    .unwrap_or("")
  let is_json = mime.trim().to_lower() == "application/json"
  guard allow_empty || is_json else {
    raise @domain.BadRequest(message="application/json required")
  }
  let bytes : Array[Byte] = []
  let reader = req.body.reader()
  if on_read is Some(notify) {
    notify()
  }
  @async.with_timeout(
    10000,
    () => {
      while reader.read_some(max_len=4096) is Some(chunk) {
        guard bytes.length() + chunk.length() <= body_limit else {
          raise @domain.BadRequest(message="request body is too large")
        }
        for byte in chunk {
          bytes.push(byte)
        }
      }
    },
    error=@domain.BadRequest(message="request body timed out"),
  )
  if allow_empty && bytes.is_empty() {
    return Map([])
  }
  if !is_json {
    raise @domain.BadRequest(message="application/json required")
  }
  let json = @json.parse(
    @utf8.decode(Bytes::from_array(bytes)),
    preserve_number_repr~,
  ) catch {
    _ => raise @domain.BadRequest(message="invalid UTF-8 JSON body")
  }
  guard json is Object(fields) else {
    raise @domain.BadRequest(message="JSON object required")
  }
  for key, _ in fields {
    guard allowed.contains(key) else {
      raise @domain.BadRequest(message="unsupported request field: \{key}")
    }
  }
  fields
}

///|
pub fn bool_field(
  fields : Map[String, Json],
  key : String,
  fallback : Bool,
) -> Bool raise {
  match fields.get(key) {
    None => fallback
    Some(True) => true
    Some(False) => false
    _ => raise @domain.BadRequest(message="boolean field required: " + key)
  }
}

///|
pub fn pagination(req : @moonback.Request) -> (Int32, Int32) raise {
  let page = page(req)
  let per_page = number(
    req.query().get("per_page").unwrap_or(@domain.default_per_page.to_string()),
  )
  guard per_page <= @domain.max_per_page else {
    raise @domain.BadRequest(message="invalid per_page")
  }
  (page.to_int(), per_page.to_int())
}

///|
// Preserve parse_int64's accepted syntax for resource IDs.
pub fn resource_id(req : @moonback.Request, label : String) -> Int64 raise {
  guard req.params.get("id") is Some(value) else {
    raise @domain.BadRequest(message="missing " + label)
  }
  let id = @string.parse_int64(value) catch {
    _ => raise @domain.BadRequest(message="invalid " + label + " number")
  }
  guard id > 0L else {
    raise @domain.BadRequest(message="invalid " + label + " number")
  }
  id
}

///|
pub fn authorization_token(
  req : @moonback.Request,
  schemes : Array[String],
  message : String,
  max_header? : Int32,
  max_token? : Int32,
) -> String? raise {
  guard req.headers.get("sec-fetch-site") != Some("cross-site") else {
    raise @domain.Forbidden(message="cross-site request rejected")
  }
  let headers = req.headers.get_all("authorization")
  if headers.is_empty() {
    return None
  }
  guard headers.length() == 1 &&
    max_header.map(limit => headers[0].length() <= limit).unwrap_or(true) &&
    headers[0].split_once(" ") is Some((scheme, token)) &&
    schemes.contains(scheme.to_lower().to_owned()) &&
    max_token.map(limit => token.length() <= limit).unwrap_or(true) else {
    raise @domain.Unauthorized(message~)
  }
  Some(token.to_owned())
}

///|
pub fn response_handler(
  handler : async (@moonback.Request, @moonback.Responder) -> Unit,
  error : (Error) -> (Int32, Json),
) -> @moonback.Handler {
  (req, res) => {
    let committed = Ref(false)
    let tracked = @moonback.Responder((status, headers) => {
      let writer = res.respond(status~, headers~)
      committed.val = true
      writer
    })
    handler(req, tracked) catch {
      err => {
        guard !committed.val else { raise err }
        let (status, json) = error(err)
        let headers : Map[String, String] = {
          "Cache-Control": "no-store",
          "Connection": "close",
        }
        if status == 503 {
          headers["Retry-After"] = "2"
        }
        res.send_json(json, status~, headers~)
      }
    }
  }
}

///|
/// Give bare router misses the adapter's error contract.
pub fn rest_error_middleware(
  wrap : (@moonback.Handler) -> @moonback.Handler,
) -> @moonback.Middleware {
  Middleware(next => {
    wrap((req, res) => {
      let mapped = @moonback.Responder((status, headers) => {
        if status == 404 && headers.get("content-type") is None {
          raise @domain.NotFound(message="Not Found")
        }
        res.respond(status~, headers~)
      })
      next(req, mapped)
    })
  })
}
