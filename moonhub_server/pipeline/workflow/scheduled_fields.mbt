///|
// Keep the original templates separate from the concrete runner plan. A
// resolved value, including a literal '${{' from a variable, is never reparsed.
#derive(Debug, ToJson, FromJson)
pub enum ScheduledField {
  JobName(String)
  JobTimeout(String)
  StepName(Int32, String)
  StepTimeout(Int32, String)
  Directory(Int32, String)
}

///|
fn template_ready(
  source : String,
  needs : Array[String],
  available : Map[String, Json],
) -> Bool raise InvalidWorkflow {
  let referenced = Set([])
  ignore(
    schedule_template(
      source,
      validation_context(JobPolicy),
      validate_output=true,
      needs~,
      referenced~,
    ),
  )
  referenced.iter().all(root => available.contains(root))
}

///|
fn timeout_value(value : Json, ctx : String) -> Int32 raise InvalidWorkflow {
  let number = match value {
    String(text) => @json.parse(text.trim()) catch { _ => Json::null() }
    other => other
  }
  guard number is Number(n, ..) &&
    n >= 1 &&
    n <= 360 &&
    n.to_int().to_double() == n else {
    raise InvalidWorkflow("\{ctx} must be an integer between 1 and 360")
  }
  n.to_int()
}

///|
fn scheduled_timeout(
  source : String,
  context : Map[String, Json],
  ctx : String,
) -> Int32 raise InvalidWorkflow {
  timeout_value(scheduling_expression(source, context, extended=true), ctx)
}

///|
pub fn Job::resolve_scheduled_fields(
  self : Job,
  context : Map[String, Json],
) -> Job raise InvalidWorkflow {
  guard self.scheduled_fields is Some(fields) else { return self }
  let mut name = self.name
  let mut timeout_minutes = self.timeout_minutes
  let steps = self.steps.copy()
  let mut bytes = 0
  let render = (source : String) => {
    let value = scheduling_template(source, context, extended=true)
    bytes += @utf8.encode(value).length()
    guard bytes <= 1048576 else {
      raise InvalidWorkflow("resolved job exceeds 1 MiB")
    }
    value
  }
  for field in fields {
    match field {
      JobName(text) => name = render(text)
      JobTimeout(text) =>
        timeout_minutes = scheduled_timeout(
          text, context, "job.timeout-minutes",
        )
      StepName(i, text) => steps[i] = { ..steps[i], name: render(text), }
      StepTimeout(i, text) =>
        steps[i] = {
          ..steps[i],
          timeout_minutes: Some(
            scheduled_timeout(text, context, "step.timeout-minutes"),
          ),
        }
      Directory(i, text) => {
        guard i >= 0 && steps[i].kind is Run(script) else {
          raise InvalidWorkflow("working-directory requires a run step")
        }
        let directory = render(text)
        validate_directory(directory, "step.working-directory")
        steps[i] = {
          ..steps[i],
          kind: Run({ ..script, working_directory: directory, }),
        }
      }
    }
  }
  { ..self, name, timeout_minutes, steps, scheduled_fields: None, }
}
