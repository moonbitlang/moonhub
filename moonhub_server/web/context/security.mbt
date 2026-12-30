///|
const DEFAULT_CSP : String = "frame-ancestors 'none'; base-uri 'self'; object-src 'none'"

///|
fn forwarded_proto_is_https(header : StringView) -> Bool {
  for entry in header.split(",") {
    for param in entry.split(";") {
      if param.trim().to_owned().to_lower() == "proto=https" {
        return true
      }
    }
  }
  false
}

///|
/// Return true when the request arrived over HTTPS (via reverse-proxy headers)
/// or when secure cookies are unconditionally required by configuration.
pub fn request_is_https(req : @moonback.Request) -> Bool {
  if @env.get_env_var("MOONHUB_SECURE_COOKIES").map(v => v.trim().to_lower()) ==
    Some("true") {
    return true
  }
  if req.headers.get("x-forwarded-proto") is Some(proto) {
    let first = proto.split(",").next().unwrap_or("").trim().to_owned()
    if first.to_lower() == "https" {
      return true
    }
  }
  if req.headers.get("forwarded") is Some(forwarded) &&
    forwarded_proto_is_https(forwarded) {
    return true
  }
  false
}

///|
fn cookie_has_secure_attr(header : StringView) -> Bool {
  for part in header.split(";") {
    if part.trim().to_owned().to_lower() == "secure" {
      return true
    }
  }
  false
}

///|
fn upgrade_set_cookie_secure(headers : @moonback.MutHeaders) -> Unit {
  let existing = headers.get_all("set-cookie")
  if existing.is_empty() {
    return
  }
  let updated : Array[String] = []
  let mut changed = false
  for cookie in existing {
    if cookie_has_secure_attr(cookie) {
      updated.push(cookie.to_owned())
    } else {
      changed = true
      updated.push(cookie.to_owned() + "; Secure")
    }
  }
  if changed {
    headers.remove("set-cookie")
    for cookie in updated {
      headers.add("Set-Cookie", cookie)
    }
  }
}

///|
fn set_default_header(
  headers : @moonback.MutHeaders,
  name : String,
  value : String,
) -> Unit {
  if headers.get(name) is None {
    headers.set(name, value)
  }
}

///|
/// Root HTTP middleware that applies defensive default security headers without
/// overriding stricter per-route policies (such as sandboxed attachments or
/// no-referrer flows) and ensures Set-Cookie headers carry `Secure` over HTTPS.
pub fn http_security_headers_middleware() -> @moonback.Middleware {
  Middleware(next => {
    (req, res) => {
      let https = request_is_https(req)
      let wrapped = @moonback.Responder((status, headers) => {
        let updated = headers.to_mut()
        set_default_header(updated, "X-Content-Type-Options", "nosniff")
        set_default_header(updated, "X-Frame-Options", "DENY")
        set_default_header(
          updated, "Referrer-Policy", "strict-origin-when-cross-origin",
        )
        set_default_header(updated, "Content-Security-Policy", DEFAULT_CSP)
        if https {
          upgrade_set_cookie_secure(updated)
        }
        res.respond(status~, headers=updated)
      })
      next(req, wrapped)
    }
  })
}
