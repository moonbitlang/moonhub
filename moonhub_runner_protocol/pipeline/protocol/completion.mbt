///|
/// The runner's final stdout message. Early runners omitted the step list.
#derive(Debug, ToJson)
pub(all) struct RunnerCompletion {
  conclusion : String
  reported : Bool
  steps : Array[StepState]
}

///|
pub impl @json.FromJson for RunnerCompletion with fn from_json(json, path) {
  guard json is Object(fields) else {
    raise @json.JsonDecodeError((path, "invalid runner completion"))
  }
  {
    conclusion: @json.from_json(
      fields.get("conclusion").unwrap_or(Json::null()),
      path=path.add_key("conclusion"),
    ),
    reported: @json.from_json(
      fields.get("reported").unwrap_or(Json::null()),
      path=path.add_key("reported"),
    ),
    steps: @json.from_json(
      fields.get("steps").unwrap_or(Json::array([])),
      path=path.add_key("steps"),
    ),
  }
}
// Preserve the public methods previously promoted implicitly from traits.

///|
pub extend RunnerCompletion with @debug.Debug::{to_repr}

///|
pub extend RunnerCompletion with ToJson::{to_json}
