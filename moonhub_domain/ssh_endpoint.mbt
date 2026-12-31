///|
pub fn parse_ssh_port(raw : String) -> UInt16? {
  let s = raw.trim().to_owned()
  guard !s.is_empty() && s.length() <= 5 else { return None }
  let mut n = 0
  for ch in s {
    if ch < '0' || ch > '9' {
      return None
    }
    n = n * 10 + ch.to_int() - '0'.to_int()
  }
  if n > 0 && n <= 65535 {
    Some(n.to_uint16())
  } else {
    None
  }
}

///|
pub fn valid_ssh_host(host : String) -> Bool {
  guard !host.is_empty() && host.length() <= 253 else { return false }
  for label in host.split(".") {
    guard !label.is_empty() &&
      label.length() <= 63 &&
      !label.has_prefix("-") &&
      !label.has_suffix("-") else {
      return false
    }
    for ch in label {
      guard ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '-' else {
        return false
      }
    }
  }
  true
}

///|
fn parse_ipv4_octets(host : String) -> Array[Int32]? {
  let parts = host.split(".").collect()
  guard parts.length() == 4 else { return None }
  let octets : Array[Int32] = []
  for part in parts {
    guard !part.is_empty() && part.length() <= 3 else { return None }
    if part.length() > 1 && part.has_prefix("0") {
      return None
    }
    let mut n = 0
    for ch in part {
      guard ch.is_ascii_digit() else { return None }
      n = n * 10 + ch.to_int() - '0'.to_int()
    }
    guard n >= 0 && n <= 255 else { return None }
    octets.push(n)
  }
  Some(octets)
}

///|
fn parse_ipv4_canonical(host : String) -> String? {
  parse_ipv4_octets(host).map(o => "\{o[0]}.\{o[1]}.\{o[2]}.\{o[3]}")
}

///|
fn parse_hex_group(part : StringView) -> Int32? {
  guard !part.is_empty() && part.length() <= 4 else { return None }
  let mut n = 0
  for ch in part {
    let digit = if ch >= '0' && ch <= '9' {
      ch.to_int() - '0'.to_int()
    } else if ch >= 'a' && ch <= 'f' {
      10 + ch.to_int() - 'a'.to_int()
    } else if ch >= 'A' && ch <= 'F' {
      10 + ch.to_int() - 'A'.to_int()
    } else {
      return None
    }
    n = n * 16 + digit
  }
  Some(n)
}

///|
fn format_hex_group(value : Int32) -> String {
  let digits = "0123456789abcdef"
  if value == 0 {
    return "0"
  }
  let mut n = value
  let chars : Array[Char] = []
  while n > 0 {
    chars.push(digits.get_char(n % 16).unwrap())
    n = n / 16
  }
  chars.rev_in_place()
  String::from_array(chars)
}

///|
fn parse_ipv6_side(side : StringView, allow_ipv4 : Bool) -> Array[Int32]? {
  if side.is_empty() {
    return Some([])
  }
  let parts = side.split(":").collect()
  let groups : Array[Int32] = []
  for i, part in parts {
    if allow_ipv4 && i + 1 == parts.length() && part.contains(".") {
      guard parse_ipv4_octets(part.to_owned()) is Some(o) else { return None }
      groups.push(o[0] * 256 + o[1])
      groups.push(o[2] * 256 + o[3])
    } else {
      guard parse_hex_group(part) is Some(g) else { return None }
      groups.push(g)
    }
  }
  Some(groups)
}

///|
fn parse_ipv6_canonical(host : String) -> String? {
  guard !host.is_empty() && !host.contains("%") else { return None }
  let groups : Array[Int32] = match host.split_once("::") {
    Some((left_raw, right_raw)) => {
      guard !right_raw.contains("::") else { return None }
      guard parse_ipv6_side(left_raw, false) is Some(left) else { return None }
      guard parse_ipv6_side(right_raw, true) is Some(right) else { return None }
      let missing = 8 - left.length() - right.length()
      guard missing >= 1 else { return None }
      let all = left
      for _ in 0..<missing {
        all.push(0)
      }
      all.append(right)
      all
    }
    None => {
      guard parse_ipv6_side(host, true) is Some(all) && all.length() == 8 else {
        return None
      }
      all
    }
  }
  // IPv4-mapped IPv6 address (::ffff:a.b.c.d)
  if groups[0] == 0 &&
    groups[1] == 0 &&
    groups[2] == 0 &&
    groups[3] == 0 &&
    groups[4] == 0 &&
    groups[5] == 0xffff {
    let a = groups[6] / 256
    let b = groups[6] % 256
    let c = groups[7] / 256
    let d = groups[7] % 256
    return Some("::ffff:\{a}.\{b}.\{c}.\{d}")
  }
  // RFC 5952 longest zero-run compression (length >= 2)
  let mut best_start = -1
  let mut best_len = 0
  let mut i = 0
  while i < 8 {
    if groups[i] == 0 {
      let start = i
      while i < 8 && groups[i] == 0 {
        i += 1
      }
      let len = i - start
      if len >= 2 && len > best_len {
        best_start = start
        best_len = len
      }
    } else {
      i += 1
    }
  }
  let out = StringBuilder()
  let mut j = 0
  while j < 8 {
    if j == best_start {
      out.write_string("::")
      j += best_len
      continue
    }
    if j > 0 && j != best_start + best_len {
      out.write_char(':')
    }
    out.write_string(format_hex_group(groups[j]))
    j += 1
  }
  Some(out.to_string())
}

///|
pub fn parse_ssh_endpoint(
  raw_host : String,
  raw_port : String,
) -> (String, UInt16) raise AppError {
  let host = raw_host.trim().to_owned().to_lower()
  guard parse_ssh_port(raw_port) is Some(port) else {
    raise BadRequest(message="SSH port must be between 1 and 65535")
  }
  let host = if host.has_prefix("[") && host.has_suffix("]") {
    host[1:host.length() - 1].to_owned()
  } else {
    host
  }
  guard !host.is_empty() && !host.contains("%") else {
    raise BadRequest(message="enter a hostname or IP address")
  }
  let host = if host.contains(":") {
    guard parse_ipv6_canonical(host) is Some(canonical) else {
      raise BadRequest(message="invalid IPv6 address")
    }
    canonical
  } else {
    guard valid_ssh_host(host) else {
      raise BadRequest(
        message="enter a hostname or IP address, without a scheme or path",
      )
    }
    let numeric = host.iter().all(ch => ch.is_ascii_digit() || ch == '.')
    if numeric {
      guard parse_ipv4_canonical(host) is Some(canonical) else {
        raise BadRequest(message="invalid IPv4 address")
      }
      canonical
    } else {
      host
    }
  }
  guard host != "0.0.0.0" && host != "::" else {
    raise BadRequest(
      message="use a reachable SSH host, not a wildcard listen address",
    )
  }
  (host, port)
}

///|
pub fn preview_ssh_clone_url(raw_host : String, raw_port : String) -> String {
  if raw_host.trim().is_empty() {
    return "Not configured"
  }
  try parse_ssh_endpoint(raw_host, raw_port) catch {
    _ => "Invalid SSH endpoint"
  } noraise {
    (host, port) => {
      let authority = if host.contains(":") {
        "[\{host}]:\{port}"
      } else {
        "\{host}:\{port}"
      }
      "ssh://git@\{authority}/team/repository.git"
    }
  }
}
