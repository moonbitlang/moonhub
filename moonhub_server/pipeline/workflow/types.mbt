// Workflow/job/step mapping is adapted from mizchi/actrun v0.30.1.
// See THIRD_PARTY.md for provenance and the changes to its contract.

///|
#derive(Debug)
pub suberror InvalidWorkflow {
  InvalidWorkflow(String)
}

///|
pub let max_source_bytes : Int32 = 65536

///|
pub let format_version : Int32 = 10

///|
#derive(Debug, ToJson, FromJson)
pub struct Workflow {
  run_name : String
  name : String
  concurrency : Concurrency?
  jobs : Array[Job]
}

///|
#derive(Debug, ToJson, FromJson)
pub struct Concurrency {
  group : String
  cancel_in_progress : String
  queue_max : Bool
}

///|
#derive(Debug, ToJson, FromJson)
pub struct DynamicMatrix {
  expression : String
  source : Json
  env : Map[String, String]
  shell : String?
  directory : String?
  permissions : @protocol.JobPermissions
}

///|
#derive(Debug, ToJson, FromJson)
pub struct ReusableCall {
  path : String
  source : String
  definition : Workflow
  inputs : Array[DispatchInput]
  supplied : Map[String, Json]
  outputs : Map[String, String]
}

///|
#derive(Debug, ToJson, FromJson)
pub struct Job {
  continue_on_error : String
  concurrency : Concurrency?
  dynamic_matrix : DynamicMatrix?
  reusable_call : ReusableCall?
  call_inputs : Map[String, Json]?
  context_prefix : String
  deployment_environment : String
  deployment_url : String
  reports : Bool
  containers : @actions.ContainerPlan?
  id : String
  name : String
  needs : Array[String]
  condition : String
  outputs : Map[String, String]
  runs_on : Array[String]
  runner_group : String
  permissions : @protocol.JobPermissions
  matrix : Map[String, Json]
  strategy : @protocol.MatrixStrategy
  matrix_group : String
  fail_fast : Bool
  max_parallel : Int32
  timeout_minutes : Int32
  steps : Array[Step]
}

///|
#derive(Debug, ToJson, FromJson)
pub struct Step {
  id : String
  name : String
  kind : @protocol.StepKind
  templates : Map[String, String]
  env : Map[String, String]
  env_overrides : Array[String]
  secret_env : Map[String, String]
  timeout_minutes : Int32?
}

///|
priv struct RunDefaults {
  shell : String?
  working_directory : String?
}

///|
pub fn Step::plan(self : Step) -> @protocol.StepPlan {
  {
    id: self.id,
    name: self.name,
    kind: self.kind,
    templates: self.templates,
    env: self.env,
    env_overrides: self.env_overrides,
    secret_env: self.secret_env,
    timeout_minutes: self.timeout_minutes.unwrap_or(0),
  }
}
