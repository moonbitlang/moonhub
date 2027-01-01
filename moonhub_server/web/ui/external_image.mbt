///|
pub(all) struct ExternalImageTarget {
  url : String
  host : String
  authority : String
  port : Int32
  path : String
  tls : Bool
  private_allowed : Bool
}

///|
let image_proxy_secret_cache : Ref[Bytes?] = Ref(None)

///|
let test_allowed_origins_override : Ref[Array[String]?] = Ref(None)

///|
pub fn set_external_image_allowed_origins_for_test(
  origins : Array[String]?,
) -> Unit {
  test_allowed_origins_override.val = origins
}

///|
pub fn external_image_allowed_origins() -> Array[String] {
  if test_allowed_origins_override.val is Some(origins) {
    return origins
  }
  match @env.get_env_var("MOONHUB_EXTERNAL_IMAGE_ALLOWED_ORIGINS") {
    Some(raw) => {
      let out : Array[String] = []
      for part in raw.split(",") {
        let trimmed = part.trim().to_owned()
        if !trimmed.is_empty() {
          out.push(trimmed)
        }
      }
      out
    }
    None => []
  }
}

///|
fn external_image_secret() -> Bytes {
  match image_proxy_secret_cache.val {
    Some(secret) => secret
    None => {
      let secret : Bytes = match
        @env.get_env_var("MOONHUB_IMAGE_PROXY_SECRET") {
        Some(raw) if !raw.trim().is_empty() =>
          @utf8.encode(
            @crypto.bytes_to_hex_string(
              @crypto.sha256(@utf8.encode(raw.trim().to_owned())),
            ),
          )
        _ => @utf8.encode(@identity.random_hex(32))
      }
      image_proxy_secret_cache.val = Some(secret)
      secret
    }
  }
}

///|
fn is_valid_dns_label(label : StringView) -> Bool {
  !label.is_empty() &&
  label.length() <= 63 &&
  !label.has_prefix("-") &&
  !label.has_suffix("-") &&
  label
  .iter()
  .all(ch => ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '-')
}

///|
fn is_ipv4_literal(host : String) -> Bool {
  let parts = host.split(".").collect()
  guard parts.length() == 4 else { return false }
  parts
  .iter()
  .all(part => !part.is_empty() && part.iter().all(ch => ch.is_ascii_digit()))
}

///|
fn is_disallowed_hostname(host_lower : String) -> Bool {
  host_lower == "localhost" ||
  host_lower.has_suffix(".localhost") ||
  host_lower.has_suffix(".local") ||
  host_lower.has_suffix(".internal") ||
  host_lower.has_suffix(".arpa") ||
  host_lower.has_suffix(".lan") ||
  host_lower.has_suffix(".localdomain")
}

///|
fn ascii_lower(value : String) -> String {
  let out = StringBuilder()
  for ch in value {
    out.write_char(@cmark_char.to_ascii_lower(ch))
  }
  out.to_string()
}

///|
pub fn parse_external_image_url(
  raw : String,
  allowed_origins~ : Array[String] = external_image_allowed_origins(),
) -> ExternalImageTarget? {
  guard !raw.is_empty() &&
    raw.length() <= 2048 &&
    raw.iter().all(ch => ch.to_int() > 32 && ch.to_int() < 127) &&
    !raw.contains("#") &&
    !raw.contains("\\") else {
    return None
  }
  guard raw.find("://") is Some(scheme_end) else { return None }
  let scheme = ascii_lower(raw[:scheme_end].to_owned())
  let (tls, scheme_prefix) = match scheme {
    "https" => (true, "https://")
    "http" => (false, "http://")
    _ => return None
  }
  let rest = raw[scheme_end + 3:].to_owned()
  guard !rest.is_empty() else { return None }
  let path_start = match (rest.find("/"), rest.find("?")) {
    (Some(s), Some(q)) => if s < q { s } else { q }
    (Some(s), None) => s
    (None, Some(q)) => q
    (None, None) => rest.length()
  }
  let raw_authority = rest[:path_start].to_owned()
  guard !raw_authority.is_empty() &&
    !raw_authority.contains("@") &&
    !raw_authority.contains("[") &&
    !raw_authority.contains("]") else {
    return None
  }
  let (raw_host, port, explicit_port) = match raw_authority.split_once(":") {
    None => (raw_authority, if tls { 443 } else { 80 }, false)
    Some((h, p)) => {
      guard !p.is_empty() && p.iter().all(ch => ch.is_ascii_digit()) else {
        return None
      }
      let parsed = @string.parse_int(p) catch { _ => return None }
      guard parsed >= 1 && parsed <= 65535 else { return None }
      (h.to_owned(), parsed, true)
    }
  }
  let host = ascii_lower(raw_host)
  guard !host.is_empty() && host.length() <= 253 else { return None }
  let canonical_authority = if explicit_port &&
    !((tls && port == 443) || (!tls && port == 80)) {
    "\{host}:\{port}"
  } else {
    host
  }
  let origin = scheme_prefix + canonical_authority
  let origin_with_raw_port = scheme_prefix +
    (if explicit_port { "\{host}:\{port}" } else { host })
  let private_allowed = allowed_origins.contains(origin) ||
    allowed_origins.contains(origin_with_raw_port)
  if !private_allowed {
    // Public external Markdown images must use standard HTTPS (port 443) on a
    // multi-label public DNS hostname (never IP literals, localhost, or alt ports).
    guard tls && port == 443 else { return None }
    guard host.contains(".") &&
      !is_ipv4_literal(host) &&
      !is_disallowed_hostname(host) else {
      return None
    }
    let labels = host.split(".").collect()
    guard labels.length() >= 2 &&
      labels.iter().all(is_valid_dns_label) &&
      !labels[labels.length() - 1].iter().all(ch => ch.is_ascii_digit()) else {
      return None
    }
  } else {
    guard is_ipv4_literal(host) || host.split(".").all(is_valid_dns_label) else {
      return None
    }
  }
  let path = if path_start == rest.length() {
    "/"
  } else {
    let tail = rest[path_start:].to_owned()
    if tail.has_prefix("?") {
      "/" + tail
    } else {
      tail
    }
  }
  let normalized_url = origin + path
  Some({
    url: normalized_url,
    host,
    authority: canonical_authority,
    port,
    path,
    tls,
    private_allowed,
  })
}

///|
fn sign_external_image_url(normalized_url : String) -> String {
  @crypto.bytes_to_hex_string(
    @crypto.hmac(
      @crypto.SHA256::new(),
      external_image_secret(),
      @utf8.encode("moonhub:external-image:v1:" + normalized_url),
    ),
  )
}

///|
pub fn verify_external_image_signature(url : String, supplied : String) -> Bool {
  let expected = sign_external_image_url(url)
  guard expected.length() == 64 && supplied.length() == 64 else { return false }
  let mut diff = 0
  for i = 0; i < expected.length(); i = i + 1 {
    diff = diff | (expected[i].to_int() ^ supplied[i].to_int())
  }
  diff == 0
}

///|
pub fn external_image_proxy_url(normalized_url : String) -> String {
  let sig = sign_external_image_url(normalized_url)
  let encoded = @percent.encode(normalized_url)
  "/-/external-image?url=\{encoded}&sig=\{sig}"
}

///|
pub fn resolve_external_image_url(raw : String) -> String? {
  parse_external_image_url(raw).map(target => {
    external_image_proxy_url(target.url)
  })
}
