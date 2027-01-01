///|
#derive(Eq, ToJson, FromJson)
pub(all) struct MergeQueuePolicy {
  merge_method : String
  build_concurrency : Count
  timeout_minutes : Count
  minimum_batch : Count
  maximum_batch : Count
  batch_wait_minutes : Count
  only_passing : Bool
  queue_mode : String?
}

///|
#derive(Eq, Debug)
pub(all) enum RequiredCheck {
  Workflow(String)
  Job(String, String)
  Check(String, String)
  Status(String, String)
}

///|
pub impl ToJson for RequiredCheck with fn to_json(self) {
  match self {
    Workflow(path) => { "kind": "workflow", "workflow": path }
    Job(path, name) => { "kind": "job", "workflow": path, "name": name }
    Check(path, name) => { "kind": "check", "workflow": path, "name": name }
    Status(app, name) => { "kind": "status", "app": app, "name": name }
  }
}

///|
pub impl @json.FromJson for RequiredCheck with fn from_json(json, path) {
  guard json is Object(obj) else {
    raise @json.JsonDecodeError((path, "invalid selector"))
  }
  if obj.get("kind") is Some(String("status")) {
    guard obj.get("workflow") is None &&
      obj.get("app") is Some(String(app)) &&
      !app.contains("::") &&
      obj.get("name") is Some(String(name)) &&
      !name.contains("::") else {
      raise @json.JsonDecodeError((path, "invalid status selector"))
    }
    return Status(app, name)
  }
  guard obj.get("app") is None &&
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
  dismiss_stale_approvals : Bool
  require_last_push_approval : Bool
  preserve_approvals_on_equivalent_rebase : Bool?
  check_policy : String
  required_checks : Array[RequiredCheck]
  merge_queue : Nullable[MergeQueuePolicy]
}

///|
#derive(ToJson, FromJson)
pub(all) struct QueueItem {
  id : ResourceId
  number : ResourceNumber
  title : String
  state : QueueState
  candidate_sha : String
  run_numbers : Array[RunNumber]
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
    Status(app, name) => "app::" + app + "::" + name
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
  queue_mode : String?
}

///|
#derive(ToJson, FromJson)
pub(all) struct SetBranchProtection {
  required_approvals : Count
  allow_self_approval : Bool
  dismiss_stale_approvals : Bool?
  require_last_push_approval : Bool?
  preserve_approvals_on_equivalent_rebase : Bool?
  check_policy : String?
  required_checks : Array[RequiredCheck]
  merge_queue : Nullable[MergeQueueOptions]?
}

///|
pub impl WriteRequest for SetBranchProtection with fn fields() {
  [
    "required_approvals", "allow_self_approval", "required_checks", "check_policy",
    "dismiss_stale_approvals", "require_last_push_approval", "preserve_approvals_on_equivalent_rebase",
    "merge_queue",
  ]
}

///|
fn MergeQueueOptions::fields() -> Array[String] {
  [
    "merge_method", "build_concurrency", "timeout_minutes", "minimum_batch", "maximum_batch",
    "batch_wait_minutes", "only_passing", "queue_mode",
  ]
}

///|
pub impl WriteRequest for SetBranchProtection with fn valid_nested(fields) {
  for
    key in [
      "dismiss_stale_approvals", "require_last_push_approval", "preserve_approvals_on_equivalent_rebase",
    ] {
    if fields.get(key) is Some(value) && !(value is (True | False)) {
      return false
    }
  }
  if fields.get("check_policy") is Some(value) &&
    !(value is String("candidate" | "strict" | "loose")) {
    return false
  }
  if fields.get("merge_queue") is Some(Object(queue)) {
    let allowed = MergeQueueOptions::fields()
    guard queue.keys().all(key => allowed.contains(key)) else { return false }
  }
  if fields.get("required_checks") is Some(Array(checks)) {
    for check in checks {
      guard check is Object(obj) &&
        obj.keys().all(key => ["workflow", "name", "kind", "app"].contains(key)) else {
        return false
      }
    }
  }
  true
}

///|
#derive(Eq, Debug)
pub(all) enum QueueState {
  Queued
  Pending
  Checking
}

///|
pub fn QueueState::to_string(self : QueueState) -> String {
  match self {
    Queued => "queued"
    Pending => "pending"
    Checking => "checking"
  }
}

///|
pub fn QueueState::parse(value : String) -> QueueState raise Failure {
  match value {
    "queued" => Queued
    "pending" => Pending
    "checking" => Checking
    _ => raise Failure::Failure("invalid queue state")
  }
}

///|
pub impl ToJson for QueueState with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub impl @json.FromJson for QueueState with fn from_json(json, path) {
  QueueState::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid queue state")
  }
}

///|
pub fn RequiredCheck::parts(self : RequiredCheck) -> (String, String, String) {
  match self {
    Workflow(path) => (path, "", "")
    Job(path, name) => (path, "job", name)
    Check(path, name) => (path, "check", name)
    Status(app, name) => (app, "status", name)
  }
}

///|
pub fn MergeQueuePolicy::default() -> MergeQueuePolicy {
  {
    merge_method: "merge",
    build_concurrency: Count(5L),
    timeout_minutes: Count(60L),
    minimum_batch: Count(1L),
    maximum_batch: Count(1L),
    batch_wait_minutes: Count(5L),
    only_passing: true,
    queue_mode: None,
  }
}

///|
pub fn MergeQueuePolicy::effective_queue_mode(
  self : MergeQueuePolicy,
) -> String {
  self.queue_mode.unwrap_or("speculative")
}

///|
pub fn MergeQueuePolicy::valid(self : MergeQueuePolicy) -> Bool {
  self.build_concurrency.0 >= 1L &&
  self.build_concurrency.0 <= 100L &&
  self.timeout_minutes.0 >= 1L &&
  self.timeout_minutes.0 <= 1440L &&
  self.minimum_batch.0 >= 1L &&
  self.minimum_batch.0 <= self.maximum_batch.0 &&
  self.maximum_batch.0 <= 100L &&
  self.batch_wait_minutes.0 >= 1L &&
  self.batch_wait_minutes.0 <= 1440L &&
  ["merge", "squash", "rebase"].contains(self.merge_method) &&
  ["speculative", "batched"].contains(self.effective_queue_mode())
}

///|
pub fn MergeQueueOptions::policy(self : MergeQueueOptions) -> MergeQueuePolicy {
  let defaults = MergeQueuePolicy::default()
  {
    merge_method: self.merge_method.unwrap_or(defaults.merge_method),
    only_passing: self.only_passing.unwrap_or(defaults.only_passing),
    build_concurrency: self.build_concurrency
    .map(n => Count(n.0))
    .unwrap_or(defaults.build_concurrency),
    timeout_minutes: self.timeout_minutes
    .map(n => Count(n.0))
    .unwrap_or(defaults.timeout_minutes),
    minimum_batch: self.minimum_batch
    .map(n => Count(n.0))
    .unwrap_or(defaults.minimum_batch),
    maximum_batch: self.maximum_batch
    .map(n => Count(n.0))
    .unwrap_or(defaults.maximum_batch),
    batch_wait_minutes: self.batch_wait_minutes
    .map(n => Count(n.0))
    .unwrap_or(defaults.batch_wait_minutes),
    queue_mode: self.queue_mode,
  }
}
