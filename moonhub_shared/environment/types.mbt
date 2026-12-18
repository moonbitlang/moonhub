///|
#derive(Debug, Eq, ToJson, FromJson)
pub(all) struct Definition {
  name : String
  selector : String
  architecture : String
  image : String
  labels : Array[String]
}

///|
pub extend Definition with @debug.Debug::{to_repr}

///|
pub extend Definition with Eq::{equal, not_equal}

///|
pub extend Definition with ToJson::{to_json}

///|
pub extend Definition with @json.FromJson::{from_json}

///|
pub fn Definition::effective_labels(self : Definition) -> Array[String] {
  let result = [self.selector, self.architecture]
  for label in [self.name] + self.labels {
    if !result.contains(label) {
      result.push(label)
    }
  }
  result
}

///|
pub fn Definition::matches_system(
  self : Definition,
  os_release : String,
  architecture : String,
) -> Bool {
  let architecture = match architecture.trim().to_owned() {
    "x86_64" | "amd64" => "x64"
    "aarch64" => "arm64"
    value => value
  }
  guard architecture == self.architecture &&
    self.selector.split_once("-") is Some((distribution, version)) else {
    return false
  }
  let fields : Map[String, String] = Map([])
  for line in os_release.split("\n") {
    if line.split_once("=") is Some((key, value)) {
      fields[key.to_owned()] = value.trim().trim(chars="\"'").to_owned()
    }
  }
  fields.get("ID") == Some(distribution.to_owned()) &&
  fields.get("VERSION_ID") == Some(version.to_owned())
}
