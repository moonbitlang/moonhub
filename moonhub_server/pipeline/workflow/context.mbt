///|
// Captured once, never rebuilt from current branch/MR state.
pub type RunContext = @v1.RunContext

///|
/// Preserve dispatch numbers and apply historical defaults only to snapshots.
pub fn parse_run_context(text : String) -> RunContext raise {
  let json = @json.parse(text, preserve_number_repr=true)
  guard json is Object(fields) else {
    raise InvalidWorkflow("invalid run context")
  }
  for key in ["variables", "inputs"] {
    if !fields.contains(key) {
      fields[key] = {}
    }
  }
  for key in ["event", "release_tag"] {
    if fields.get(key) is Some(Null) {
      fields.remove(key)
    }
  }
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
    guard expression.split_once("}}") is Some((field, after)) else {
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
    rest = after.to_owned()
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
      let env : Map[String, String] = Map([])
      let values = step.env.copy()
      let inputs : Map[String, @protocol.ActionInput] = Map([])
      if step.kind is Action(action) {
        for name, input in action.inputs {
          match input {
            Literal(value) => values["input:" + name] = value
            Template(_) | Secret(_) => inputs[name] = input
          }
        }
      }
      for name, value in values {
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
        if name.strip_prefix("input:") is Some(key) {
          inputs[key.to_owned()] = Literal(resolved)
        } else {
          env[name] = resolved
        }
      }
      {
        ..step,
        env,
        kind: match step.kind {
          Action(action) => Action({ ..action, inputs, })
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
  guard @utf8.encode(ToJson::to_json(result).stringify()).length() <= 1048576 else {
    raise InvalidWorkflow("resolved workflow exceeds 1 MiB")
  }
  result
}
