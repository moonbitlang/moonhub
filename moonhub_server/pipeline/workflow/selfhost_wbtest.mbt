///|
async test "moonhub repository workflows parse cleanly under MoonHub workflow parser" {
  let root = if @fs.exists(".github/workflows") {
    ".github/workflows"
  } else {
    "../.github/workflows"
  }
  let ci_yaml = @fs.read_file(root + "/ci.yml").text()
  let frontend_yaml = @fs.read_file(root + "/frontend-checks.yml").text()
  let dev_yaml = @fs.read_file(root + "/development.yml").text()
  let release_yaml = @fs.read_file(root + "/release.yml").text()
  let stress_yaml = @fs.read_file(root + "/stress-bench.yml").text()
  let reusable : Map[String, String] = {
    ".github/workflows/ci.yml": ci_yaml,
    ".github/workflows/frontend-checks.yml": frontend_yaml,
  }
  let failures : Array[String] = []
  for
    pair in [
      ("ci.yml", ci_yaml),
      ("frontend-checks.yml", frontend_yaml),
      ("development.yml", dev_yaml),
      ("release.yml", release_yaml),
      ("stress-bench.yml", stress_yaml),
    ] {
    let (name, source) = pair
    ignore(
      parse(source, reusable~) catch {
        InvalidWorkflow(msg) => {
          failures.push("\{name}: \{msg}")
          continue
        }
      },
    )
  }
  assert_eq(failures, [])
}
