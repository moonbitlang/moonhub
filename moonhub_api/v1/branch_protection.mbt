///|
#derive(ToJson, FromJson)
pub(all) struct MergeQueuePolicy {
  merge_method : String
  build_concurrency : Count
  timeout_minutes : Count
  minimum_batch : Count
  maximum_batch : Count
  batch_wait_minutes : Count
  only_passing : Bool
}

///|
#derive(Eq, Debug)
pub(all) enum RequiredCheck {
  Workflow(String)
  Job(String, String)
  Check(String, String)
}

///|
pub impl ToJson for RequiredCheck with fn to_json(self) {
  match self {
    Workflow(path) => { "kind": "workflow", "workflow": path }
    Job(path, name) => { "kind": "job", "workflow": path, "name": name }
    Check(path, name) => { "kind": "check", "workflow": path, "name": name }
  }
}

///|
pub impl @json.FromJson for RequiredCheck with fn from_json(json, path) {
  guard json is Object(obj) &&
    obj.get("workflow") is Some(String(workflow)) &&
    !workflow.contains("::") else {
    raise @json.JsonDecodeError((path, "invalid workflow"))
  }
  match (obj.get("kind"), obj.get("name")) {
    (Some(String("workflow")), None) => Workflow(workflow)
    (Some(String("job")), Some(String(name))) if !name.contains("::") =>
      Job(workflow, name)
    (Some(String("check")), Some(String(name))) if !name.contains("::") =>
      Check(workflow, name)
    _ => raise @json.JsonDecodeError((path, "invalid selector"))
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct BranchProtection {
  branch : String
  required_approvals : Count
  allow_self_approval : Bool
  required_checks : Array[RequiredCheck]
  merge_queue : Nullable[MergeQueuePolicy]
}

///|
#derive(ToJson, FromJson)
pub(all) struct QueueItem {
  id : ResourceId
  number : ResourceNumber
  title : String
  state : String
  candidate_sha : String
  run_numbers : Array[ResourceNumber]
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeQueue {
  branch : String
  items : Array[QueueItem]
}

///|
pub fn RequiredCheck::selector(self : RequiredCheck) -> String {
  match self {
    Workflow(path) => path
    Job(path, name) => path + "::job::" + name
    Check(path, name) => path + "::check::" + name
  }
}

///|
pub struct QueueNumber(Int64)

///|
pub impl ToJson for QueueNumber with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub impl @json.FromJson for QueueNumber with fn from_json(json, path) {
  match json {
    Number(n, ..) if n >= 1.0 &&
      n <= 9007199254740991.0 &&
      n.to_int64().to_double() == n => QueueNumber(n.to_int64())
    _ => QueueNumber((@json.FromJson::from_json(json, path) : ResourceId).0)
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeQueueOptions {
  merge_method : String?
  build_concurrency : QueueNumber?
  timeout_minutes : QueueNumber?
  minimum_batch : QueueNumber?
  maximum_batch : QueueNumber?
  batch_wait_minutes : QueueNumber?
  only_passing : Bool?
}

///|
#derive(ToJson, FromJson)
pub(all) struct SetBranchProtection {
  required_approvals : Count
  allow_self_approval : Bool
  required_checks : Array[RequiredCheck]
  merge_queue : Nullable[MergeQueueOptions]?
}

///|
pub impl WriteRequest for SetBranchProtection with fn fields() {
  [
    "required_approvals", "allow_self_approval", "required_checks", "merge_queue",
  ]
}

///|
fn MergeQueueOptions::fields() -> Array[String] {
  [
    "merge_method", "build_concurrency", "timeout_minutes", "minimum_batch", "maximum_batch",
    "batch_wait_minutes", "only_passing",
  ]
}

///|
pub impl WriteRequest for SetBranchProtection with fn valid_nested(fields) {
  if fields.get("merge_queue") is Some(Object(queue)) {
    let allowed = MergeQueueOptions::fields()
    guard queue.keys().all(key => allowed.contains(key)) else { return false }
  }
  if fields.get("required_checks") is Some(Array(checks)) {
    for check in checks {
      guard check is Object(obj) &&
        obj.keys().all(key => ["workflow", "name", "kind"].contains(key)) else {
        return false
      }
    }
  }
  true
}
