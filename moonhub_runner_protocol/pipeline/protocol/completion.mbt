///|
/// The runner's final stdout message.
#derive(Debug, ToJson, FromJson)
pub(all) struct RunnerCompletion {
  conclusion : String
  reported : Bool
  steps : Array[StepState]
  diagnostics : Array[Diagnostic]?
}

// Preserve the public methods previously promoted implicitly from traits.

///|
pub extend RunnerCompletion with @debug.Debug::{to_repr}

///|
pub extend RunnerCompletion with ToJson::{to_json}
