///|
let mr_context : RunContext = {
  repository: "alice/demo",
  sha: "a".repeat(40),
  event_name: "pull_request",
  head_ref: "feature/one",
  base_ref: "master",
  inputs: Map([]),
  variables: Map([]),
  release_tag: None,
  event: None,
}

///|
test "release snapshots round trip a tag without changing older context JSON" {
  let context = {
    ..mr_context,
    event_name: "release",
    head_ref: "",
    base_ref: "",
    release_tag: Some("v1.2.3"),
    event: None,
  }
  let encoded = ToJson::to_json(context)
  assert_true(encoded is { "release_tag": String("v1.2.3"), .. })
  let restored : RunContext = @json.from_json(encoded)
  assert_eq(restored.release_tag, Some("v1.2.3"))
  let legacy = ToJson::to_json(mr_context)
  assert_false(legacy is { "release_tag": _, .. })
  let restored_legacy : RunContext = @json.from_json(legacy)
  assert_eq(restored_legacy.release_tag, None)
}

///|
test "env references resolve once after workflow job step precedence" {
  let source =
    #|on: pull_request
    #|env:
    #|  REPO: ${{ github.repository }}
    #|  LEVEL: ${{ github.event_name }}
    #|jobs:
    #|  test:
    #|    runs-on: self-hosted
    #|    env:
    #|      LEVEL: ${{ github.head_ref }}
    #|      SHA: prefix-${{github.sha}}-${{ github.sha }}
    #|    steps:
    #|      - run: echo test
    #|        env:
    #|          LEVEL: ${{ github.base_ref }}
    #|          STATIC: literal
    #|      - run: echo second
  let parsed = parse(source)
  assert_eq(
    parsed.jobs[0].steps[0].settings.literals().get("REPO"),
    Some("${{ github.repository }}"),
  )
  let resolved = resolve_context(parsed, mr_context)
  let first = resolved.jobs[0].steps[0]
  assert_eq(first.settings.literals().get("REPO"), Some("alice/demo"))
  assert_eq(first.settings.literals().get("LEVEL"), Some("master"))
  assert_eq(
    first.settings.literals().get("SHA"),
    Some("prefix-" + mr_context.sha + "-" + mr_context.sha),
  )
  assert_eq(first.settings.literals().get("STATIC"), Some("literal"))
  assert_eq(
    resolved.jobs[0].steps[1].settings.literals().get("LEVEL"),
    Some("feature/one"),
  )
  assert_true(first.kind is Run(script) && script.run == "echo test")
}

///|
test "event path survives workflow resolution for runner-time delivery" {
  let workflow = parse(
    basic_workflow.replace_all(
      old="echo hello",
      new="echo hello\n        env: {EVENT_PATH: '${{ github.event_path }}'}",
    ),
  ) catch {
    InvalidWorkflow(message) => fail(message)
  }
  let resolved = resolve_context(workflow, {
    ..mr_context,
    event_name: "merge_group",
  })
  assert_eq(
    resolved.jobs[0].steps[0].settings.templates().get("env:EVENT_PATH"),
    Some("${{ github.event_path }}"),
  )
}

