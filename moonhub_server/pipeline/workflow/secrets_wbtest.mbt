///|
test "secret env is normalized after precedence and kept separate from public interpolation" {
  let source =
    #|on: workflow_dispatch
    #|env:
    #|  TOKEN: ${{ secrets.original }}
    #|  REMOVED: ${{ secrets.ignored }}
    #|jobs:
    #|  build:
    #|    runs-on: self-hosted
    #|    env:
    #|      REMOVED: public
    #|    steps:
    #|      - run: echo hello
    #|        env:
    #|          TOKEN: ${{ secrets.actual }}
    #|          HEAD: ${{ github.head_ref }}
  let step = resolve_context(parse(source), {
      ..mr_context,
      head_ref: "${{secrets.INJECTED}}",
    }).jobs[0].steps[0]
  assert_eq(step.settings.literals().get("TOKEN"), None)
  assert_eq(
    step.kind.secret_bindings(step.settings).get("TOKEN"),
    Some("ACTUAL"),
  )
  assert_eq(step.kind.secret_bindings(step.settings).length(), 1)
  assert_eq(step.settings.literals().get("REMOVED"), Some("public"))
  assert_eq(step.settings.literals().get("HEAD"), Some("${{secrets.INJECTED}}"))
  assert_eq(step.kind.secret_bindings(step.settings).get("HEAD"), None)
  let decoded : Step = @json.from_json(ToJson::to_json(step))
  assert_eq(
    decoded.kind.secret_bindings(decoded.settings).get("TOKEN"),
    Some("ACTUAL"),
  )
}

///|
test "secret expressions reject concatenation indexing functions and reserved names" {
  for
    value in [
      "prefix-${{ secrets.TOKEN }}", "${{ secrets.TOKEN }}suffix", "${{ secrets['TOKEN'] }}",
      "${{ secrets.TOKEN || 'x' }}", "${{ secrets.GITHUB_TOKEN }}", "${{ secrets.1TOKEN }}",
      "${{ secrets. }}", "${{ format('{0}', '}}') || secrets.TOKEN }}", "${{ format('{0}', '''}}') || secrets.TOKEN }}",
    ] {
    try
      ignore(
        parse(basic_workflow + "\n        env: {TOKEN: \"" + value + "\"}"),
      )
    catch {
      InvalidWorkflow(_) => ()
    } noraise {
      _ => fail("accepted invalid secret expression")
    }
  }
  assert_true(
    (Some((@json.from_json({ "run": "true" }) : Step)) catch { _ => None })
    is None,
  )
}
