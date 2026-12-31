///|
async fn runner_tmpdir(prefix : String) -> String {
  @fs.mkdir("../_build/test-fixtures", permission=0o700) catch {
    err => {
      guard @fs.kind("../_build/test-fixtures", follow_symlink=false)
        is Directory else {
        raise err
      }
    }
  }
  let base = @fs.realpath("../_build/test-fixtures")
  let output_result = @process.run(
    "mktemp",
    ["-d", "\{base}/\{prefix}XXXXXX"],
    stdout=Collect,
    stderr=DuplicateStdout,
  )
  let code = output_result.exit_code
  assert_eq(code, 0, msg=output_result.stdout_text())
  output_result.stdout_text().trim().to_owned()
}

///|
pub async fn with_runner_workspace(
  f : async (String, String, String) -> Unit,
) -> Unit {
  let root = runner_tmpdir("moonhub-runner-test-")
  defer @fs.remove(root, recursive=true)
  let launcher = if @async.platform is Windows {
    "\{root}/step-launcher.exe"
  } else {
    "\{root}/step-launcher"
  }
  let compiler_args = [
    "-std=c11", "-Wall", "-Wextra", "-Werror", "../moonhub_runner_runtime/runner/step-launcher.c",
    "-o", launcher,
  ]
  let compiler_args = if @async.platform is Windows {
    compiler_args + ["-municode"]
  } else {
    compiler_args
  }
  let output_result = @process.run(
    "cc",
    compiler_args,
    stdout=Collect,
    stderr=DuplicateStdout,
  )
  let code = output_result.exit_code
  assert_eq(code, 0, msg=output_result.stdout_text())
  let workspace = "\{root}/workspace"
  @fs.mkdir(workspace)
  f(root, launcher, workspace)
}