///|
test "runtime expressions retain templates while invalid interpolation is rejected" {
  for expression in ["${{ secrets.TOKEN }}suffix", "${{ }}", "${{ github.sha"] {
    expect_invalid(
      basic_workflow +
      "\n        env: {VALUE: \"" +
      expression.replace_all(old="\"", new="\\\"") +
      "\"}",
      "expression",
    )
  }
  let dynamic = parse(
    basic_workflow.replace_all(
      old="echo hello",
      new="echo '${{ steps.first.outputs.value }}'",
    ),
  )
  assert_true(
    dynamic.jobs[0].steps[0].kind is Run(script) && script.run.contains("${{"),
  )
  let metadata = parse(
    basic_workflow.replace_all(
      old="    runs-on: [self-hosted, linux]",
      new="    name: '${{ github.sha }}'\n    runs-on: [self-hosted, linux]",
    ) +
    "\n        working-directory: '${{ github.head_ref }}'",
  ) catch {
    InvalidWorkflow(message) => fail(message)
  }
  assert_eq(metadata.jobs[0].name, "build")
  assert_true(
    metadata.jobs[0].steps[0].kind is Run(script) &&
    script.working_directory == ".",
  )
  let resolved = metadata.jobs[0].resolve_scheduled_fields({
    "github": { "sha": "revision", "head_ref": "feature/one" },
    "inputs": {},
    "vars": {},
    "needs": {},
    "matrix": {},
    "strategy": {},
  })
  assert_eq(resolved.name, "revision")
  assert_true(
    resolved.steps[0].kind is Run(script) &&
    script.working_directory == "feature/one",
  )
  expect_invalid(
    basic_workflow + "\n        env: {GITHUB_SHA: '${{ github.sha }}'}",
    "reserved",
  )
}

///|
test "metadata interpolation is not recursive and missing MR fields are empty" {
  let workflow = parse(
    basic_workflow +
    "\n        env: {HEAD: '${{ github.head_ref }}', BASE: '${{ github.base_ref }}', EVENT: '${{github.event_name}}'}",
  )
  let hostile = "feature/$(touch-injected);`echo-danger`-${{ secrets.TOKEN }}"
  let resolved = resolve_context(workflow, { ..mr_context, head_ref: hostile, })
  assert_eq(
    resolved.jobs[0].steps[0].settings.literals().get("HEAD"),
    Some(hostile),
  )
  assert_true(
    resolved.jobs[0].steps[0].kind is Run(script) && script.run == "echo hello",
  )
  for event in ["push", "workflow_dispatch"] {
    let resolved = resolve_context(workflow, {
      ..mr_context,
      event_name: event,
      head_ref: "",
      base_ref: "",
      inputs: Map([]),
      variables: Map([]),
      release_tag: None,
      event: None,
    })
    assert_eq(
      resolved.jobs[0].steps[0].settings.literals().get("HEAD"),
      Some(""),
    )
    assert_eq(
      resolved.jobs[0].steps[0].settings.literals().get("BASE"),
      Some(""),
    )
    assert_eq(
      resolved.jobs[0].steps[0].settings.literals().get("EVENT"),
      Some(event),
    )
  }
}

///|
test "scheduled display fields and default working directories defer direct needs" {
  let workflow = parse(
    (
      #|on: workflow_dispatch
      #|jobs:
      #|  prepare:
      #|    runs-on: self-hosted
      #|    steps: [{run: echo prepare}]
      #|  build:
      #|    needs: prepare
      #|    defaults:
      #|      run:
      #|        working-directory: '${{ needs.prepare.outputs.directory }}'
      #|    name: '${{ inputs.label }} · ${{ vars.SUFFIX }}'
      #|    timeout-minutes: ${{ fromJSON(needs.prepare.outputs.minutes) }}
      #|    runs-on: self-hosted
      #|    steps: [{run: echo build, timeout-minutes: '${{ 20 }}'}]
    ),
  ) catch {
    InvalidWorkflow(message) => fail(message)
  }
  let unresolved = workflow.jobs[1]
  assert_eq(unresolved.timeout_minutes, 360)
  let needs : Map[String, @protocol.JobNeed] = {
    "prepare": {
      result: "success",
      outputs: { "directory": "generated", "minutes": "45" },
    },
  }
  let resolved = unresolved.resolve_scheduled_fields({
    "github": {},
    "inputs": { "label": "Build" },
    "vars": { "SUFFIX": "linux" },
    "needs": ToJson::to_json(needs),
    "matrix": {},
    "strategy": {},
  })
  assert_eq(resolved.name, "Build · linux")
  assert_eq(resolved.timeout_minutes, 45)
  guard resolved.steps[0].kind is Run(script) else { fail("run step missing") }
  assert_eq(script.working_directory, "generated")
  assert_eq(resolved.steps[0].timeout_minutes, Some(20))
}

