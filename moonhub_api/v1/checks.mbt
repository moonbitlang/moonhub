///|
#derive(Eq, Debug)
pub(all) enum CheckStatus {
  AwaitingApproval
  Pending
  Queued
  Running
  Completed
  Error
}

///|
pub impl ToJson for CheckStatus with fn to_json(self) {
  match self {
    AwaitingApproval => Json::string("awaiting_approval")
    Pending => Json::string("pending")
    Queued => Json::string("queued")
    Running => Json::string("running")
    Completed => Json::string("completed")
    Error => Json::string("error")
  }
}

///|
pub fn CheckStatus::parse(value : String) -> CheckStatus raise Failure {
  match value {
    "awaiting_approval" => AwaitingApproval
    "pending" => Pending
    "queued" => Queued
    "running" => Running
    "completed" => Completed
    "error" => Error
    _ => raise Failure::Failure("invalid CheckStatus")
  }
}

///|
pub impl @json.FromJson for CheckStatus with fn from_json(json, path) {
  CheckStatus::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid CheckStatus")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum MergeReadiness {
  Ready
  Waiting(code~ : String, message~ : String)
  Blocked(code~ : String, message~ : String)
}

///|
pub impl @json.FromJson for MergeReadiness with fn from_json(json, path) {
  match json {
    { "status": String("ready"), .. } => Ready
    {
      "status": String("waiting"),
      "code": String(code),
      "message": String(message),
      ..
    } => Waiting(code~, message~)
    {
      "status": String("blocked"),
      "code": String(code),
      "message": String(message),
      ..
    } => Blocked(code~, message~)
    _ => raise @json.JsonDecodeError((path, "invalid merge readiness"))
  }
}

///|
pub impl ToJson for MergeReadiness with fn to_json(self) {
  match self {
    Ready => { "status": "ready" }
    Waiting(code~, message~) =>
      { "status": "waiting", "code": code, "message": message }
    Blocked(code~, message~) =>
      { "status": "blocked", "code": code, "message": message }
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeCheck {
  workflow : String
  candidate_sha : Nullable[CommitId]
  required : Bool
  status : CheckStatus
  conclusion : Nullable[JobConclusion]
  run_number : Nullable[RunNumber]
  error : Nullable[String]
}

///|

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct MergeDeploymentLink {
  environment : String
  url : String
  state : String
  job_id : ResourceId
  job_key : String
  run_number : RunNumber
  candidate_sha : CommitId
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeChecksResponse {
  head : MergeBranch
  base : MergeBranch
  candidate_sha : Nullable[CommitId]
  checks : Array[MergeCheck]
  merge_readiness : MergeReadiness
  annotations : Array[MergeCheckAnnotationItem]?
  deployments : Array[MergeDeploymentLink]?
}
