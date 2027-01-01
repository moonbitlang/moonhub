///|
const MAX_EXTERNAL_IMAGE_BYTES : Int32 = 5242880

///|
const MAX_EXTERNAL_SVG_BYTES : Int32 = 262144

///|
const MAX_EXTERNAL_IMAGE_DIMENSION : Int32 = 8192

///|
const MAX_EXTERNAL_SVG_DIMENSION : Int32 = 4096

///|
const MAX_EXTERNAL_IMAGE_PIXELS : Int64 = 33554432L

///|
const MAX_EXTERNAL_IMAGE_REDIRECTS : Int32 = 3

///|
const MAX_EXTERNAL_IMAGE_HEADER_BYTES : Int32 = 16384

///|
const EXTERNAL_IMAGE_TIMEOUT_MS : Int32 = 8000

///|
let external_image_slots : @async.Semaphore = @async.Semaphore(16)

///|
priv suberror ExternalImageError {
  Blocked
  UnsupportedMedia
  PayloadTooLarge
  UpstreamFailure
}

///|
priv enum VerifiedExternalImage {
  Raster(String, Bytes)
  Svg(Bytes)
}

///|
fn external_public_address(addr : @socket.Addr) -> Bool {
  if addr.is_ipv6() {
    return false
  }
  let ip = addr.ip()
  let a = ip >> 24
  let b = (ip >> 16) & 255
  !(a == 0 ||
  a == 10 ||
  a == 127 ||
  a >= 224 ||
  (a == 100 && b >= 64 && b <= 127) ||
  (a == 169 && b == 254) ||
  (a == 172 && b >= 16 && b <= 31) ||
  (a == 192 && (b == 168 || b == 0 || b == 2)) ||
  (a == 198 && (b == 18 || b == 19 || b == 51)) ||
  (a == 203 && b == 0))
}

///|
fn read_u16_be(bytes : Bytes, off : Int32) -> Int32 {
  (bytes[off].to_int() << 8) | bytes[off + 1].to_int()
}

///|
fn read_u16_le(bytes : Bytes, off : Int32) -> Int32 {
  bytes[off].to_int() | (bytes[off + 1].to_int() << 8)
}

///|
fn read_u32_be(bytes : Bytes, off : Int32) -> Int64 {
  (bytes[off].to_int64() << 24) |
  (bytes[off + 1].to_int64() << 16) |
  (bytes[off + 2].to_int64() << 8) |
  bytes[off + 3].to_int64()
}

///|
fn valid_raster_dimensions(width : Int64, height : Int64) -> Bool {
  width >= 1L &&
  height >= 1L &&
  width <= MAX_EXTERNAL_IMAGE_DIMENSION.to_int64() &&
  height <= MAX_EXTERNAL_IMAGE_DIMENSION.to_int64() &&
  width * height <= MAX_EXTERNAL_IMAGE_PIXELS
}

///|
fn parse_jpeg_dimensions(bytes : Bytes) -> (Int64, Int64)? {
  guard bytes.length() >= 4 &&
    bytes[0] == b'\xff' &&
    bytes[1] == b'\xd8' &&
    bytes[bytes.length() - 2] == b'\xff' &&
    bytes[bytes.length() - 1] == b'\xd9' else {
    return None
  }
  let mut i = 2
  while i + 3 < bytes.length() {
    if bytes[i] != b'\xff' {
      return None
    }
    while i < bytes.length() && bytes[i] == b'\xff' {
      i += 1
    }
    guard i < bytes.length() else { return None }
    let marker = bytes[i].to_int()
    i += 1
    if marker == 0xd8 ||
      marker == 0xd9 ||
      marker == 0x01 ||
      (marker >= 0xd0 && marker <= 0xd7) {
      continue
    }
    guard i + 1 < bytes.length() else { return None }
    let seg_len = read_u16_be(bytes, i)
    guard seg_len >= 2 && i + seg_len <= bytes.length() else { return None }
    if (marker >= 0xc0 && marker <= 0xc3) ||
      (marker >= 0xc5 && marker <= 0xc7) ||
      (marker >= 0xc9 && marker <= 0xcb) ||
      (marker >= 0xcd && marker <= 0xcf) {
      guard seg_len >= 7 else { return None }
      let height = read_u16_be(bytes, i + 3).to_int64()
      let width = read_u16_be(bytes, i + 5).to_int64()
      return Some((width, height))
    }
    if marker == 0xda {
      return None
    }
    i += seg_len
  }
  None
}

