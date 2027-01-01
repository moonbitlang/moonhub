///|
let reusable_caller_fixture : String =
  #|on: workflow_dispatch
  #|permissions: {contents: read}
  #|jobs:
  #|  call:
  #|    uses: ./.github/workflows/callee.yml
  #|    with: {enabled: true, count: 3, label: release}
  #|  after:
  #|    needs: call
  #|    runs-on: self-hosted
  #|    steps: [{run: 'echo ${{ needs.call.outputs.version }}'}]

///|
let reusable_callee_fixture : String =
  #|on:
  #|  workflow_call:
  #|    inputs:
  #|      enabled: {type: boolean, required: true}
  #|      count: {type: number, default: 1}
  #|      label: {type: string, default: none}
  #|    outputs:
  #|      version: {value: '${{ jobs.build.outputs.version }}'}
  #|permissions: {contents: write, id-token: write}
  #|jobs:
  #|  build:
  #|    if: inputs.enabled
  #|    runs-on: self-hosted
  #|    outputs: {version: '${{ steps.build.outputs.version }}'}
  #|    steps: [{id: build, run: 'echo ${{ inputs.label }}-${{ inputs.count }}'}]

///|
test "reusable snapshots retain typed declarations cap permissions and namespace dependencies" {
  let workflow = parse(reusable_caller_fixture, reusable={
    ".github/workflows/callee.yml": reusable_callee_fixture,
  }) catch {
    InvalidWorkflow(message) => fail(message)
  }
  let decoded : Workflow = @json.from_json(ToJson::to_json(workflow))
  assert_eq(ToJson::to_json(decoded), ToJson::to_json(workflow))
  let inputs = reusable_inputs(decoded.jobs[0], {
    "github": {},
    "inputs": {},
    "needs": {},
    "vars": {},
  }) catch {
    InvalidWorkflow(message) => fail(message)
  }
  assert_true(inputs.get("enabled") is Some(True))
  assert_eq(inputs.get("count"), Some(Json::number(3)))
  let children = instantiate_reusable(decoded.jobs[0], inputs)
  assert_eq(children[0].id, "call/build")
  assert_eq(children[0].context_prefix, "call/")
  assert_eq(children[0].permissions.api_mask(), 1)
  assert_true(children[0].permissions.allows(Source))
  assert_false(children[0].permissions.allows(IdTokenWrite))
  assert_eq(
    reusable_outputs(
      decoded.jobs[0],
      { "build": { result: "success", outputs: { "version": "1.2.3" }, } },
      inputs,
      Map([]),
    ),
    { "version": "1.2.3" },
  )
}

///|
test "empty reusable secret declarations and mappings are accepted" {
  let callee = reusable_callee_fixture.replace(
    old="    outputs:",
    new="    secrets: {}\n    outputs:",
  )
  let caller = reusable_caller_fixture.replace(
    old="    with: {enabled: true, count: 3, label: release}",
    new="    with: {enabled: true, count: 3, label: release}\n    secrets: {}",
  )
  assert_true(
    parse(caller, reusable={ ".github/workflows/callee.yml": callee }).jobs[0].reusable_call
    is Some(_),
  )
  for mapping in ["inherit", "{token: ${{ secrets.TOKEN }}}"] {
    let rejected = try {
      ignore(
        parse(caller.replace(old="secrets: {}", new="secrets: " + mapping), reusable={
          ".github/workflows/callee.yml": callee,
        }),
      )
      false
    } catch {
      InvalidWorkflow(_) => true
    }
    assert_true(rejected)
  }
}

