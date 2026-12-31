///|
async test "executable fixtures get separate directories on the build filesystem" {
  let first = executable_tmpdir("moonhub-exec-")
  defer @fs.remove(first, recursive=true)
  let second = executable_tmpdir("moonhub-exec-")
  defer @fs.remove(second, recursive=true)
  assert_true(first != second)
  let base = @fs.realpath("../_build/test-fixtures") + "/"
  assert_true(first.has_prefix(base))
  assert_true(second.has_prefix(base))
  let script = first + "/probe"
  @fs.write_text(script, "#!/bin/sh\nprintf fixture-ok\n", permission=0o700)
  let output_result = @process.run(
    script,
    [],
    stdout=Collect,
    stderr=DuplicateStdout,
  )
  let code = output_result.exit_code
  assert_eq(code, 0)
  assert_eq(output_result.stdout_text(), "fixture-ok")
}