///|
fn parse_webp_dimensions(bytes : Bytes) -> (Int64, Int64)? {
  guard bytes.length() >= 30 && bytes[:4] == b"RIFF" && bytes[8:12] == b"WEBP" else {
    return None
  }
  if bytes[12:16] == b"VP8X" {
    let w = (
        bytes[24].to_int() |
        (bytes[25].to_int() << 8) |
        (bytes[26].to_int() << 16)
      ) +
      1
    let h = (
        bytes[27].to_int() |
        (bytes[28].to_int() << 8) |
        (bytes[29].to_int() << 16)
      ) +
      1
    Some((w.to_int64(), h.to_int64()))
  } else if bytes[12:16] == b"VP8L" {
    guard bytes[20] == b'\x2f' else { return None }
    let bits = bytes[21].to_int() |
      (bytes[22].to_int() << 8) |
      (bytes[23].to_int() << 16) |
      (bytes[24].to_int() << 24)
    let w = (bits & 0x3fff) + 1
    let h = ((bits >> 14) & 0x3fff) + 1
    Some((w.to_int64(), h.to_int64()))
  } else if bytes[12:16] == b"VP8 " {
    guard bytes[23] == b'\x9d' && bytes[24] == b'\x01' && bytes[25] == b'\x2a' else {
      return None
    }
    let w = read_u16_le(bytes, 26) & 0x3fff
    let h = read_u16_le(bytes, 28) & 0x3fff
    Some((w.to_int64(), h.to_int64()))
  } else {
    None
  }
}

///|
fn is_ascii_space(ch : Char) -> Bool {
  ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '\u{0c}'
}

///|
fn is_xml_name_char(ch : Char) -> Bool {
  ch.is_ascii_alphabetic() ||
  ch.is_ascii_digit() ||
  ch == '-' ||
  ch == '_' ||
  ch == ':' ||
  ch == '.'
}

///|
fn contains_ascii_ci(haystack : String, needle_lower : String) -> Bool {
  haystack.to_lower().contains(needle_lower)
}

///|
fn parse_svg_numeric_length(raw : String) -> Int32? {
  let trimmed = raw.trim().to_owned()
  guard !trimmed.is_empty() else { return None }
  let digits = StringBuilder()
  for ch in trimmed {
    if ch.is_ascii_digit() {
      digits.write_char(ch)
    } else if ch == '.' {
      break
    } else if digits.is_empty() {
      return None
    } else {
      break
    }
  }
  let text = digits.to_string()
  guard !text.is_empty() else { return None }
  Some(@string.parse_int(text)) catch {
    _ => None
  }
}

///|
fn is_safe_svg_attribute(name_lower : String, value : String) -> Bool {
  if name_lower == "xmlns" {
    return value == "http://www.w3.org/2000/svg"
  }
  if name_lower == "xmlns:xlink" {
    return value == "http://www.w3.org/1999/xlink"
  }
  if name_lower.has_prefix("on") {
    return false
  }
  let val_lower = value.to_lower()
  if val_lower.contains("javascript:") ||
    val_lower.contains("vbscript:") ||
    val_lower.contains("data:") ||
    val_lower.contains("http:") ||
    val_lower.contains("https:") ||
    val_lower.contains("//") ||
    val_lower.contains("@import") ||
    val_lower.contains("expression(") ||
    val_lower.contains("&#") {
    return false
  }
  if name_lower == "href" ||
    name_lower == "xlink:href" ||
    name_lower == "src" ||
    name_lower == "action" ||
    name_lower == "formaction" {
    let trimmed = value.trim().to_owned()
    guard trimmed.has_prefix("#") && trimmed.length() > 1 else { return false }
  }
  if name_lower == "width" || name_lower == "height" {
    if parse_svg_numeric_length(value) is Some(n) {
      guard n >= 0 && n <= MAX_EXTERNAL_SVG_DIMENSION else { return false }
    }
  }
  true
}

