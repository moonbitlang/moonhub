///|
// Captured once, never rebuilt from current branch/MR state.
pub type RunContext = @v1.RunContext

///|
/// Preserve dispatch numbers in the immutable snapshot.
pub fn parse_run_context(text : String) -> RunContext raise {
  let json = @json.parse(text, preserve_number_repr=true)
  let context : RunContext = @json.from_json(json)
  let { event_name, release_tag, .. } = context
  guard (event_name == "release" && release_tag is Some(tag) && !tag.is_empty()) ||
    (event_name != "release" && release_tag is None) else {
    raise InvalidWorkflow("invalid release event context")
  }
  context
}

///|
priv enum EnvSegment {
  Literal(String)
  Field(String)
}

///|
fn env_segments(
  value : String,
  ctx : String,
) -> Array[EnvSegment] raise InvalidWorkflow {
  let result : Array[EnvSegment] = []
  let mut rest = value
  while rest.split_once("${{") is Some((before, expression)) {
    result.push(Literal(before.to_owned()))
    guard split_expression_delimiter(expression) is Some((field, after)) else {
      raise InvalidWorkflow("\{ctx}: unterminated env expression")
    }
    let field = field.trim().to_owned()
    guard [
      "github.repository", "github.sha", "github.event_name", "github.head_ref",
      "github.base_ref", "github.event.merge_group.base_sha", "github.event.merge_group.base_ref",
      "github.event.merge_group.head_sha", "github.event.merge_group.head_ref", "github.event_path",
    ].contains(field) else {
      raise InvalidWorkflow("\{ctx}: unsupported env expression \{field}")
    }
    result.push(Field(field))
    rest = after
  }
  result.push(Literal(rest))
  result
}

///|
pub fn resolve_context(
  workflow : Workflow,
  context : RunContext,
) -> Workflow raise InvalidWorkflow {
  let jobs = workflow.jobs.map(job => {
    let steps = job.steps.map(step => {
      fn resolve(
        name : String,
        input : @protocol.StepValue,
      ) -> @protocol.StepValue raise InvalidWorkflow {
        guard input is Literal(value) else { return input }
        let output = StringBuilder()
        for
          segment in env_segments(
            value,
            "jobs.\{job.id}.steps.\{step.id}.env.\{name}",
          ) {
          output.write_string(
            match segment {
              Literal(text) => text
              Field("github.repository") => context.repository
              Field("github.sha") => context.sha
              Field("github.event_name") => context.event_name
              Field("github.head_ref") => context.head_ref
              Field("github.base_ref") => context.base_ref
              Field("github.event_path") => "${{ github.event_path }}"
              Field(field) => {
                let key = field
                  .strip_prefix("github.event.merge_group.")
                  .unwrap()
                  .to_owned()
                match context.event.bind(event => event.get("merge_group")) {
                  Some(Object(group)) =>
                    match group.get(key) {
                      Some(String(value)) => value
                      _ => ""
                    }
                  _ => ""
                }
              }
            },
          )
        }
        let resolved = output.to_string()
        guard !resolved.contains("\u{0000}") &&
          @utf8.encode(resolved).length() <= max_source_bytes else {
          raise InvalidWorkflow(
            "resolved env value exceeds 64 KiB or contains NUL",
          )
        }
        Literal(resolved)
      }
      let bindings = step.settings.bindings.map((name, binding) => {
        match binding {
          Inherited(value) =>
            @protocol.EnvBinding::Inherited(resolve(name, value))
          Override(value) => Override(resolve(name, value))
        }
      })
      {
        ..step,
        settings: { ..step.settings, bindings, },
        kind: match step.kind {
          Action(action) =>
            Action({ ..action, inputs: action.inputs.map(resolve), })
          other => other
        },
      }
    })
    {
      ..job,
      steps,
      reusable_call: job.reusable_call.map(call => {
        ..call,
        definition: resolve_context(call.definition, context),
      }),
    }
  })
  let result = { ..workflow, jobs, }
  guard @utf8.encode(ToJson::to_json(result).stringify()).length() <=
    max_workflow_plan_bytes else {
    raise InvalidWorkflow("resolved workflow exceeds 4 MiB")
  }
  result
}
