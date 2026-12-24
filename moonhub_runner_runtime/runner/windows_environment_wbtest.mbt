///|
test "Windows environment guards require the actual userland build and executor architecture" {
  let labels = ["self-hosted", "windows", "x64", "windows-2025"]
  validate_windows_runner_environment(labels, 26100, "x64")
  for
    (build, arch) in [
      (0, "x64"),
      (20348, "x64"),
      (26100, "arm64"),
      (26100, "unknown"),
    ] {
    try validate_windows_runner_environment(labels, build, arch) catch {
      InvalidConfiguration(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted a mismatched Windows environment")
    }
  }
  try
    validate_windows_runner_environment(["windows-2022"], 20348, "x64")
  catch {
    InvalidConfiguration(message) =>
      assert_true(message.contains("windows-2025"))
    err => raise err
  } noraise {
    _ => fail("accepted the retired Windows environment")
  }
}
