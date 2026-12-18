///|
pub let version : Int32 = 1

///|
#derive(ToJson, FromJson)
pub(all) struct ApiRuntime {
  token : String
}

///|
pub fn StepKind::is_checkout(self : StepKind) -> Bool {
  match self {
    Checkout => true
    Action({ reference: GitHub(repo, None, _), .. }) =>
      repo.0 == "actions/checkout"
    Action(_) | SetupMoonBit(_) | Run(_) => false
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct SecretRequest {
  version : Int32
  execution_id : String
  step_id : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct SecretResponse {
  version : Int32
  env : Map[String, String]
}

///|
pub let lease_ms : Int64 = 60000L

///|
pub let cancel_grace_ms : Int64 = 15000L

///|
pub let max_log_chunk_bytes : Int32 = 8192

///|
pub let max_log_bytes : Int64 = 1048576L

///|
pub let max_log_chunks : Int64 = 4096L

///|
pub let max_source_bytes : Int64 = 67108864L

///|
// Wire integers are canonical nonnegative decimal strings, not JSON numbers.
pub fn parse_decimal(value : String) -> Int64? {
  guard !value.is_empty() &&
    value.length() <= 19 &&
    value.iter().all(ch => ch.is_ascii_digit()) &&
    (value == "0" || !value.has_prefix("0")) else {
    return None
  }
  Some(@string.parse_int64(value) catch { _ => return None })
}

///|
#derive(ToJson, FromJson)
pub(all) struct ClaimRequest {
  assignment_version : Int32
  capabilities : Array[String]
  environments : Array[String]?
  runner_os : String?
  version : Int32
  request_id : String
  attempt_token : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct VersionRequest {
  version : Int32
}

///|
#derive(ToJson, FromJson)
pub(all) struct ExecutionRequest {
  version : Int32
  execution_id : String
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct StepRequest {
  version : Int32
  step_id : String
  state : String
  exit_code : Int32
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct StepState {
  step_id : String
  state : String
  exit_code : Int32
}

///|
#derive(ToJson, FromJson)
pub(all) struct LogRequest {
  version : Int32
  sequence : String
  step_id : String
  stream : String
  text : String
}

///|
#derive(ToJson)
pub(all) struct CompleteRequest {
  version : Int32
  conclusion : String
  last_log_sequence : String
  outputs : Map[String, String]
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct LeaseState {
  version : Int32
  execution_id : String
  attempt_id : String
  state : String
  lease_until_ms : String
  server_time_ms : String
  deadline_ms : String
  cancel_requested : Bool
  log_sequence : String
  conclusion : String
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct Assignment {
  environment : @environment.Definition?
  version : Int32
  attempt_id : String
  run_id : String
  job_id : String
  repository : String
  commit_sha : String
  lease_until_ms : String
  server_time_ms : String
  state : String
  job : JobPlan
}

///|
pub fn Assignment::has_valid_numbers(self : Assignment) -> Bool {
  for id in [self.attempt_id, self.run_id, self.job_id] {
    guard parse_decimal(id) is Some(id) && id > 0L else { return false }
  }
  match
    (parse_decimal(self.lease_until_ms), parse_decimal(self.server_time_ms)) {
    (Some(until), Some(now)) => until >= now && until - now <= lease_ms
    _ => false
  }
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct JobPlan {
  actions_runtime : Bool
  reports : Bool
  variables : Map[String, String]
  dispatch_inputs : Map[String, Json]
  event : Map[String, Json]
  outputs : Map[String, String]
  needs : Map[String, JobNeed]
  context : ExecutionContext
  contents_read : Bool
  id_token_write : Bool
  api_permissions : Int32
  matrix : Map[String, Json]
  strategy : MatrixStrategy
  id : String
  name : String
  runs_on : Array[String]
  timeout_minutes : Int32
  steps : Array[StepPlan]
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct StepPlan {
  id : String
  name : String
  kind : StepKind
  templates : Map[String, String]
  env : Map[String, String]
  env_overrides : Array[String]
  secret_env : Map[String, String]
  timeout_minutes : Int32
}

///|
#derive(ToJson, FromJson)
pub(all) struct ArtifactRuntimeRequest {
  version : Int32
  execution_id : String
  origin : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct ArtifactRuntime {
  token : String
  results_url : String
  expires_ms : String
}

///|
pub impl @json.FromJson for CompleteRequest with fn from_json(json, path) {
  guard json is Object(fields) else {
    raise @json.JsonDecodeError((path, "invalid completion"))
  }
  {
    version: @json.from_json(
      fields.get("version").unwrap_or(Json::null()),
      path=path.add_key("version"),
    ),
    conclusion: @json.from_json(
      fields.get("conclusion").unwrap_or(Json::null()),
      path=path.add_key("conclusion"),
    ),
    last_log_sequence: @json.from_json(
      fields.get("last_log_sequence").unwrap_or(Json::null()),
      path=path.add_key("last_log_sequence"),
    ),
    outputs: @json.from_json(
      fields.get("outputs").unwrap_or(({} : Json)),
      path=path.add_key("outputs"),
    ),
  }
}

///|
pub type StartRequest = ExecutionRequest

///|
pub type OidcRuntimeRequest = ExecutionRequest

///|
#derive(ToJson, FromJson)
pub(all) struct OidcRuntime {
  token : String
  request_url : String
}

///|
#deprecated
pub extend ApiRuntime with @json.ToJson::{to_json}

///|
#deprecated
pub extend ApiRuntime with @json.FromJson::{from_json}

///|
pub(all) struct ClaimResponse {
  version : Int32
  assignment : Assignment?
}

///|
/// Early coordinators could omit assignment when the queue was empty.
pub impl @json.FromJson for ClaimResponse with fn from_json(json, path) {
  guard json is Object(fields) else {
    raise @json.JsonDecodeError((path, "expected claim response"))
  }
  {
    version: @json.from_json(
      fields.get("version").unwrap_or(Json::null()),
      path=path.add_key("version"),
    ),
    assignment: match fields.get("assignment") {
      None | Some(Null) => None
      Some(value) =>
        Some(@json.from_json(value, path=path.add_key("assignment")))
    },
  }
}

///|
/// Idle workers expect an explicit null assignment.
pub impl ToJson for ClaimResponse with fn to_json(self) {
  {
    "version": self.version,
    "assignment": self.assignment.map(ToJson::to_json).unwrap_or(Json::null()),
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct WorkerIsolationRequest {
  version : Int32
  controller_id : String
  revision : String
}

///|
pub type VersionResponse = VersionRequest

///|
#derive(ToJson, FromJson)
pub(all) struct RunnerError {
  code : String
  message : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct ErrorResponse {
  version : Int32
  error : RunnerError
}
