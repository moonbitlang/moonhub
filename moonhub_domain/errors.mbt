///|
pub(all) suberror AppError {
  BadRequest(message~ : String)
  StaleVersion(message~ : String)
  Unauthorized(message~ : String)
  Forbidden(message~ : String)
  NotFound(message~ : String)
  ServiceUnavailable(message~ : String)
}

///|
pub let internal_error_message : String = "Something went wrong. Please try again later."

///|
pub let email_delivery_error_message : String = "Email delivery failed. Please contact a site administrator or try resending later."

///|
pub let repository_error_message : String = "Repository operation failed. Please retry or contact a site administrator."

///|
pub let merge_error_message : String = "Merge operation failed. Please reload and retry or contact a site administrator."

///|
// Persisted diagnostics may predate error sanitization. Only known, actionable
// merge blockers can be shown; arbitrary stored text remains private.
pub fn public_merge_block_reason(reason : String) -> String {
  match reason {
    ""
    | "source commits are already included in the target branch"
    | "branches have conflicts; resolve them locally and push the source branch"
    | "repository is busy; retry after the current push or merge"
    | "Git output is too large; narrow the change or inspect it locally"
    | "Git operation timed out; try again or inspect the branches locally" =>
      reason
    _ => merge_error_message
  }
}

///|
pub fn public_merge_job_error(error : String) -> String {
  match error {
    ""
    | "branches changed; reload and review the new version"
    | "merge request version changed"
    | "merge result changed; refresh the comparison before merging"
    | "merge permission was revoked"
    | "the merging user is no longer active"
    | "source commits are already included in the target branch"
    | "branches have conflicts; resolve them locally and push the source branch"
    | "Removed from the merge queue."
    | "The merge queue was disabled for this branch."
    | "The queue target branch is missing."
    | "Update the source branch with the latest target and enqueue the pull request again."
    | "The queued source branch changed. Review it and enqueue it again."
    | "The queued pull request changed. Review it and enqueue it again."
    | "The queued pull request no longer meets the review requirements."
    | "Approval to run workflows for the queued source is no longer valid."
    | "Merge group required checks timed out."
    | "Merge queue rebase requires 1 to 100 commits."
    | "Could not replay a commit without conflicts."
    | "Rebase would produce a different tree from the merge." => error
    _ if error.has_prefix("Required merge_group workflow did not run: ") =>
      "A required workflow did not run for the merge group."
    _ if error.has_prefix("Required merge group check did not pass: ") ||
      error.has_prefix("Required result has not passed: ") =>
      "A required check failed on the merge group."
    _ if error.has_prefix("Required result is missing: ") ||
      error.has_prefix("Required result is ambiguous: ") =>
      "The merge group did not produce a unique required result."
    _ => merge_error_message
  }
}
