///|
pub struct Config {
  artifacts : String
  caches : String
  releases : String
  cas : String
  priv node : String
  priv helper : String
}

///|
#derive(FromJson)
priv struct StorageConfig {
  artifacts : String
  caches : String
  releases : String?
  cas : String?
  backends : Map[String, Location]
}

///|
pub fn Config::parse(
  value : Json,
  node~ : String = "node",
  helper~ : String = "moonhub_server/storage/s3/bridge.mjs",
) -> Config raise {
  guard value is Object(fields) &&
    fields
    .keys()
    .all(k => ["artifacts", "caches", "releases", "cas", "backends"].contains(k)) &&
    fields.get("backends") is Some(Object(backends)) &&
    !backends.is_empty() &&
    backends.length() <= 16 &&
    !node.is_empty() &&
    !helper.is_empty() else {
    raise InvalidConfiguration
  }
  let config : StorageConfig = @json.from_json(value) catch {
    _ => raise InvalidConfiguration
  }
  let locations : Map[String, String] = Map([])
  for name, descriptor in config.backends {
    guard valid_key(name) && !name.contains("/") else {
      raise InvalidConfiguration
    }
    locations[name] = descriptor.store(node, helper).location()
  }
  guard locations.get(config.artifacts) is Some(artifacts) &&
    locations.get(config.caches) is Some(caches) else {
    raise InvalidConfiguration
  }
  let releases = match config.releases {
    None => artifacts
    Some(name) =>
      locations.get(name).unwrap_or_else(() => raise InvalidConfiguration)
  }
  let cas = match config.cas {
    None => artifacts
    Some(name) =>
      locations.get(name).unwrap_or_else(() => raise InvalidConfiguration)
  }
  { artifacts, caches, releases, cas, node, helper, }
}

///|
pub async fn Config::load(
  path : String,
  node~ : String = "node",
  helper~ : String = "moonhub_server/storage/s3/bridge.mjs",
) -> Config {
  let file = @fs.open(path, mode=ReadOnly)
  defer file.close()
  guard file.size() <= 65536L else { raise InvalidConfiguration }
  let config = Config::parse(
    @json.parse(file.read_all().text()),
    node~,
    helper~,
  )
  // Fail at startup for a missing/incompatible SDK bridge, not on the first job.
  let checked : Map[String, Bool] = Map([])
  for location in [config.artifacts, config.caches, config.releases, config.cas] {
    if checked.contains(location) {
      continue
    }
    checked[location] = true
    let store = config.resolve(location, legacy_root="")
    if store.backend is S3 {
      let response = store.s3_command("verify", Verify, b"")
      guard response.version == Some(1) else { raise Unavailable }
    }
  }
  config
}

///|
pub fn Config::resolve(
  self : Config,
  location : String,
  legacy_root~ : String,
) -> Store raise {
  if location == "legacy-fs" {
    filesystem(legacy_root)
  } else {
    parse_store(@json.parse(location), self.node, self.helper)
  }
}

///|
// This resolver also reads historical S3 locations after switching the defaults
// back to fs. Credentials always come from the deployment's SDK provider chain.
pub fn resolve(location : String, legacy_root~ : String) -> Store raise {
  if location == "legacy-fs" {
    filesystem(legacy_root)
  } else {
    parse_store(
      @json.parse(location),
      "node",
      "moonhub_server/storage/s3/bridge.mjs",
    )
  }
}

///|
fn parse_store(value : Json, node : String, helper : String) -> Store raise {
  let descriptor : Location = @json.from_json(value) catch {
    _ => raise InvalidConfiguration
  }
  descriptor.store(node, helper)
}

///|
impl @json.FromJson for Location with fn from_json(value, path) {
  guard value is Object(fields) else {
    raise path.error("expected storage location")
  }
  match fields.get("type") {
    Some(String("fs")) if fields.length() == 2 =>
      Local(@json.FromJson::from_json(value, path))
    Some(String("s3")) if fields
      .keys()
      .all(k => {
        ["type", "bucket", "region", "prefix", "endpoint", "force_path_style"].contains(
          k,
        )
      }) => Remote(@json.FromJson::from_json(value, path))
    _ => raise path.error("invalid storage location")
  }
}

///|
fn Location::store(
  self : Location,
  node : String,
  helper : String,
) -> Store raise {
  match self {
    Local(fs) => {
      guard fs.root.has_prefix("/") else { raise InvalidConfiguration }
      filesystem(fs.root)
    }
    Remote(s3) => {
      let { bucket, region, prefix, .. } = s3
      guard bucket.length() >= 3 &&
        bucket.length() <= 63 &&
        bucket
        .iter()
        .all(c => {
          c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '-'
        }) &&
        !region.is_empty() &&
        region.length() <= 64 &&
        region
        .iter()
        .all(c => c.is_ascii_alphabetic() || c.is_ascii_digit() || c == '-') &&
        valid_key(prefix) else {
        raise InvalidConfiguration
      }
      if s3.endpoint is Some(endpoint) {
        guard endpoint.length() <= 512 &&
          (
            endpoint.has_prefix("https://") ||
            endpoint.has_prefix("http://127.0.0.1:")
          ) &&
          !endpoint.contains("@") &&
          !endpoint.contains("?") &&
          !endpoint.contains("#") else {
          raise InvalidConfiguration
        }
      }
      { backend: S3, descriptor: self, node, helper, pool: None, }
    }
  }
}
