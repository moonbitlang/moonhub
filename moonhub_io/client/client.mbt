///|
pub suberror OriginError {
  InvalidScheme
  InvalidAuthority
}

///|
pub fn validate_origin(
  server : String,
  allow_http : Bool,
) -> Unit raise OriginError {
  let prefix = if server.has_prefix("https://") {
    8
  } else if allow_http && server.has_prefix("http://") {
    7
  } else {
    raise InvalidScheme
  }
  let authority = server[prefix:]
  guard !authority.is_empty() && authority.length() <= 300 else {
    raise InvalidAuthority
  }
  // Brackets are reserved for IPv6 literals, which can contain colons.
  let port = if authority.has_prefix("[") {
    guard authority.split_once("]") is Some((ip, suffix)) else {
      raise InvalidAuthority
    }
    ignore(@socket.Addr::parse(ip.to_owned() + "]:443")) catch {
      _ => raise InvalidAuthority
    }
    if suffix.is_empty() {
      None
    } else {
      guard suffix.strip_prefix(":") is Some(port) else {
        raise InvalidAuthority
      }
      Some(port)
    }
  } else {
    let (host, port) = match authority.split_once(":") {
      None => (authority, None)
      Some((host, port)) => (host, Some(port))
    }
    guard !host.is_empty() &&
      host
      .iter()
      .all(ch => {
        ch.is_ascii_alphabetic() ||
        ch.is_ascii_digit() ||
        ch == '-' ||
        ch == '.' ||
        ch == '_'
      }) else {
      raise InvalidAuthority
    }
    port
  }
  if port is Some(port) {
    guard !port.is_empty() &&
      port.length() <= 5 &&
      port.iter().all(ch => ch.is_ascii_digit()) else {
      raise InvalidAuthority
    }
    let number = @string.parse_int(port) catch { _ => raise InvalidAuthority }
    guard number > 0 && number <= 65535 else { raise InvalidAuthority }
  }
}

///|
/// Returns None on overflow. Transport errors propagate to the caller.
pub async fn read_limited(reader : &@io.Reader, limit : Int32) -> Bytes? {
  guard limit >= 0 else { return None }
  let bytes = @buffer.Buffer()
  while reader.read_some(max_len=8192) is Some(chunk) {
    guard chunk.length() <= limit - bytes.length() else { return None }
    bytes.write_bytesview(chunk[:])
  }
  Some(bytes.to_bytes())
}
