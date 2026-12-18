///|
test "Windows aliases resolve to a concrete immutable environment" {
  for selector in ["windows-latest", "windows-2025"] {
    let job = parse(
        basic_workflow.replace_all(old="[self-hosted, linux]", new=selector),
      ).jobs[0]
    assert_eq(job.runs_on, ["self-hosted", "windows", "x64", "windows-2025"])
    let saved : Job = @json.from_json(ToJson::to_json(job))
    assert_eq(saved.runs_on, job.runs_on)
  }
  let custom = parse(
      basic_workflow.replace_all(
        old="[self-hosted, linux]",
        new="[self-hosted, windows, x64, custom-build]",
      ),
    ).jobs[0]
  assert_eq(custom.runs_on, ["self-hosted", "windows", "x64", "custom-build"])
}

///|
async test "original pinned openseek Windows workflows parse without repository-specific rewriting" {
  let source = @fs.read_file(
    "pipeline/workflow/fixtures/openseek-ci-windows.yml",
  ).text()
  let jobs = parse(source).jobs
  let windows = jobs.iter().find_first(job => job.id == "tui-windows").unwrap()
  let selected = parse(source, jobs=["tui-windows"])
  assert_eq(selected.jobs.length(), 1)
  assert_eq(ToJson::to_json(selected.jobs[0]), ToJson::to_json(windows))
  assert_eq(windows.runs_on, ["self-hosted", "windows", "x64", "windows-2025"])
  assert_true(
    windows.steps[0].kind is Action(a) &&
    a.reference.render() == "actions/checkout@v5",
  )
  assert_true(
    windows.steps[1].kind is Action(a) &&
    a.reference.render() == "ilammy/msvc-dev-cmd@v1",
  )
  assert_true(
    windows.steps[2].kind is Run(script) &&
    script.run.contains("desktop/.moonbit-version"),
  )
  assert_true(
    windows.steps[5].kind is Run(script) && script.run.contains("git ls-files"),
  )
  let desktop = parse(
      @fs.read_file("pipeline/workflow/fixtures/openseek-desktop-windows.yml").text(),
    ).jobs[0]
  assert_eq(desktop.runs_on, windows.runs_on)
  assert_eq(desktop.timeout_minutes, 60)
  assert_true(
    desktop.steps.any(step => {
      step.kind is Action(a) && a.reference.render() == "actions/setup-node@v4"
    }),
  )
}

///|
test "selected workflow jobs retain dependency closure and reject invalid selections" {
  let source =
    #|on: pull_request
    #|jobs:
    #|  prepare:
    #|    runs-on: self-hosted
    #|    steps: [{run: echo prepare}]
    #|  build:
    #|    needs: prepare
    #|    runs-on: windows-latest
    #|    steps: [{run: echo build}]
    #|  unrelated:
    #|    runs-on: macos-latest
    #|    steps: [{run: echo unrelated}]
  let selected = parse(source, jobs=["build"])
  assert_eq(selected.jobs.length(), 2)
  assert_true(selected.jobs.any(job => job.id == "prepare"))
  assert_eq(
    selected.jobs.iter().find_first(job => job.id == "build").unwrap().needs,
    ["prepare"],
  )
  let matrix = parse(
    source.replace_all(
      old="    needs: prepare",
      new="    needs: prepare\n    strategy:\n      matrix:\n        flavor: [a, b]",
    ),
    jobs=["build"],
  )
  assert_eq(matrix.jobs.length(), 3)
  assert_eq(matrix.jobs.filter(job => job.matrix_group == "build").length(), 2)
  for jobs in [["missing"], ["build", "build"], [""]] {
    try ignore(parse(source, jobs~)) catch {
      InvalidWorkflow(_) => ()
    } noraise {
      _ => fail("invalid selected jobs accepted")
    }
  }
  try
    ignore(
      parse(source.replace_all(old="needs: prepare", new="needs: build"), jobs=[
        "build",
      ]),
    )
  catch {
    InvalidWorkflow(_) => ()
  } noraise {
    _ => fail("selected dependency cycle accepted")
  }
}

///|
test "exact static matrix selections preserve ordinals and complete logical dependencies" {
  let source =
    #|on: pull_request
    #|jobs:
    #|  prepare:
    #|    runs-on: self-hosted
    #|    steps: [{run: echo prepare}]
    #|  build:
    #|    needs: prepare
    #|    runs-on: ${{ matrix.os }}
    #|    strategy:
    #|      matrix:
    #|        os: [ubuntu-24.04, windows-2025, macos-15]
    #|        exclude: [{os: windows-2025}]
    #|        include: [{os: windows-2025, extra: win}]
    #|    steps: [{run: echo build}]
    #|  finish:
    #|    needs: build
    #|    runs-on: self-hosted
    #|    steps: [{run: echo finish}]
  let selected = parse(source, jobs=["build[3]", "build[1]"]).jobs
  assert_eq(selected.map(job => job.id), ["prepare", "build[1]", "build[3]"])
  assert_eq(selected[1].matrix.get("os"), Some(Json::string("ubuntu-24.04")))
  assert_eq(selected[2].matrix.get("os"), Some(Json::string("windows-2025")))
  assert_eq(selected[2].strategy.job_index, Some(2))
  assert_eq(selected[2].strategy.job_total, Some(3))
  assert_eq(selected[2].needs, ["prepare"])
  let logical = parse(source, jobs=["finish", "build[3]"]).jobs
  assert_eq(logical[4].needs, ["build[1]", "build[2]", "build[3]"])
  for
    jobs in [
      ["build[0]"],
      ["build[01]"],
      ["build[1]junk"],
      ["build[4]"],
      ["finish", "build[4]"],
      ["missing[1]"],
      ["prepare[1]"],
      ["build[1]", "build[1]"],
      ["build", "build[1]"],
      ["build[1]", "build"],
    ] {
    try ignore(parse(source, jobs~)) catch {
      InvalidWorkflow(_) => ()
    } noraise {
      _ => fail("invalid exact job selection was accepted")
    }
  }
  let dynamic =
    #|on: pull_request
    #|jobs:
    #|  build:
    #|    runs-on: self-hosted
    #|    strategy:
    #|      matrix: '${{ fromJSON(''{"flavor":["a"]}'') }}'
    #|    steps: [{run: echo build}]
  assert_true(parse(dynamic, jobs=["build"]).jobs[0].dynamic_matrix is Some(_))
  try ignore(parse(dynamic, jobs=["build[1]"])) catch {
    InvalidWorkflow(message) => assert_true(message.contains("non-static"))
  } noraise {
    _ => fail("dynamic matrix child was accepted")
  }
}
