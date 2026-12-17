///|
pub const MaxInputs = 25

///|
pub const MaxBytes = 65535

///|
pub const MaxJobs = 16

///|
pub(all) suberror InvalidDispatch {
  InvalidDispatch(String)
}

///|
pub enum DispatchInputValue {
  Text(String)
  Flag(Bool)
  Numeric(Double, String?)
}

///|
pub fn DispatchInputValue::json_types() -> Array[String] {
  ["string", "boolean", "number"]
}

///|
pub impl ToJson for DispatchInputValue with fn to_json(self) {
  match self {
    Text(s) => Json(s)
    Flag(b) => Json(b)
    Numeric(n, repr) => Json::number(n, repr?)
  }
}

///|
pub struct DispatchInputs {
  priv values : Map[String, DispatchInputValue]
}

///|
pub fn DispatchInputs::decode(
  value : Json,
) -> DispatchInputs raise InvalidDispatch {
  guard value is Object(fields) && fields.length() <= MaxInputs else {
    raise InvalidDispatch(
      "inputs must be an object with at most \{MaxInputs} entries",
    )
  }
  let values : Map[String, DispatchInputValue] = Map([])
  for key, item in fields {
    values[key] = match item {
      String(s) => Text(s)
      True | False => Flag(item is True)
      Number(n, repr~) if !n.is_inf() && !n.is_nan() => Numeric(n, repr)
      _ =>
        raise InvalidDispatch(
          "inputs must contain only strings, booleans or finite numbers",
        )
    }
  }
  guard @utf8.encode(value.stringify()).length() <= MaxBytes else {
    raise InvalidDispatch("inputs exceed \{MaxBytes} bytes")
  }
  { values, }
}

///|
pub fn DispatchInputs::to_map(self : DispatchInputs) -> Map[String, Json] {
  self.values.map((_, v) => ToJson::to_json(v))
}

///|
pub impl ToJson for DispatchInputs with fn to_json(self) {
  Json(self.to_map())
}

///|
pub struct SelectedJobs {
  priv jobs : Array[String]
}

///|
pub fn SelectedJobs::decode(value : Json) -> SelectedJobs raise InvalidDispatch {
  guard value is Array(items) && items.length() <= MaxJobs else {
    raise InvalidDispatch("jobs must be an array of at most \{MaxJobs} strings")
  }
  let jobs = items.map(item => {
    guard item is String(id) else {
      raise InvalidDispatch("jobs must contain strings")
    }
    id
  })
  { jobs, }
}

///|
pub fn SelectedJobs::to_array(self : SelectedJobs) -> Array[String] {
  self.jobs.copy()
}

///|
pub impl ToJson for SelectedJobs with fn to_json(self) {
  ToJson::to_json(self.jobs)
}

///|
pub(all) struct CreateRunRequest {
  branch : String
  workflow : String
  inputs : DispatchInputs?
  jobs : SelectedJobs?
  runner_group : String?
}

///|
pub fn CreateRunRequest::fields() -> Array[String] {
  ["branch", "workflow", "inputs", "jobs", "runner_group"]
}

///|
pub fn CreateRunRequest::decode(
  value : Json,
) -> CreateRunRequest raise InvalidDispatch {
  guard value is Object(fields) else {
    raise InvalidDispatch("expected a run request object")
  }
  let allowed = CreateRunRequest::fields()
  guard fields.keys().all(k => allowed.contains(k)) else {
    raise InvalidDispatch("unknown run request field")
  }
  guard fields.get("branch") is Some(String(branch)) else {
    raise InvalidDispatch("branch must be a string")
  }
  guard fields.get("workflow") is Some(String(workflow)) else {
    raise InvalidDispatch("workflow must be a string")
  }
  {
    branch,
    workflow,
    inputs: fields.get("inputs").map(DispatchInputs::decode),
    jobs: fields.get("jobs").map(SelectedJobs::decode),
    runner_group: fields
    .get("runner_group")
    .map(v => {
      guard v is String(group) else {
        raise InvalidDispatch("runner_group must be a string")
      }
      group
    }),
  }
}

///|
pub impl ToJson for CreateRunRequest with fn to_json(self) {
  let fields : Map[String, Json] = {
    "branch": Json(self.branch),
    "workflow": Json(self.workflow),
  }
  if self.inputs is Some(v) {
    fields["inputs"] = ToJson::to_json(v)
  }
  if self.jobs is Some(v) {
    fields["jobs"] = ToJson::to_json(v)
  }
  if self.runner_group is Some(v) {
    fields["runner_group"] = Json(v)
  }
  Json(fields)
}

///|
pub impl @json.FromJson for CreateRunRequest with fn from_json(value, path) {
  CreateRunRequest::decode(value) catch {
    InvalidDispatch(message) => raise path.error(message)
  }
}
