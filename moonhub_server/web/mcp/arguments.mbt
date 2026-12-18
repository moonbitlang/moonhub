///|
priv enum SchemaType {
  Single(String)
  Multiple(Array[String])
}

///|
impl ToJson for SchemaType with fn to_json(self) {
  match self {
    Single(name) => Json::string(name)
    Multiple(types) => ToJson::to_json(types)
  }
}

///|
priv enum PropertyRule {
  Closed
  Values(JsonSchema)
}

///|
impl ToJson for PropertyRule with fn to_json(self) {
  match self {
    Closed => Json::boolean(false)
    Values(schema) => ToJson::to_json(schema)
  }
}

///|
#derive(ToJson(fields(kind(rename="type"), choices(rename="enum"), additional(rename="additionalProperties"), max_items(rename="maxItems"), max_properties(rename="maxProperties"), negation(rename="not"), condition(rename="if"), when_true(rename="then"), when_false(rename="else"), constant(rename="const"), alternatives(rename="anyOf"), default_value(rename="default"))))
priv struct JsonSchema {
  kind : SchemaType?
  pattern : String?
  choices : Array[String]?
  properties : Map[String, JsonSchema]?
  required : Array[String]?
  additional : PropertyRule?
  max_items : Int32?
  max_properties : Int32?
  items : JsonSchema?
  negation : JsonSchema?
  condition : JsonSchema?
  when_true : JsonSchema?
  when_false : JsonSchema?
  constant : String?
  minimum : Int32?
  maximum : Int32?
  alternatives : Array[JsonSchema]?
  description : String?
  default_value : String?
}

///|
let empty_schema : JsonSchema = {
  kind: None,
  pattern: None,
  choices: None,
  properties: None,
  required: None,
  additional: None,
  max_items: None,
  max_properties: None,
  items: None,
  negation: None,
  condition: None,
  when_true: None,
  when_false: None,
  constant: None,
  minimum: None,
  maximum: None,
  alternatives: None,
  description: None,
  default_value: None,
}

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
fn ArgumentConstraint::schema(self : ArgumentConstraint) -> JsonSchema {
  match self {
    Text => { ..empty_schema, kind: Some(Single("string")), }
    Flag => { ..empty_schema, kind: Some(Single("boolean")), }
    Choice(values) =>
      { ..empty_schema, kind: Some(Single("string")), choices: Some(values), }
    NullableId =>
      {
        ..empty_schema,
        kind: Some(Multiple(["string", "null"])),
        pattern: Some("^[1-9][0-9]*$"),
      }
    Positive | Version | Edit | State =>
      {
        ..empty_schema,
        kind: Some(Single("string")),
        pattern: Some("^[1-9][0-9]*$"),
      }
    Nonnegative | Revision =>
      {
        ..empty_schema,
        kind: Some(Single("string")),
        pattern: Some("^(0|[1-9][0-9]*)$"),
      }
    Page =>
      {
        ..empty_schema,
        kind: Some(Single("string")),
        pattern: Some("^([1-9][0-9]{0,4}|100000)$"),
      }
    Timeout =>
      {
        ..empty_schema,
        kind: Some(Single("string")),
        pattern: Some("^([1-9]|1[0-9]|2[0-5])$"),
      }
    Context =>
      {
        ..empty_schema,
        kind: Some(Single("string")),
        pattern: Some(
          "^(0|[1-9][0-9]{0,3}|1[0-9]{4}|\{@diff_protocol.line_limit})$",
        ),
      }
    Inputs =>
      {
        ..empty_schema,
        kind: Some(Single("object")),
        max_properties: Some(@dispatch.MaxInputs),
        additional: Some(
          Values({
            ..empty_schema,
            kind: Some(Multiple(@dispatch.DispatchInputValue::json_types())),
          }),
        ),
      }
    Jobs =>
      {
        ..empty_schema,
        kind: Some(Single("array")),
        max_items: Some(@dispatch.MaxJobs),
        items: Some({ ..empty_schema, kind: Some(Single("string")), }),
      }
    Checks => {
      let label : JsonSchema = {
        ..empty_schema,
        kind: Some(Single("string")),
        negation: Some({ ..empty_schema, pattern: Some("::"), }),
      }
      {
        ..empty_schema,
        kind: Some(Single("array")),
        max_items: Some(@collaboration.MaxRequiredChecks),
        items: Some({
          ..empty_schema,
          kind: Some(Single("object")),
          additional: Some(Closed),
          required: Some(["kind", "workflow"]),
          properties: Some({
            "kind": {
              ..empty_schema,
              choices: Some(["workflow", "job", "check"]),
            },
            "workflow": label,
            "name": label,
          }),
          condition: Some({
            ..empty_schema,
            properties: Some({
              "kind": { ..empty_schema, constant: Some("workflow"), },
            }),
          }),
          when_true: Some({
            ..empty_schema,
            negation: Some({ ..empty_schema, required: Some(["name"]), }),
          }),
          when_false: Some({ ..empty_schema, required: Some(["name"]), }),
        }),
      }
    }
    Queue =>
      {
        ..empty_schema,
        kind: Some(Multiple(["null", "object"])),
        additional: Some(Closed),
        properties: Some(properties(queue_options)),
      }
    QueueCount | QueueMinutes => {
      let (limit, pattern) = if self is QueueCount {
        (100, "^([1-9][0-9]?|100)$")
      } else {
        (1440, "^([1-9][0-9]{0,2}|1[0-3][0-9]{2}|14[0-3][0-9]|1440)$")
      }
      {
        ..empty_schema,
        alternatives: Some([
          {
            ..empty_schema,
            kind: Some(Single("string")),
            pattern: Some(pattern),
          },
          {
            ..empty_schema,
            kind: Some(Single("integer")),
            minimum: Some(1),
            maximum: Some(limit),
          },
        ]),
      }
    }
  }
}

///|
fn properties(specs : Array[ArgumentSpec]) -> Map[String, JsonSchema] {
  let result : Map[String, JsonSchema] = Map([])
  for spec in specs {
    result[spec.name] = {
      ..spec.constraint.schema(),
      description: spec.description,
      default_value: spec.default_value,
    }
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