///|
test "reusable workflows reject moving refs cycles undeclared inputs and wrong types" {
  let sources = { ".github/workflows/callee.yml": reusable_callee_fixture }
  for
    source in [
      reusable_caller_fixture.replace_all(
        old="./.github/workflows/callee.yml",
        new="owner/repo/.github/workflows/callee.yml@master",
      ),
      reusable_caller_fixture.replace_all(
        old="./.github/workflows/callee.yml",
        new="./.github/workflows/../callee.yml",
      ),
      reusable_caller_fixture.replace_all(
        old="./.github/workflows/callee.yml",
        new="./.github/workflows/.yml",
      ),
      reusable_caller_fixture.replace_all(
        old="./.github/workflows/callee.yml",
        new="./.github/workflows/-bad.yml",
      ),
      reusable_caller_fixture.replace_all(
        old="enabled: true",
        new="enabled: 'true'",
      ),
      reusable_caller_fixture.replace_all(
        old="enabled: true",
        new="unknown: true",
      ),
      reusable_caller_fixture.replace_all(old="enabled: true, ", new=""),
    ] {
    try ignore(parse(source, reusable=sources)) catch {
      InvalidWorkflow(_) => ()
    } noraise {
      _ => fail("invalid reusable workflow accepted")
    }
  }
  let cycle = "on: workflow_call\njobs:\n  loop:\n    uses: ./.github/workflows/callee.yml\n"
  try
    ignore(parse(cycle, reusable={ ".github/workflows/callee.yml": cycle }))
  catch {
    InvalidWorkflow(message) => assert_true(message.contains("cycle"))
  } noraise {
    _ => fail("recursive callee accepted")
  }
}

///|
async test "CI required selects the fail-fast release matrix and the Windows bundle" {
  let source = @fs.read_file("../.github/workflows/ci.yml").text()
  let workflow = parse(source, jobs=["required"]) catch {
    InvalidWorkflow(message) => fail(message)
  }
  let required = workflow.jobs
    .iter()
    .find_first(job => job.id == "required")
    .unwrap()
  let bundle = workflow.jobs
    .iter()
    .find_first(job => job.id == "windows-runner-bundle")
    .unwrap()
  let matrix = workflow.jobs.filter(job => job.matrix_group == "checks")
  assert_eq(workflow.jobs.length(), 16)
  assert_eq(matrix.map(job => job.matrix["check"]), [
    Json::string("self-check"),
    Json::string("self-check"),
    Json::string("self-check"),
    Json::string("self-check"),
    Json::string("docker-ssh"),
    Json::string("windows-runner"),
    Json::string("macos-runner"),
    Json::string("frontend"),
    Json::string("frontend"),
    Json::string("frontend"),
    Json::string("frontend"),
    Json::string("frontend"),
    Json::string("build-deploy-regressions"),
    Json::string("mooncakes-version"),
  ])
  let matrix_ids = matrix.map(job => job.id)
  assert_eq(bundle.needs, matrix_ids)
  assert_eq(required.needs.length(), matrix_ids.length() + 1)
  assert_true(matrix_ids.all(id => required.needs.contains(id)))
  assert_true(required.needs.contains(bundle.id))
  assert_true(matrix.all(job => job.fail_fast))
  let windows = matrix
    .iter()
    .find_first(job => job.name == "Windows runner")
    .unwrap()
  assert_eq(windows.runs_on, ["self-hosted", "windows", "x64", "windows-2025"])
  let frontend = matrix
    .iter()
    .find_first(job => job.name == "Playwright (1/5)")
    .unwrap()
  assert_true(
    frontend.steps.any(step => {
      step.kind is Action(action) &&
      action.reference.render() == "./.github/actions/frontend-checks" &&
      step.settings.condition == Some("matrix.check == 'frontend'")
    }),
  )
}

///|
test "workflow call input declarations require types and strictly typed defaults" {
  for
    declaration in [
      "{default: false}", "{type: boolean, default: 'false'}", "{type: number, default: '3'}",
      "{type: choice, options: [a]}",
    ] {
    try
      ignore(
        triggers(
          "on:\n  workflow_call:\n    inputs:\n      value: " + declaration,
        ),
      )
    catch {
      InvalidWorkflow(_) => ()
    } noraise {
      _ => fail("untyped reusable input accepted")
    }
  }
}

///|
test "nested expansion contributes to the global executable job budget" {
  let callee = "on: workflow_call\njobs:\n  build:\n    runs-on: self-hosted\n    strategy:\n      matrix:\n        index: [" +
    Array::makei(600, index => index.to_string()).join(",") +
    "]\n    steps: [{run: echo build}]\n"
  let caller = "on: workflow_dispatch\njobs:\n  one:\n    uses: ./.github/workflows/callee.yml\n  two:\n    uses: ./.github/workflows/callee.yml\n"
  try
    ignore(parse(caller, reusable={ ".github/workflows/callee.yml": callee }))
  catch {
    InvalidWorkflow(message) =>
      assert_true(message.contains("1024 jobs"), msg=message)
  } noraise {
    _ => fail("callee jobs escaped the workflow budget")
  }
}
