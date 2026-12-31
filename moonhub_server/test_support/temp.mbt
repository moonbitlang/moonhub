///|
// Executable fixtures belong on the build filesystem: job /tmp is noexec,
// and async/fs tmpdir currently ignores TMPDIR on Linux.
async fn executable_tmpdir(prefix : String) -> String {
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
pub async fn with_executable_tmpdir(
  prefix : String,
  f : async (String) -> Unit,
) -> Unit {
  let dir = executable_tmpdir(prefix)
  defer (@fs.remove(dir, recursive=true) catch { _ => () })
  f(dir)
}

///|
// Reaping a child writer ensures the test process itself never holds a writable
// descriptor to the script, preventing ETXTBSY across concurrent async tests on Linux.
pub async fn write_executable_script(script : String, content : String) -> Unit {
  let output_result = @process.run(
    "sh",
    [
      "-c", "printf '%s' \"$2\" > \"$1\" && chmod 700 \"$1\"", "executable-script-fixture",
      script, content,
    ],
    stdout=Collect,
    stderr=DuplicateStdout,
  )
  let code = output_result.exit_code
  assert_eq(code, 0, msg=output_result.stdout_text())
}
