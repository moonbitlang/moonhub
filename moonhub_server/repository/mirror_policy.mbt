///|
pub(all) struct MirrorConfig {
  ssh_command : String
  timeout_ms : Int32
  keyscan_command : String
  allowed_hosts : Array[String]
}

///|
pub let default_mirror_config : MirrorConfig = {
  ssh_command: "/usr/bin/ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null -o \"UserKnownHostsFile=$MOONHUB_MIRROR_KNOWN_HOSTS\" -o \"Hostname=$MOONHUB_MIRROR_HOST_ADDR\" -o \"HostKeyAlias=$MOONHUB_MIRROR_HOST_ALIAS\" -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=2 -o ForwardAgent=no -o ClearAllForwardings=yes -o RequestTTY=no -i \"$MOONHUB_MIRROR_IDENTITY\"",
  timeout_ms: 300000,
  keyscan_command: "/usr/bin/ssh-keyscan",
  allowed_hosts: [],
}

///|
fn parse_allowed_mirror_hosts(raw : String?) -> Array[String] {
  match raw {
    None => []
    Some(value) =>
      value
      .split(",")
      .map(entry => entry.trim().to_owned().to_lower())
      .filter(entry => !entry.is_empty())
      .collect()
  }
}

///|
pub fn mirror_config_from_env() -> MirrorConfig raise {
  let seconds = if @config.env_value("MOONHUB_MIRROR_TIMEOUT_SECONDS")
    is Some(value) {
    @string.parse_int(value) catch {
      _ => raise @domain.BadRequest(message="invalid mirror timeout")
    }
  } else {
    300
  }
  guard seconds >= 1 && seconds <= 3600 else {
    raise @domain.BadRequest(message="mirror timeout must be 1 to 3600 seconds")
  }
  {
    ssh_command: @config.env_value("MOONHUB_MIRROR_SSH_COMMAND").unwrap_or(
      default_mirror_config.ssh_command,
    ),
    timeout_ms: seconds * 1000,
    keyscan_command: @config.env_value("MOONHUB_MIRROR_KEYSCAN").unwrap_or(
      default_mirror_config.keyscan_command,
    ),
    allowed_hosts: parse_allowed_mirror_hosts(
      @config.env_value("MOONHUB_MIRROR_ALLOWED_HOSTS"),
    ),
  }
}

///|
fn public_mirror_address(addr : @socket.Addr) -> Bool {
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
fn mirror_host_allowed(
  target : SshImportSource,
  allowed_hosts : Array[String],
) -> Bool {
  let host = target.host.to_lower()
  let endpoint : SshEndpoint = { host, port: target.port, }
  let authority = endpoint.authority().to_lower()
  allowed_hosts.contains(authority) || allowed_hosts.contains(host)
}

///|
fn is_reserved_mirror_hostname(host : String) -> Bool {
  let lower = host.to_lower()
  lower == "localhost" ||
  lower.has_suffix(".localhost") ||
  lower.has_suffix(".local") ||
  lower.has_suffix(".internal")
}

///|
priv suberror BlockedMirrorHost {
  BlockedMirrorHost(String)
}

///|
// Resolve once and pin the validated public IPv4 address for both ssh-keyscan
// and git push, preventing SSRF to private/loopback/metadata endpoints and DNS
// rebinding between validation and connection.
async fn resolve_mirror_host(
  config : MirrorConfig,
  target : SshImportSource,
) -> String {
  if mirror_host_allowed(target, config.allowed_hosts) {
    return target.host
  }
  let blocked_message = "Destination host must resolve to a public IPv4 address unless allowed by an administrator"
  guard !is_reserved_mirror_hostname(target.host) && !target.host.contains(":") else {
    raise BlockedMirrorHost(blocked_message)
  }
  let numeric = target.host.iter().all(ch => ch.is_ascii_digit() || ch == '.')
  if numeric {
    let addr = @socket.Addr::parse("\{target.host}:\{target.port}") catch {
      _ => raise BlockedMirrorHost(blocked_message)
    }
    guard public_mirror_address(addr) else {
      raise BlockedMirrorHost(blocked_message)
    }
    return addr.to_string().split_once(":").unwrap().0.to_owned()
  }
  let addr = @async.with_timeout(5000, () => {
    @socket.Addr::resolve(
      target.host,
      port=target.port.to_int(),
      protocol=OnlyV4,
    )
  }) catch {
    _ =>
      raise @domain.BadRequest(
        message="Could not resolve the destination’s SSH host; check the address and try again",
      )
  }
  guard public_mirror_address(addr) else {
    raise BlockedMirrorHost(blocked_message)
  }
  addr.to_string().split_once(":").unwrap().0.to_owned()
}

///|
fn normalize_mirror_host_keys(value : String) -> String raise {
  guard value.length() <= 16384 else {
    raise @domain.BadRequest(
      message="Destination host keys must be at most 16384 characters",
    )
  }
  let keys : Array[String] = []
  for line in value.split("\n") {
    let line = line.trim()
    if line.is_empty() {
      continue
    }
    let fields = line
      .replace(old="\t", new=" ")
      .split(" ")
      .filter(field => !field.is_empty())
      .collect()
    guard fields.length() >= 2 && fields[0] == "ssh-ed25519" else {
      raise @domain.BadRequest(
        message="Expected an OpenSSH Ed25519 host public key, beginning with ssh-ed25519",
      )
    }
    let bytes = @base64.decode(fields[1]) catch {
      _ =>
        raise @domain.BadRequest(
          message="Invalid destination host public key encoding",
        )
    }
    let prefix = b"\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20"
    guard bytes.length() == 51 else {
      raise @domain.BadRequest(message="Invalid Ed25519 host public key")
    }
    for i = 0; i < prefix.length(); i = i + 1 {
      guard bytes[i] == prefix[i] else {
        raise @domain.BadRequest(message="Invalid Ed25519 host public key")
      }
    }
    let normalized = "ssh-ed25519 \{@base64.encode(bytes)}"
    if !keys.contains(normalized) {
      keys.push(normalized)
    }
    guard keys.length() <= 16 else {
      raise @domain.BadRequest(
        message="Configure at most 16 destination host keys per mirror",
      )
    }
  }
  keys.join("\n")
}

///|
fn mirror_known_hosts(
  target : SshImportSource,
  host_keys : String,
) -> String raise {
  let keys = normalize_mirror_host_keys(host_keys)
  guard !keys.is_empty() else {
    raise @domain.BadRequest(
      message="Initialize the destination and confirm its SSH host fingerprint before enabling automatic sync",
    )
  }
  let host = if target.port == 22 {
    target.host
  } else {
    "[\{target.host}]:\{target.port}"
  }
  keys.split("\n").map(key => "\{host} \{key}\n").join("")
}
