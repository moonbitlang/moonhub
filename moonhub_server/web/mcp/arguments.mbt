///|
priv struct ArgumentSpec {
  name : String
  required : Bool
  constraint : ArgumentConstraint
  description : String?
  default_value : String?
}

///|
priv enum ArgumentConstraint {
  Text
  Flag
  Choice(Array[String])
  NullableId
  Positive
  Version
  Edit
  State
  Nonnegative
  Revision
  Page
  Timeout
  Context
  Inputs
  Jobs
  Checks
  Queue
  QueueCount
  QueueMinutes
}

///|
fn required(
  name : String,
  constraint : ArgumentConstraint,
  description? : String,
) -> ArgumentSpec {
  { name, constraint, required: true, description, default_value: None, }
}

///|
fn optional(
  name : String,
  constraint : ArgumentConstraint,
  description? : String,
  default_value? : String,
) -> ArgumentSpec {
  { name, constraint, required: false, description, default_value, }
}

///|
let queue_options : Array[ArgumentSpec] = [
  optional("merge_method", Choice(["merge", "squash", "rebase"])),
  optional("only_passing", Flag),
  optional("build_concurrency", QueueCount),
  optional("minimum_batch", QueueCount),
  optional("maximum_batch", QueueCount),
  optional("timeout_minutes", QueueMinutes),
  optional("batch_wait_minutes", QueueMinutes),
]

///|
fn ArgumentConstraint::schema(self : ArgumentConstraint) -> Map[String, Json] {
  match self {
    Text => { "type": "string" }
    Flag => { "type": "boolean" }
    Choice(values) => { "type": "string", "enum": ToJson::to_json(values) }
    NullableId => { "type": ["string", "null"], "pattern": "^[1-9][0-9]*$" }
    Positive | Version | Edit | State =>
      { "type": "string", "pattern": "^[1-9][0-9]*$" }
    Nonnegative | Revision =>
      { "type": "string", "pattern": "^(0|[1-9][0-9]*)$" }
    Page => { "type": "string", "pattern": "^([1-9][0-9]{0,4}|100000)$" }
    Timeout => { "type": "string", "pattern": "^([1-9]|1[0-9]|2[0-5])$" }
    Context =>
      {
        "type": "string",
        "pattern": "^(0|[1-9][0-9]{0,3}|1[0-9]{4}|\{@diff_protocol.line_limit})$",
      }
    Inputs =>
      {
        "type": "object",
        "maxProperties": Json(@dispatch.MaxInputs),
        "additionalProperties": {
          "type": @dispatch.DispatchInputValue::json_types(),
        },
      }
    Jobs =>
      {
        "type": "array",
        "maxItems": Json(@dispatch.MaxJobs),
        "items": { "type": "string" },
      }
    Checks => {
      let label : Json = { "type": "string", "not": { "pattern": "::" } }
      {
        "type": "array",
        "maxItems": Json(@collaboration.MaxRequiredChecks),
        "items": {
          "type": "object",
          "additionalProperties": false,
          "required": ["kind", "workflow"],
          "properties": {
            "kind": { "enum": ["workflow", "job", "check"] },
            "workflow": label,
            "name": label,
          },
          "if": { "properties": { "kind": { "const": "workflow" } } },
          "then": { "not": { "required": ["name"] } },
          "else": { "required": ["name"] },
        },
      }
    }
    Queue =>
      {
        "type": ["null", "object"],
        "additionalProperties": false,
        "properties": Json(properties(queue_options)),
      }
    QueueCount | QueueMinutes => {
      let (limit, pattern) = if self is QueueCount {
        (100, "^([1-9][0-9]?|100)$")
      } else {
        (1440, "^([1-9][0-9]{0,2}|1[0-3][0-9]{2}|14[0-3][0-9]|1440)$")
      }
      {
        "anyOf": [
          { "type": "string", "pattern": pattern },
          { "type": "integer", "minimum": 1, "maximum": limit },
        ],
      }
    }
  }
}

///|
fn properties(specs : Array[ArgumentSpec]) -> Map[String, Json] {
  let result : Map[String, Json] = Map([])
  for spec in specs {
    let fields = spec.constraint.schema()
    if spec.description is Some(text) {
      fields["description"] = Json(text)
    }
    if spec.default_value is Some(value) {
      fields["default"] = Json(value)
    }
    result[spec.name] = Json(fields)
  }
  result
}

///|
priv struct Arguments {
  fields : Map[String, Json]
  numbers : Map[String, Int64]
  mut inputs : @dispatch.DispatchInputs?
  mut jobs : @dispatch.SelectedJobs?
  mut protection : @v1.SetBranchProtection?
}

