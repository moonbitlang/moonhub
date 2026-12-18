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
  inputs : Map[String, String]
}
