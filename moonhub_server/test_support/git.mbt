///|
pub async fn with_git_test_repo(f : async (String, String) -> Unit) -> Unit {
  let root = executable_tmpdir("moonhub-git-")
  defer @fs.remove(root, recursive=true)
  @fs.mkdir("\{root}/alice")
  let source = @fs.realpath("../testdata/repos/alice/demo.git")
  let git_dir = "\{root}/alice/demo.git"
  let output_result = @process.run(
    "git",
    ["clone", "--bare", "--no-hardlinks", "--quiet", source, git_dir],
    stdout=Collect,
    stderr=DuplicateStdout,
  )
  let code = output_result.exit_code
  assert_eq(code, 0, msg=output_result.stdout_text())
  f(root, git_dir)
}
