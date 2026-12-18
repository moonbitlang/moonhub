///|
#derive(Debug, ToJson, FromJson)
pub(all) struct JobNeed {
  result : String
  outputs : Map[String, String]
}

///|
#derive(Debug, Default, ToJson(fields(job_index(rename="job-index"), job_total(rename="job-total"), fail_fast(rename="fail-fast"), max_parallel(rename="max-parallel"))), FromJson(fields(job_index(rename="job-index"), job_total(rename="job-total"), fail_fast(rename="fail-fast"), max_parallel(rename="max-parallel"))))
pub(all) struct MatrixStrategy {
  job_index : Int32?
  job_total : Int32?
  fail_fast : Bool?
  max_parallel : Int32?
}

///|
pub fn MatrixStrategy::is_empty(self : MatrixStrategy) -> Bool {
  self.job_index is None &&
  self.job_total is None &&
  self.fail_fast is None &&
  self.max_parallel is None
}

///|
/// Older runners may omit every known field. Preserve additional string keys
/// when forwarding context to actions.
#derive(Debug, Default)
pub(all) struct ExecutionContext {
  reference : String?
  workflow : String?
  run_number : String?
  actor : String?
  dispatch_context : String?
  variables_context : String?
  run_id : String?
  run_attempt : String?
  dependency_access : String?
  container_plan : @actions.ContainerPlan?
  event_name : String?
  head_ref : String?
  base_ref : String?
  extensions : Map[String, String]
}

///|
pub impl ToJson for ExecutionContext with fn to_json(self) {
  let fields = self.extensions.copy()
  if self.reference is Some(value) {
    fields["ref"] = value
  }
  if self.workflow is Some(value) {
    fields["workflow"] = value
  }
  if self.run_number is Some(value) {
    fields["run_number"] = value
  }
  if self.actor is Some(value) {
    fields["actor"] = value
  }
  if self.dispatch_context is Some(value) {
    fields["dispatch_context"] = value
  }
  if self.variables_context is Some(value) {
    fields["variables_context"] = value
  }
  if self.run_id is Some(value) {
    fields["run_id"] = value
  }
  if self.run_attempt is Some(value) {
    fields["run_attempt"] = value
  }
  if self.dependency_access is Some(value) {
    fields["dependency_access"] = value
  }
  if self.container_plan is Some(value) {
    fields["container_plan"] = ToJson::to_json(value).stringify()
  }
  if self.event_name is Some(value) {
    fields["event_name"] = value
  }
  if self.head_ref is Some(value) {
    fields["head_ref"] = value
  }
  if self.base_ref is Some(value) {
    fields["base_ref"] = value
  }
  ToJson::to_json(fields)
}

///|
pub impl @json.FromJson for ExecutionContext with fn from_json(json, path) {
  let fields : Map[String, String] = @json.from_json(json, path~)
  let container_plan = match fields.remove_and_get("container_plan") {
    None => None
    Some(encoded) => {
      let path = path.add_key("container_plan")
      guard @utf8.encode(encoded).length() <= 65536 else {
        raise @json.JsonDecodeError((path, "container plan exceeds 64 KiB"))
      }
      let plan = @json.parse(encoded) catch {
        _ => raise @json.JsonDecodeError((path, "invalid container plan"))
      }
      Some(@json.from_json(plan, path~))
    }
  }
  {
    reference: fields.remove_and_get("ref"),
    workflow: fields.remove_and_get("workflow"),
    run_number: fields.remove_and_get("run_number"),
    actor: fields.remove_and_get("actor"),
    dispatch_context: fields.remove_and_get("dispatch_context"),
    variables_context: fields.remove_and_get("variables_context"),
    run_id: fields.remove_and_get("run_id"),
    run_attempt: fields.remove_and_get("run_attempt"),
    dependency_access: fields.remove_and_get("dependency_access"),
    container_plan,
    event_name: fields.remove_and_get("event_name"),
    head_ref: fields.remove_and_get("head_ref"),
    base_ref: fields.remove_and_get("base_ref"),
    extensions: fields,
  }
}
