///|
extenum @moonback.TypedBox += {
  BodyReadObserver(() -> Unit)
}

///|
/// Optional request-scoped notification after the handler claims the stream.
pub let body_read_observer : @moonback.TypedKey[() -> Unit] = TypedKey(
  name="moonhub.body_read_observer",
  box=callback => BodyReadObserver(callback),
  unbox=value => {
    match value {
      BodyReadObserver(callback) => Some(callback)
      _ => None
    }
  },
)

///|
pub fn form_csrf_token(session : String, scope : String) -> String {
  @crypto.bytes_to_hex_string(
    @crypto.hmac(
      @crypto.SHA256::new(),
      @utf8.encode(session),
      @utf8.encode("moonhub:\{scope}:csrf:v1"),
    ),
  )
}

///|
pub fn request_form_token(
  req : @moonback.Request,
  scope : String,
) -> String raise @domain.AppError {
  guard req.cookie().get(session_cookie_name) is Some(session) else {
    raise @domain.Unauthorized(message="login required")
  }
  form_csrf_token(session, scope)
}

///|
pub fn valid_form_token(expected : String, supplied : String) -> Bool {
  guard expected.length() == 64 && supplied.length() == 64 else { return false }
  let mut difference = 0
  for i = 0; i < expected.length(); i = i + 1 {
    difference = difference | (expected[i].to_int() ^ supplied[i].to_int())
  }
  difference == 0
}

///|
pub async fn read_form(
  req : @moonback.Request,
  limit~ : Int32 = 65536,
) -> Map[String, String] {
  let bytes = FixedArray::make(limit + 1, b'\x00')
  let reader = req.body.reader(no_buffer=true)
  if req.ctx.get_userdata(body_read_observer) is Some(notify) {
    notify()
  }
  let mut length = 0
  while length < bytes.length() {
    let count = reader.read(
      bytes,
      offset=length,
      max_len=bytes.length() - length,
    )
    if count == 0 {
      break
    }
    length += count
  }
  guard length <= limit else {
    raise @domain.BadRequest(message="form is too large")
  }
  let body = @utf8.decode(Bytes::from_array(bytes)[:length]) catch {
    @utf8.Malformed::_ =>
      raise @domain.BadRequest(message="invalid form encoding")
  }
  parse_form(body)
}

///|
pub async fn protected_form(
  req : @moonback.Request,
  scope : String,
  limit~ : Int32 = 65536,
) -> Map[String, String] {
  guard req.headers.get("Sec-Fetch-Site") != Some("cross-site") else {
    raise @domain.Forbidden(message="cross-site request rejected")
  }
  let form = read_form(req, limit~)
  guard valid_form_token(
    request_form_token(req, scope),
    form.get("csrf_token").unwrap_or(""),
  ) else {
    raise @domain.Forbidden(
      message="invalid request token; reload the page and try again",
    )
  }
  form
}

///|
// Allow a 20,000-character body at up to nine URL-encoded bytes per UTF-16
// code unit, plus titles, paths and the other fields in collaboration forms.
pub let collaboration_form_limit : Int32 = 262144

///|
pub fn private_page_headers(
  location? : String,
  refresh~ : Bool = false,
  form_action? : String,
  document_reload~ : Bool = false,
) -> @moonback.Headers {
  let form_policy = match form_action {
    Some(extra) if !extra.is_empty() => "'self' " + extra
    _ => "'self'"
  }
  let headers = @moonback.MutHeaders::from({
    "cache-control": "no-store",
    "content-security-policy": "frame-ancestors 'none'; form-action \{form_policy}; base-uri 'none'",
    "x-frame-options": "DENY",
    "referrer-policy": "same-origin",
  })
  if location is Some(location) {
    headers.set("location", location)
  }
  if refresh {
    headers.set("refresh", "2")
  }
  if document_reload {
    headers.set("x-moonhub-document-reload", "1")
  }
  headers.to_immut()
}
