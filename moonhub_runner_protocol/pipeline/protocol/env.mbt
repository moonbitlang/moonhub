///|
pub let reserved_env_prefixes : Array[String] = [
  "MOONHUB_", "GITHUB_", "RUNNER_", "LD_", "DYLD_",
]

///|
pub let reserved_env_names : Array[String] = [
  "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "NODE_OPTIONS", "ACTIONS_RUNTIME_TOKEN",
  "ACTIONS_RESULTS_URL", "ACTIONS_RUNTIME_URL", "ACTIONS_CACHE_URL", "ACTIONS_CACHE_SERVICE_V2",
  "ACTIONS_CACHE_MODE", "ACTIONS_ID_TOKEN_REQUEST_URL", "ACTIONS_ID_TOKEN_REQUEST_TOKEN",
]

///|
pub fn valid_env_name(name : String) -> Bool {
  guard !name.is_empty() && name.length() <= 100 else { return false }
  guard name.get_char(0) is Some(first) &&
    (first.is_ascii_alphabetic() || first == '_') else {
    return false
  }
  guard name
    .iter()
    .all(ch => ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '_') else {
    return false
  }
  let upper = name.to_upper()
  !reserved_env_prefixes.any(prefix => upper.has_prefix(prefix)) &&
  !reserved_env_names.contains(upper)
}

///|
pub fn valid_container_env_name(name : String) -> Bool {
  valid_env_name(name) && !name.to_upper().has_prefix("DOCKER_")
}
