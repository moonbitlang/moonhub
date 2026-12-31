///|
pub async fn with_runner_workspace(
  f : async (String, String, String) -> Unit,
) -> Unit {
  let root = executable_tmpdir("moonhub-runner-test-")
  defer @fs.remove(root, recursive=true)
  let launcher = "\{root}/step-launcher"
  let output_result = @process.run(
    "cc",
    [
      "-std=c11", "-Wall", "-Wextra", "-Werror", "../moonhub_runner_runtime/runner/step-launcher.c",
      "-o", launcher,
    ],
    stdout=Collect,
    stderr=DuplicateStdout,
  )
  let code = output_result.exit_code
  assert_eq(code, 0, msg=output_result.stdout_text())
  let workspace = "\{root}/workspace"
  @fs.mkdir(workspace)
  f(root, launcher, workspace)
}
