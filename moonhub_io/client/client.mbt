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
  guard !authority.is_empty() &&
    authority.length() <= 300 &&
    !authority.contains("/") &&
    !authority.contains("@") &&
    !authority.contains("?") &&
    !authority.contains("#") &&
    authority.iter().all(ch => ch.to_int() > 32 && ch.to_int() < 127) else {
    raise InvalidAuthority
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