///|
fn is_disallowed_svg_tag(tag_lower : String) -> Bool {
  let local_name = match tag_lower.split_once(":") {
    Some((_, rhs)) => rhs.to_owned()
    None => tag_lower
  }
  match local_name {
    "script"
    | "foreignobject"
    | "iframe"
    | "object"
    | "embed"
    | "applet"
    | "meta"
    | "link"
    | "base"
    | "form"
    | "input"
    | "button"
    | "textarea"
    | "select"
    | "audio"
    | "video"
    | "source"
    | "image"
    | "feimage"
    | "use"
    | "set"
    | "animate"
    | "animatetransform"
    | "animatemotion"
    | "discard"
    | "handler"
    | "listener"
    | "a" => true
    _ => false
  }
}

///|
fn validate_safe_svg(bytes : Bytes) -> Bool {
  guard !bytes.is_empty() && bytes.length() <= MAX_EXTERNAL_SVG_BYTES else {
    return false
  }
  let text = @utf8.decode(bytes) catch { _ => return false }
  if text.contains("\u{00}") {
    return false
  }
  let lower = text.to_lower()
  if lower.contains("<!doctype") ||
    lower.contains("<!entity") ||
    lower.contains("<!element") ||
    lower.contains("<!attlist") ||
    lower.contains("<![cdata[") ||
    lower.contains("javascript:") ||
    lower.contains("vbscript:") ||
    lower.contains("@import") ||
    lower.contains("expression(") {
    return false
  }
  let chars = text.to_array()
  let n = chars.length()
  let mut i = 0
  let mut seen_root = false
  let mut in_style = false
  let style_buf = StringBuilder()
  while i < n {
    let ch = chars[i]
    if ch != '<' {
      if in_style {
        style_buf.write_char(ch)
      }
      i += 1
      continue
    }
    guard i + 1 < n else { return false }
    // XML processing instruction <?...?>
    if chars[i + 1] == '?' {
      let mut j = i + 2
      let mut closed = false
      while j + 1 < n {
        if chars[j] == '?' && chars[j + 1] == '>' {
          i = j + 2
          closed = true
          break
        }
        j += 1
      }
      guard closed else { return false }
      continue
    }
    // XML comment <!-- ... -->
    if i + 3 < n &&
      chars[i + 1] == '!' &&
      chars[i + 2] == '-' &&
      chars[i + 3] == '-' {
      let mut j = i + 4
      let mut closed = false
      while j + 2 < n {
        if chars[j] == '-' && chars[j + 1] == '-' && chars[j + 2] == '>' {
          i = j + 3
          closed = true
          break
        }
        j += 1
      }
      guard closed else { return false }
      continue
    }
    // Reject any other <!...> declaration.
    if chars[i + 1] == '!' {
      return false
    }
    let closing = chars[i + 1] == '/'
    i += if closing { 2 } else { 1 }
    let tag_start = i
    while i < n && is_xml_name_char(chars[i]) {
      i += 1
    }
    guard i > tag_start else { return false }
    let tag_name = String::from_array(chars[tag_start:i].to_owned()).to_lower()
    if !seen_root {
      guard !closing && (tag_name == "svg" || tag_name.has_suffix(":svg")) else {
        return false
      }
      seen_root = true
    }
    guard !is_disallowed_svg_tag(tag_name) else { return false }
    if closing {
      if tag_name == "style" || tag_name.has_suffix(":style") {
        let css = style_buf.to_string()
        if contains_ascii_ci(css, "url(") &&
          (
            contains_ascii_ci(css, "http:") ||
            contains_ascii_ci(css, "https:") ||
            contains_ascii_ci(css, "//") ||
            contains_ascii_ci(css, "data:") ||
            contains_ascii_ci(css, "javascript:")
          ) {
          return false
        }
        in_style = false
        style_buf.reset()
      }
      while i < n && is_ascii_space(chars[i]) {
        i += 1
      }
      guard i < n && chars[i] == '>' else { return false }
      i += 1
      continue
    }
    let mut self_closing = false
    while i < n {
      while i < n && is_ascii_space(chars[i]) {
        i += 1
      }
      guard i < n else { return false }
      if chars[i] == '>' {
        i += 1
        break
      }
      if chars[i] == '/' {
        guard i + 1 < n && chars[i + 1] == '>' else { return false }
        self_closing = true
        i += 2
        break
      }
      let attr_start = i
      while i < n && is_xml_name_char(chars[i]) {
        i += 1
      }
      guard i > attr_start else { return false }
      let attr_name = String::from_array(chars[attr_start:i].to_owned()).to_lower()
      while i < n && is_ascii_space(chars[i]) {
        i += 1
      }
      guard i < n && chars[i] == '=' else { return false }
      i += 1
      while i < n && is_ascii_space(chars[i]) {
        i += 1
      }
      guard i < n && (chars[i] == '"' || chars[i] == '\'') else { return false }
      let quote = chars[i]
      i += 1
      let val_start = i
      while i < n && chars[i] != quote {
        i += 1
      }
      guard i < n else { return false }
      let attr_val = String::from_array(chars[val_start:i].to_owned())
      i += 1
      guard is_safe_svg_attribute(attr_name, attr_val) else { return false }
    }
    if !self_closing && (tag_name == "style" || tag_name.has_suffix(":style")) {
      in_style = true
      style_buf.reset()
    }
  }
  seen_root && !in_style
}