///|
test "scheduled working directories retain path and context restrictions" {
  let workflow = parse(
    "on: workflow_dispatch\njobs:\n  build:\n    runs-on: self-hosted\n    steps: [{run: echo build, working-directory: '${{ inputs.directory }}'}]\n",
  )
  for directory in ["../outside", "/absolute", "bad\\path"] {
    try
      ignore(
        workflow.jobs[0].resolve_scheduled_fields({
          "github": {},
          "inputs": { "directory": directory },
          "vars": {},
          "needs": {},
          "matrix": {},
          "strategy": {},
        }),
      )
    catch {
      InvalidWorkflow(_) => ()
    } noraise {
      _ => fail("invalid scheduled directory accepted")
    }
  }
  try
    ignore(
      parse(
        "on: workflow_dispatch\njobs:\n  build:\n    runs-on: self-hosted\n    steps: [{run: echo build, working-directory: '${{ secrets.PATH }}'}]\n",
      ),
    )
  catch {
    InvalidWorkflow(_) => ()
  } noraise {
    _ => fail("secret context accepted for working-directory")
  }
}

///|
test "scheduled fields reject non-direct needs references" {
  try
    ignore(
      parse(
        (
          #|on: workflow_dispatch
          #|jobs:
          #|  first:
          #|    runs-on: self-hosted
          #|    steps: [{run: echo first}]
          #|  second:
          #|    needs: first
          #|    runs-on: self-hosted
          #|    steps: [{run: echo second}]
          #|  third:
          #|    needs: second
          #|    name: '${{ needs.first.outputs.value }}'
          #|    runs-on: self-hosted
          #|    steps: [{run: echo third}]
        ),
      ),
    )
  catch {
    InvalidWorkflow(message) =>
      assert_true(message.contains("direct dependencies"))
  } noraise {
    _ => fail("non-direct needs reference accepted")
  }
}

///|
test "resolved env size and normalized plan limits remain bounded" {
  let workflow = parse(
    basic_workflow + "\n        env: {HEAD: '${{ github.head_ref }}'}",
  )
  for value in ["x".repeat(65537), "bad\u{0000}value"] {
    try
      ignore(resolve_context(workflow, { ..mr_context, head_ref: value, }))
    catch {
      InvalidWorkflow(_) => ()
    } noraise {
      _ => fail("unsafe resolved env value accepted")
    }
  }
  let step_block = "\n      - run: echo next\n        env: {HEAD: '${{ github.head_ref }}'}".repeat(
    40,
  )
  let source = basic_workflow +
    "\n        env: {HEAD: '${{ github.head_ref }}'}" +
    step_block +
    "\n  second:\n    runs-on: self-hosted\n    steps:\n      - run: echo first\n        env: {HEAD: '${{ github.head_ref }}'}" +
    step_block
  try
    ignore(
      resolve_context(parse(source), {
        ..mr_context,
        head_ref: "x".repeat(60000),
      }),
    )
  catch {
    InvalidWorkflow(message) => assert_true(message.contains("4 MiB"))
  } noraise {
    _ => fail("oversized resolved plan accepted")
  }
}

///|
test "V10 requires captured variables and dispatch inputs" {
  let raw =
    #|{"repository":"a/b","sha":"rev","event_name":"push","head_ref":"","base_ref":"","inputs":{},"variables":{}}
  let saved = parse_run_context(raw)
  assert_true(saved.inputs.is_empty() && saved.variables.is_empty())
  assert_true(saved.event is None && saved.release_tag is None)
  for
    invalid in [
      raw.replace(old="push", new="release"),
      raw.replace(
        old="\"variables\":{}",
        new="\"release_tag\":\"tag\",\"variables\":{}",
      ),
      raw.replace(old="\"inputs\"", new="\"missing\""),
      raw.replace(old="\"variables\"", new="\"missing\""),
    ] {
    assert_true((Some(parse_run_context(invalid)) catch { _ => None }) is None)
  }
}
