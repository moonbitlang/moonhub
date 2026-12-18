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
  inputs : Map[String, ActionInput]
}

///|
#derive(Eq, Debug, ToJson, FromJson)
pub(all) enum ActionInput {
  Literal(String)
  Template(String)
  Secret(String)
}

///|
/// Secret action inputs use the exact environment names expected by Node.
pub fn StepKind::secret_bindings(
  self : StepKind,
  env : Map[String, String],
) -> Map[String, String] {
  guard self is Action(action) else { return env }
  let result = env.copy()
  for key, value in action.inputs {
    if value is Secret(name) {
      result[@actions.input_env(key)] = name
    }
  }
  result
}