///|
fn verify_external_image_bytes(bytes : Bytes) -> VerifiedExternalImage? {
  guard !bytes.is_empty() && bytes.length() <= MAX_EXTERNAL_IMAGE_BYTES else {
    return None
  }
  if bytes.length() >= 24 &&
    bytes[:8] == b"\x89PNG\r\n\x1a\n" &&
    bytes[12:16] == b"IHDR" {
    let w = read_u32_be(bytes, 16)
    let h = read_u32_be(bytes, 20)
    guard valid_raster_dimensions(w, h) else { return None }
    return Some(Raster("image/png", bytes))
  }
  if bytes.length() >= 4 &&
    bytes[:3] == b"\xff\xd8\xff" &&
    bytes[bytes.length() - 2:] == b"\xff\xd9" {
    guard parse_jpeg_dimensions(bytes) is Some((w, h)) &&
      valid_raster_dimensions(w, h) else {
      return None
    }
    return Some(Raster("image/jpeg", bytes))
  }
  if bytes.length() >= 13 && (bytes[:6] == b"GIF87a" || bytes[:6] == b"GIF89a") {
    let w = read_u16_le(bytes, 6).to_int64()
    let h = read_u16_le(bytes, 8).to_int64()
    guard valid_raster_dimensions(w, h) else { return None }
    return Some(Raster("image/gif", bytes))
  }
  if bytes.length() >= 30 && bytes[:4] == b"RIFF" && bytes[8:12] == b"WEBP" {
    guard parse_webp_dimensions(bytes) is Some((w, h)) &&
      valid_raster_dimensions(w, h) else {
      return None
    }
    return Some(Raster("image/webp", bytes))
  }
  if validate_safe_svg(bytes) {
    return Some(Svg(bytes))
  }
  None
}

///|
fn resolve_redirect_url(
  current : @web_ui.ExternalImageTarget,
  location : String,
) -> String? {
  let loc = location.trim().to_owned()
  guard !loc.is_empty() && loc.length() <= 2048 else { return None }
  if loc.has_prefix("https://") || loc.has_prefix("http://") {
    return Some(loc)
  }
  let scheme = if current.tls { "https://" } else { "http://" }
  if loc.has_prefix("//") {
    return Some(scheme + loc[2:].to_owned())
  }
  if loc.has_prefix("/") {
    return Some(scheme + current.authority + loc)
  }
  let base_path = match current.path.find("?") {
    Some(q) => current.path[:q].to_owned()
    None => current.path
  }
  let dir = match base_path.rev_find("/") {
    Some(s) => base_path[:s + 1].to_owned()
    None => "/"
  }
  Some(scheme + current.authority + dir + loc)
}

///|
priv struct UpstreamResponse {
  status : Int32
  location : String?
  body : Bytes
}

///|
async fn[R : @io.Reader] read_exact_bounded(
  stream : R,
  initial : Bytes,
  expected : Int32,
) -> Bytes {
  guard expected >= 0 && expected <= MAX_EXTERNAL_IMAGE_BYTES else {
    raise PayloadTooLarge
  }
  let out = Buffer(capacity=expected)
  let mut got = 0
  if !initial.is_empty() {
    let take = Int32::min(initial.length(), expected)
    out.write_bytesview(initial[:take])
    got += take
  }
  while got < expected {
    let chunk = @io.Reader::read_some(
      stream,
      max_len=Int32::min(expected - got, 16384),
    )
    guard chunk is Some(bytes) && !bytes.is_empty() else {
      raise UpstreamFailure
    }
    guard got + bytes.length() <= expected else { raise PayloadTooLarge }
    out.write_bytesview(bytes)
    got += bytes.length()
  }
  out.to_bytes()
}

