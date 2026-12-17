///|
#derive(Eq, Debug)
pub(all) enum RunConclusion {
  Success
  Failure
  Cancelled
  TimedOut
  Lost
}

///|
pub fn RunConclusion::to_string(self : RunConclusion) -> String {
  match self {
    Success => "success"
    Failure => "failure"
    Cancelled => "cancelled"
    TimedOut => "timed_out"
    Lost => "lost"
  }
}

///|
pub impl ToJson for RunConclusion with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub fn RunConclusion::parse(value : String) -> RunConclusion raise Failure {
  match value {
    "success" => Success
    "failure" => Failure
    "cancelled" => Cancelled
    "timed_out" => TimedOut
    "lost" => Lost
    _ => raise Failure::Failure("invalid RunConclusion")
  }
}

///|
pub impl @json.FromJson for RunConclusion with fn from_json(json, path) {
  RunConclusion::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid RunConclusion")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum RunState {
  Queued
  Running
  Completed(RunConclusion)
}

///|
pub impl @json.FromJson for RunState with fn from_json(json, path) {
  match json {
    { "status": String("queued"), "conclusion": Null, .. } => Queued
    { "status": String("running"), "conclusion": Null, .. } => Running
    { "status": String("completed"), "conclusion": c, .. } =>
      Completed(@json.FromJson::from_json(c, path))
    _ => raise @json.JsonDecodeError((path, "invalid run state"))
  }
}

///|
pub fn RunState::write(self : RunState, fields : Map[String, Json]) -> Unit {
  fields["status"] = Json::string(
    match self {
      Queued => "queued"
      Running => "running"
      Completed(_) => "completed"
    },
  )
  fields["conclusion"] = match self {
    Completed(c) => ToJson::to_json(c)
    _ => Json::null()
  }
}

///|
pub impl ToJson for RunState with fn to_json(self) {
  let fields = Map([])
  self.write(fields)
  Json::object(fields)
}

///|
#derive(Eq, Debug)
pub(all) enum JobConclusion {
  Success
  Failure
  Cancelled
  TimedOut
  Lost
  Skipped
}

///|
pub fn JobConclusion::to_string(self : JobConclusion) -> String {
  match self {
    Success => "success"
    Failure => "failure"
    Cancelled => "cancelled"
    TimedOut => "timed_out"
    Lost => "lost"
    Skipped => "skipped"
  }
}

///|
pub impl ToJson for JobConclusion with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub fn JobConclusion::parse(value : String) -> JobConclusion raise Failure {
  match value {
    "success" => Success
    "failure" => Failure
    "cancelled" => Cancelled
    "timed_out" => TimedOut
    "lost" => Lost
    "skipped" => Skipped
    _ => raise Failure::Failure("invalid JobConclusion")
  }
}

///|
pub impl @json.FromJson for JobConclusion with fn from_json(json, path) {
  JobConclusion::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid JobConclusion")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum JobStatus {
  Waiting
  Queued
  Leased
  Running
  Completed
}

///|
pub fn JobStatus::to_string(self : JobStatus) -> String {
  match self {
    Waiting => "waiting"
    Queued => "queued"
    Leased => "leased"
    Running => "running"
    Completed => "completed"
  }
}

///|
pub impl ToJson for JobStatus with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub fn JobStatus::parse(value : String) -> JobStatus raise Failure {
  match value {
    "waiting" => Waiting
    "queued" => Queued
    "leased" => Leased
    "running" => Running
    "completed" => Completed
    _ => raise Failure::Failure("invalid JobStatus")
  }
}

///|
pub impl @json.FromJson for JobStatus with fn from_json(json, path) {
  JobStatus::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid JobStatus")
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct JobResponse {
  key : String
  status : JobStatus
  conclusion : Nullable[JobConclusion]
  actual_conclusion : Nullable[JobConclusion]
  attempt_id : Nullable[ResourceId]
  reused_from : Nullable[ResourceNumber]
}

///|
#derive(ToJson, FromJson)
pub(all) struct RunIdentity {
  number : ResourceNumber
  run_id : ResourceId
  run_attempt : Count
  workflow : String
  name : String
  branch : String
  commit_sha : CommitId
  created_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct LogPage {
  chunks : Array[LogChunk]
  next_cursor : Cursor
  has_more : Bool
  complete : Bool
}
