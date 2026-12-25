///|
pub(all) suberror RunnerError {
  InvalidConfiguration(String)
  TransportFailure
  Rejected(Int32)
  ServiceFailure(Int32, String)
  InvalidResponse
  Stopped(String)
}

///|
#derive(Eq, Debug)
pub(all) enum ExecutionMode {
  MacOSLocalVM
  UnsafeLocal
  LinuxVM
  WindowsVM
  MacOSVM
}

///|
pub(all) struct Options {
  server : String
  workspace : String
  launcher : String
  allow_http : Bool
  mode : ExecutionMode
  heartbeat_ms : Int32
}

///|
fn parse_runner_int64(value : String) -> Int64 raise RunnerError {
  guard @protocol.parse_decimal(value) is Some(value) else {
    raise InvalidResponse
  }
  value
}

///|
pub type Report = @protocol.RunnerCompletion

///|
priv struct Runtime {
  events : Array[@protocol.Diagnostic]
  send_event : (async (@protocol.DiagnosticRequest) -> Unit)?
  attempts : Map[String, (Int32, Int32?)]
  mut sent : Int32
  mut budget : Int64
  started : Int64
  mut phase_started : Int64
  mut phase : String
  mut current_step : String
  mut shell : String?
  mut heartbeat : Int64?
  post : async (String, Json, Int64) -> (@protocol.LeaseState, Int64)
  execution_id : String
  assignment : @protocol.Assignment
  options : Options
  lock : @async.Mutex
  steps : Array[@protocol.StepState]
  groups : Array[Int32]
  mut sequence : Int64
  mut bytes : Int64
  mut lease_until : Int64
  mut deadline : Int64
  mut stopped : String
  mut job_outputs : Map[String, String]
  mut reporting_until : Int64
  mut moon_home : String
  action_node : String
  action_node20 : String
  action_runtime : String
  action_state_key : String
  action_temp : String
  job_home : String
  source_runtime : (async (@protocol.ExecutionRequest) -> @protocol.ApiRuntime)?
  dependencies : (async (@protocol.ExecutionRequest) -> @protocol.ApiRuntime)?
  api : (async (@protocol.ExecutionRequest) -> @protocol.ApiRuntime)?
  oidc : (async (@protocol.ExecutionRequest) -> @protocol.OidcRuntime)?
  artifacts : (async (@protocol.ArtifactRuntimeRequest) -> @protocol.ArtifactRuntime)?
  secrets : async (@protocol.SecretRequest) -> @protocol.SecretResponse
}

///|
extern "C" fn monotonic_ms() -> Int64 = "moonhub_runner_monotonic"

///|
extern "C" fn prepare_agent(local_mode : Int32) -> Int32 = "moonhub_runner_prepare"

///|
extern "C" fn kill_group(pid : Int32) -> Unit = "moonhub_runner_kill_group"

///|
extern "C" fn kill_namespace() -> Unit = "moonhub_runner_kill_namespace"

///|
extern "C" fn reap_namespace() -> Int32 = "moonhub_runner_reap_namespace"

///|
fn execution_nonce() -> String {
  guard @env.rand(16) is Some(bytes) else {
    abort("secure randomness unavailable")
  }
  let digits = "0123456789abcdef"
  let result = StringBuilder()
  for byte in bytes {
    result.write_char(digits.get_char(byte.to_int() / 16).unwrap())
    result.write_char(digits.get_char(byte.to_int() % 16).unwrap())
  }
  result.to_string()
}

///|
extern "C" fn retain_step(pid : Int32) -> Int64 = "moonhub_runner_retain_step"

///|
extern "C" fn stop_step(retained : Int64) -> Unit = "moonhub_runner_stop_step"

///|
extern "C" fn release_step(retained : Int64) -> Unit = "moonhub_runner_release_step"

///|
fn ExecutionMode::native_code(self : ExecutionMode) -> Int32 {
  match self {
    MacOSLocalVM => 0
    UnsafeLocal => 1
    LinuxVM => 2
    WindowsVM => 3
    MacOSVM => 4
  }
}