///|
async fn[R : @io.Reader] read_chunked_bounded(
  stream : R,
  initial : Bytes,
) -> Bytes {
  let pending : Array[Byte] = initial.to_array()
  let mut pos = 0
  let out = Buffer()
  let mut total = 0
  let refill : async () -> Bool = () => {
    if pos > 0 {
      let rest = pending[pos:].to_owned()
      pending.clear()
      pending.append(rest)
      pos = 0
    }
    match @io.Reader::read_some(stream, max_len=16384) {
      Some(chunk) if !chunk.is_empty() => {
        pending.append(chunk.to_array())
        true
      }
      _ => false
    }
  }
  let read_crlf_line : async () -> String = () => {
    for ;; {
      let mut j = pos
      while j + 1 < pending.length() {
        if pending[j] == b'\r' && pending[j + 1] == b'\n' {
          let line_bytes = Bytes::from_array(pending[pos:j].to_owned())
          pos = j + 2
          return @utf8.decode(line_bytes) catch { _ => raise UpstreamFailure }
        }
        j += 1
      }
      guard pending.length() - pos <= 1024 else { raise UpstreamFailure }
      guard refill() else { raise UpstreamFailure }
    }
  }
  for ;; {
    let size_line = read_crlf_line()
    let hex_part = match size_line.split_once(";") {
      Some((lhs, _)) => lhs.trim().to_owned()
      None => size_line.trim().to_owned()
    }
    guard !hex_part.is_empty() && hex_part.length() <= 8 else {
      raise UpstreamFailure
    }
    let chunk_len = @string.parse_int(hex_part, radix=16) catch {
      _ => raise UpstreamFailure
    }
    guard chunk_len >= 0 else { raise UpstreamFailure }
    if chunk_len == 0 {
      break
    }
    guard total + chunk_len <= MAX_EXTERNAL_IMAGE_BYTES else {
      raise PayloadTooLarge
    }
    let mut need = chunk_len
    while need > 0 {
      if pos >= pending.length() {
        guard refill() else { raise UpstreamFailure }
      }
      let avail = pending.length() - pos
      let take = Int32::min(need, avail)
      out.write_bytesview(Bytes::from_array(pending[pos:pos + take].to_owned()))
      pos += take
      need -= take
      total += take
    }
    // Consume trailing CRLF after chunk data.
    while pending.length() - pos < 2 {
      guard refill() else { raise UpstreamFailure }
    }
    guard pending[pos] == b'\r' && pending[pos + 1] == b'\n' else {
      raise UpstreamFailure
    }
    pos += 2
  }
  out.to_bytes()
}

///|
async fn[R : @io.Reader] read_eof_bounded(stream : R, initial : Bytes) -> Bytes {
  let out = Buffer()
  let mut total = 0
  if !initial.is_empty() {
    guard initial.length() <= MAX_EXTERNAL_IMAGE_BYTES else {
      raise PayloadTooLarge
    }
    out.write_bytesview(initial)
    total += initial.length()
  }
  while @io.Reader::read_some(stream, max_len=16384) is Some(chunk) {
    if chunk.is_empty() {
      continue
    }
    total += chunk.length()
    guard total <= MAX_EXTERNAL_IMAGE_BYTES else { raise PayloadTooLarge }
    out.write_bytesview(chunk)
  }
  out.to_bytes()
}

