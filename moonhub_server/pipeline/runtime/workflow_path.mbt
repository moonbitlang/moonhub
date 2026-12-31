///|
pub fn validate_workflow_path(path : String) -> Unit raise {
  guard @domain.valid_workflow_path(path) else {
    raise @domain.BadRequest(
      message="workflow must be a YAML file directly under .github/workflows",
    )
  }
}
