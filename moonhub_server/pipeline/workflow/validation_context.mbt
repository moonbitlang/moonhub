///|
priv enum ExpressionScope {
  WorkflowPolicy
  JobInputs
  JobPolicy
  JobCondition
  JobOutput
  CallOutput
}

///|
/// Only expose roots supported by this evaluation phase. Validation never
/// needs actual values from secrets, user inputs or previous jobs.
fn validation_context(scope : ExpressionScope) -> Map[String, Json] {
  let roots = match scope {
    WorkflowPolicy => ["github", "inputs", "vars"]
    JobInputs => ["github", "inputs", "vars", "needs"]
    JobPolicy => ["github", "inputs", "vars", "needs", "matrix", "strategy"]
    JobCondition => ["github", "inputs", "vars", "needs", "__status"]
    JobOutput =>
      [
        "github", "inputs", "vars", "needs", "steps", "matrix", "strategy", "runner",
      ]
    CallOutput => ["github", "inputs", "jobs"]
  }
  Map(roots.map(name => (name, ({} : Json))))
}