///|
async fn[T : @io.Reader + @io.Writer] execute_image_get(
  stream : T,
  target : @web_ui.ExternalImageTarget,
) -> UpstreamResponse {
  // Never forward viewer cookies, credentials, Referer, or private page metadata.
  let req = "GET \{target.path} HTTP/1.1\r\nHost: \{target.authority}\r\nUser-Agent: MoonHub-ImageProxy/1\r\nAccept: image/png, image/jpeg, image/gif, image/webp, image/svg+xml;q=0.8\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n"
  @io.Writer::write(stream, req)
  let raw : Array[Byte] = []
  let mut header_end = -1
  while header_end < 0 {
    let chunk = @io.Reader::read_some(stream, max_len=4096)
    guard chunk is Some(bytes) && !bytes.is_empty() else {
      raise UpstreamFailure
    }
    let start_scan = if raw.length() >= 3 { raw.length() - 3 } else { 0 }
    raw.append(bytes.to_array())
    let mut j = start_scan
    while j + 3 < raw.length() {
      if raw[j] == b'\r' &&
        raw[j + 1] == b'\n' &&
        raw[j + 2] == b'\r' &&
        raw[j + 3] == b'\n' {
        header_end = j
        break
      }
      j += 1
    }
    if header_end < 0 {
      guard raw.length() <= MAX_EXTERNAL_IMAGE_HEADER_BYTES else {
        raise UpstreamFailure
      }
    }
  }
  guard header_end <= MAX_EXTERNAL_IMAGE_HEADER_BYTES else {
    raise UpstreamFailure
  }
  let header_text = @utf8.decode(Bytes::from_array(raw[:header_end].to_owned())) catch {
    _ => raise UpstreamFailure
  }
  let leftover = if header_end + 4 < raw.length() {
    Bytes::from_array(raw[header_end + 4:].to_owned())
  } else {
    b""
  }
  let lines = header_text.split("\r\n").collect()
  guard !lines.is_empty() else { raise UpstreamFailure }
  let status_parts = lines[0].split(" ").collect()
  guard status_parts.length() >= 2 &&
    ["HTTP/1.0", "HTTP/1.1"].contains(status_parts[0].to_owned()) &&
    status_parts[1].length() == 3 &&
    status_parts[1].iter().all(ch => ch.is_ascii_digit()) else {
    raise UpstreamFailure
  }
  let status = @string.parse_int(status_parts[1]) catch {
    _ => raise UpstreamFailure
  }
  let mut location : String? = None
  let mut content_length : Int32? = None
  let mut chunked = false
  for idx = 1; idx < lines.length(); idx = idx + 1 {
    if lines[idx].split_once(":") is Some((k, v)) {
      let key = k.trim().to_owned().to_lower()
      let val = v.trim().to_owned()
      if key == "location" && location is None {
        location = Some(val)
      } else if key == "content-length" && content_length is None {
        let parsed = @string.parse_int(val) catch { _ => raise UpstreamFailure }
        guard parsed >= 0 else { raise UpstreamFailure }
        content_length = Some(parsed)
      } else if key == "transfer-encoding" && val.to_lower().contains("chunked") {
        chunked = true
      }
    }
  }
  if status == 301 ||
    status == 302 ||
    status == 303 ||
    status == 307 ||
    status == 308 {
    return { status, location, body: b"", }
  }
  guard status == 200 else { return { status, location: None, body: b"", } }
  let body = if chunked {
    read_chunked_bounded(stream, leftover)
  } else if content_length is Some(len) {
    read_exact_bounded(stream, leftover, len)
  } else {
    read_eof_bounded(stream, leftover)
  }
  { status, location: None, body, }
}

///|
async fn fetch_external_image_once(
  target : @web_ui.ExternalImageTarget,
) -> UpstreamResponse {
  // Resolve once and connect to that exact verified address (blocks DNS rebinding).
  let addr = @socket.Addr::resolve(
    target.host,
    port=target.port,
    protocol=OnlyV4,
  ) catch {
    _ => raise UpstreamFailure
  }
  guard target.private_allowed || external_public_address(addr) else {
    raise Blocked
  }
  let tcp = @socket.Tcp::connect(addr) catch { _ => raise UpstreamFailure }
  defer tcp.close()
  if target.tls {
    let tls = @tls.Tls::client(tcp, host=target.host, trust=SystemRoot) catch {
      _ => raise UpstreamFailure
    }
    defer tls.close()
    execute_image_get(tls, target)
  } else {
    execute_image_get(tcp, target)
  }
}

