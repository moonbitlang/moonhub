///|
/// Known fields emitted by the scheduler. JobPlan retains the extensible string
/// dictionary to round-trip older assignments and provider-specific additions.
#derive(ToJson(fields(reference(rename="ref"))), FromJson(fields(reference(rename="ref"))))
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
  container_plan : String?
  event_name : String?
  head_ref : String?
  base_ref : String?
}

///|
/// Older versions may lack even the workflow name and ref. Unknown keys stay
/// on JobPlan.context so forwarding to an action preserves extensions.
pub fn JobPlan::execution_context(self : JobPlan) -> ExecutionContext {
  @json.from_json(ToJson::to_json(self.context)) catch {
    _ => abort("string context must decode")
  }
}
