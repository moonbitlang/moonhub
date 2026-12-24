///|
fn validate_assignment(
  assignment : @protocol.Assignment,
  runner_os~ : String,
) -> Unit raise ProviderError {
  guard assignment.version == @protocol.assignment_version &&
    assignment.has_valid_numbers() &&
    assignment.state == "leased" &&
    @platform.job_os(assignment.job.runs_on) == runner_os &&
    assignment.job.timeout_minutes >= 1 &&
    assignment.job.timeout_minutes <= 360 &&
    assignment.job.steps.length() > 0 &&
    assignment.job.steps.length() <= 64 else {
    raise InvalidConfiguration("claim returned an invalid assignment")
  }
}

///|
// The worker may run an older image or a different guest build. Advertise
// only recognized features present on both sides of the execution boundary.
fn negotiated_capabilities(
  version : Int32,
  actual : Array[String],
  containers~ : Bool,
) -> Array[String] {
  if version != @protocol.assignment_version || !actual.contains("scripts") {
    return []
  }
  @protocol.capabilities(containers~).filter(c => actual.contains(c))
}
