///|
pub(all) suberror ProviderError {
  InvalidConfiguration(String)
  TransportFailure
  Rejected(Int32)
  DockerFailure(Int32)
  CleanupFailure
  Stopped
}

///|
#derive(Eq, Debug)
pub(all) enum ExecutionMode {
  Isolated
  LinuxCI
  WindowsVM
  MacOSVM
}

///|
pub(all) struct Options {
  server : String
  runner_server : String
  runner_image : String
  docker : String
  docker_host : String
  network : String
  runner_host : String
  runner_host_ip : String
  workspace_root : String
  poll_ms : Int32
  allow_http : Bool
  memory : String
  cpus : String
  pids_limit : Int32
  mode : ExecutionMode
}

///|
fn Options::execution_mode(self : Options) -> String? {
  match self.mode {
    Isolated => None
    LinuxCI => Some("linux-ci")
    WindowsVM => Some("windows-vm")
    MacOSVM => Some("macos-vm")
  }
}

///|
pub fn ExecutionMode::from_flags(
  linux_ci~ : Bool,
  windows_vm~ : Bool,
  macos_vm~ : Bool,
) -> ExecutionMode raise ProviderError {
  match (linux_ci, windows_vm, macos_vm) {
    (false, false, false) => Isolated
    (true, false, false) => LinuxCI
    (false, true, false) => WindowsVM
    (false, false, true) => MacOSVM
    _ => raise InvalidConfiguration("execution modes are mutually exclusive")
  }
}

///|
priv struct AssignmentResult {
  code : Int32
  reported : Bool
}

///|
priv struct ClaimedAssignment {
  assignment : @protocol.Assignment
  attempt_token : String
}

///|
fn random_hex(byte_count : Int32) -> String raise ProviderError {
  guard @env.rand(byte_count) is Some(bytes) else {
    raise InvalidConfiguration("secure randomness unavailable")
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
pub(all) struct MacOptions {
  tart : String
  home : String
  prepare_timeout_ms : Int32
  softnet_dir : String
}

///|
priv struct WorkerBackend {
  capabilities : Ref[Array[String]]
  os : String
  fresh_each_job : Bool
  initialize : async () -> Unit
  prepare : async (Options) -> Unit
  prepare_claim : async (Options) -> Unit
  health : async () -> Unit
  execute : async (Options, @protocol.Assignment, String) -> Unit
  cleanup : async () -> Unit
}

///|
priv struct PreparedWorkspace {
  volume : String
  container : String
}