///|
async fn fetch_verified_external_image(
  initial : @web_ui.ExternalImageTarget,
  allowed_origins~ : Array[String] = @web_ui.external_image_allowed_origins(),
) -> VerifiedExternalImage {
  external_image_slots.acquire()
  defer external_image_slots.release()
  @async.with_timeout(
    EXTERNAL_IMAGE_TIMEOUT_MS,
    () => {
      let mut current = initial
      for hop = 0; hop <= MAX_EXTERNAL_IMAGE_REDIRECTS; hop = hop + 1 {
        let response = fetch_external_image_once(current)
        if response.status == 301 ||
          response.status == 302 ||
          response.status == 303 ||
          response.status == 307 ||
          response.status == 308 {
          guard hop < MAX_EXTERNAL_IMAGE_REDIRECTS else {
            raise UpstreamFailure
          }
          guard response.location is Some(loc) &&
            resolve_redirect_url(current, loc) is Some(next_url) &&
            @web_ui.parse_external_image_url(next_url, allowed_origins~)
            is Some(next_target) else {
            raise Blocked
          }
          current = next_target
          continue
        }
        guard response.status == 200 else { raise UpstreamFailure }
        match verify_external_image_bytes(response.body) {
          Some(verified) => return verified
          None => raise UnsupportedMedia
        }
      }
      raise UpstreamFailure
    },
    error=UpstreamFailure,
  )
}

///|
async fn handle_external_image_proxy(
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  let raw_url = req.query().get("url").unwrap_or("")
  let sig = req.query().get("sig").unwrap_or("")
  guard !raw_url.is_empty() &&
    @web_ui.verify_external_image_signature(raw_url, sig) else {
    res.send_text("Invalid external image signature", status=403, headers={
      "Cache-Control": "private, no-store",
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer",
    })
    return
  }
  guard @web_ui.parse_external_image_url(raw_url) is Some(target) else {
    res.send_text("Invalid external image URL", status=400, headers={
      "Cache-Control": "private, no-store",
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer",
    })
    return
  }
  let verified = fetch_verified_external_image(target) catch {
    Blocked => {
      res.send_text("External image destination blocked", status=403, headers={
        "Cache-Control": "private, no-store",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer",
      })
      return
    }
    PayloadTooLarge => {
      res.send_text("External image too large", status=413, headers={
        "Cache-Control": "private, no-store",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer",
      })
      return
    }
    UnsupportedMedia => {
      res.send_text("Unsupported external image format", status=415, headers={
        "Cache-Control": "private, no-store",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer",
      })
      return
    }
    UpstreamFailure => {
      res.send_text("Failed to fetch external image", status=502, headers={
        "Cache-Control": "private, no-store",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer",
      })
      return
    }
    err => raise err
  }
  match verified {
    Raster(content_type, bytes) => {
      let writer = res.respond(headers={
        "Content-Type": content_type,
        "Content-Length": bytes.length().to_string(),
        "Cache-Control": "private, max-age=300",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer",
        "Cross-Origin-Resource-Policy": "same-origin",
        "Content-Security-Policy": "default-src 'none'; sandbox",
      })
      writer.write(bytes)
    }
    Svg(bytes) => {
      let is_img_dest = req.headers
        .get("sec-fetch-dest")
        .map(v => v.trim().to_owned().to_lower() == "image")
        .unwrap_or(false)
      let writer = if is_img_dest {
        res.respond(headers={
          "Content-Type": "image/svg+xml; charset=utf-8",
          "Content-Length": bytes.length().to_string(),
          "Cache-Control": "private, max-age=300",
          "X-Content-Type-Options": "nosniff",
          "Referrer-Policy": "no-referrer",
          "Cross-Origin-Resource-Policy": "same-origin",
          "Content-Security-Policy": "default-src 'none'; img-src 'none'; script-src 'none'; object-src 'none'; style-src 'unsafe-inline'; sandbox",
        })
      } else {
        res.respond(headers={
          "Content-Type": "image/svg+xml; charset=utf-8",
          "Content-Length": bytes.length().to_string(),
          "Content-Disposition": "attachment; filename=\"badge.svg\"",
          "Cache-Control": "private, max-age=300",
          "X-Content-Type-Options": "nosniff",
          "Referrer-Policy": "no-referrer",
          "Cross-Origin-Resource-Policy": "same-origin",
          "Content-Security-Policy": "default-src 'none'; img-src 'none'; script-src 'none'; object-src 'none'; style-src 'unsafe-inline'; sandbox",
        })
      }
      writer.write(bytes)
    }
  }
}
