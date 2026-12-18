///|
#derive(Debug, ToJson, FromJson)
pub(all) enum StepKind {
  Run(ScriptStep)
  Checkout
  SetupMoonBit(MoonBitVersion)
  Action(ActionStep)
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct ScriptStep {
  run : String
  shell : String
  working_directory : String
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct ActionStep {
  reference : @actions.ActionReference
  inputs : Map[String, StepValue]
}

///|
#derive(Eq, Debug, ToJson, FromJson)
pub(all) enum StepValue {
  Literal(String)
  Template(String)
  Secret(String)
}

///|
#derive(Eq, Debug, ToJson, FromJson)
pub(all) enum EnvBinding {
  Inherited(StepValue)
  Override(StepValue)
}

///|
pub fn EnvBinding::value(self : EnvBinding) -> StepValue {
  match self {
    Inherited(value) | Override(value) => value
  }
}

///|
#derive(Debug, Default, ToJson, FromJson)
pub(all) struct StepSettings {
  bindings : Map[String, EnvBinding]
  condition : String?
  continue_on_error : String?
}

///|
pub fn StepSettings::literals(self : StepSettings) -> Map[String, String] {
  let result = Map([])
  for key, binding in self.bindings {
    if binding.value() is Literal(text) {
      result[key] = text
    }
  }
  result
}

///|
pub fn StepSettings::overrides(self : StepSettings) -> Array[String] {
  let names = []
  for name, binding in self.bindings {
    if binding is Override(_) {
      names.push(name)
    }
  }
  names
}

///|
/// Flatten expressions only when preparing the Node runtime input.
pub fn StepSettings::templates(self : StepSettings) -> Map[String, String] {
  let result = Map([])
  for key, binding in self.bindings {
    if binding.value() is Template(text) {
      result["env:" + key] = text
    }
  }
  if self.condition is Some(text) {
    result["if"] = text
  }
  if self.continue_on_error is Some(text) {
    result["continue-on-error"] = text
  }
  result
}

///|
/// Secret action inputs use the exact environment names expected by Node.
pub fn StepKind::secret_bindings(
  self : StepKind,
  settings : StepSettings,
) -> Map[String, String] {
  let result = Map([])
  for key, binding in settings.bindings {
    if binding.value() is Secret(name) {
      result[key] = name
    }
  }
  guard self is Action(action) else { return result }
  for key, value in action.inputs {
    if value is Secret(name) {
      result[@actions.input_env(key)] = name
    }
  }
  result
}