///|
fn ArgumentSpec::decode(
  self : ArgumentSpec,
  value : Json,
  args : Arguments,
) -> Unit raise {
  let key = self.name
  fn invalid(expected : String) -> @domain.AppError {
    @domain.BadRequest(message=key + " must be " + expected)
  }
  match self.constraint {
    Text => {
      guard value is String(_) else { raise invalid("a string") }
    }
    Flag => {
      guard value is (True | False) else { raise invalid("a boolean") }
    }
    Choice(choices) => {
      guard value is String(s) && choices.contains(s) else {
        raise invalid("one of " + choices.join(", "))
      }
    }
    Inputs => args.inputs = Some(@dispatch.DispatchInputs::decode(value))
    Jobs => args.jobs = Some(@dispatch.SelectedJobs::decode(value))
    Checks => {
      guard value is Array(items) &&
        items.length() <= @collaboration.MaxRequiredChecks else {
        raise invalid(
          "an array of at most \{@collaboration.MaxRequiredChecks} selectors",
        )
      }
      for item in items {
        guard item is Object(fields) &&
          fields.keys().all(k => ["kind", "workflow", "name"].contains(k)) else {
          raise invalid("workflow, job or check selectors")
        }
      }
    }
    Queue => {
      if value is Null {
        return
      }
      guard value is Object(options) else { raise invalid("an object or null") }
      for name, option in options {
        guard queue_options.iter().find_first(s => s.name == name) is Some(spec) else {
          raise invalid("an object with known queue options")
        }
        spec.decode(option, args)
      }
    }
    QueueCount | QueueMinutes => {
      let limit = if self.constraint is QueueCount { 100L } else { 1440L }
      let expected = "an integer between 1 and \{limit}"
      match value {
        Number(n, ..) if n >= 1.0 &&
          n <= limit.to_double() &&
          n == n.to_int64().to_double() => ()
        String(_) => {
          let n : @v1.ResourceId = @json.from_json(value) catch {
            _ => raise invalid(expected)
          }
          guard n.0 <= limit else { raise invalid(expected) }
        }
        _ => raise invalid(expected)
      }
    }
    NullableId if value is Null => ()
    Positive | NullableId =>
      args.numbers[key] = (@json.from_json(value) : @v1.ResourceId).0
    Version => args.numbers[key] = (@json.from_json(value) : @v1.Version).0
    Edit => args.numbers[key] = (@json.from_json(value) : @v1.EditVersion).0
    State =>
      args.numbers[key] = (@json.from_json(value) : @v1.DiscussionStateVersion).0
    Nonnegative =>
      args.numbers[key] = (@json.from_json(value) : @v1.WriteVersion).0
    Revision =>
      args.numbers[key] = (@json.from_json(value) : @v1.RevisionVersion).0
    Page => args.numbers[key] = (@json.from_json(value) : @v1.Page).0
    Timeout => {
      let n = (@json.from_json(value) : @v1.ResourceId).0
      guard n <= 25L else { raise invalid("a decimal string from 1 to 25") }
      args.numbers[key] = n
    }
    Context => {
      let n = (@json.from_json(value) : @v1.WriteVersion).0
      guard n <= @diff_protocol.line_limit.to_int64() else {
        raise invalid("a decimal string from 0 to \{@diff_protocol.line_limit}")
      }
      args.numbers[key] = n
    }
  }
}

///|
fn Tool::decode(self : Tool, fields : Map[String, Json]) -> Arguments raise {
  let args : Arguments = {
    fields,
    numbers: Map([]),
    inputs: None,
    jobs: None,
    protection: None,
  }
  for key, _ in fields {
    guard self.arguments.any(a => a.name == key) else {
      raise @domain.BadRequest(message="Unsupported argument: " + key)
    }
  }
  for spec in self.arguments {
    if fields.get(spec.name) is Some(value) {
      spec.decode(value, args) catch {
        @dispatch.InvalidDispatch(message) => raise @domain.BadRequest(message~)
        @json.JsonDecodeError(_) => {
          let expected = match spec.constraint {
            Page => "a decimal string from 1 to 100000"
            Timeout => "a decimal string from 1 to 25"
            Revision | Nonnegative | Context => "a nonnegative decimal string"
            NullableId => "a positive decimal string or null"
            _ => "a positive decimal string"
          }
          raise @domain.BadRequest(message=spec.name + " must be " + expected)
        }
        err => raise err
      }
    } else if spec.required {
      raise @domain.BadRequest(message="Missing argument: " + spec.name)
    }
  }
  if self.name == "moonhub_set_branch_protection" {
    args.protection = Some(@commands.decode(fields))
  }
  args
}
