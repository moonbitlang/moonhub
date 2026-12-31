///|
/// The reviewer's original comparison, including the generation that changes
/// even when a branch or the MR state makes a round trip.
pub(all) struct ObservedReviewRange {
  head_sha : String
  target : String
  merge_base_sha : String
  check_generation : Int64
}

///|
/// A retarget must pin the original target tip even on the default comparison.
pub(all) struct ObservedRetarget {
  range : ObservedReviewRange
  target_sha : String
}

///|
pub(all) struct ObservedMerge {
  range : ObservedReviewRange
  edit_version : @ids.MergeEditVersion
}

///|
pub(all) enum ObservationField {
  Head
  Target
  Base
  Generation
  EditVersion
  Comparison
}

///|
pub(all) suberror ObservationConflict {
  ObservationConflict(field~ : ObservationField, message~ : String)
}

///|
// Keep the conflict order identical before Git inspection and under the row lock.
// Only explicitly selected comparisons pin the target tip across requests.
fn ObservedReviewRange::validate(
  self : ObservedReviewRange,
  mr : MergeRequest,
  edit_version? : @ids.MergeEditVersion,
  target_sha? : String,
) -> Unit raise {
  guard @gitops.valid_commit_sha(self.head_sha) &&
    @gitops.valid_commit_sha(self.merge_base_sha) &&
    !self.target.trim().is_empty() &&
    self.check_generation > 0L &&
    (
      target_sha is None ||
      (target_sha is Some(sha) && @gitops.valid_commit_sha(sha))
    ) else {
    raise @domain.BadRequest(message="Invalid review comparison coordinates.")
  }
  guard mr.head_sha == Some(self.head_sha) else {
    raise ObservationConflict(
      field=Head,
      message="The pull request head changed. Review the new head before retrying.",
    )
  }
  guard mr.target == self.target else {
    raise ObservationConflict(
      field=Target,
      message="The pull request target changed. Confirm the target before retrying.",
    )
  }
  guard mr.merge_base_sha == Some(self.merge_base_sha) else {
    raise ObservationConflict(
      field=Base,
      message="The reviewed comparison changed. Review the new range before retrying.",
    )
  }
  guard mr.check_generation == self.check_generation else {
    raise ObservationConflict(
      field=Generation,
      message="The check generation changed. Review the current pull request before retrying.",
    )
  }
  if edit_version is Some(expected) && mr.edit_version != expected {
    raise ObservationConflict(
      field=EditVersion,
      message="Merge request metadata changed. Reload closing_issue_numbers and edit_version before merging.",
    )
  }
  guard merge_comparison_status(mr) == "current" &&
    mr.target_sha is Some(_) &&
    (target_sha is None || target_sha == mr.target_sha) else {
    raise ObservationConflict(
      field=Comparison,
      message="The comparison is no longer current. Refresh before retrying.",
    )
  }
}

///|
async fn verify_observed_refs(
  pool : @database.Database,
  git_dir : String,
  mr : MergeRequest,
) -> Unit {
  require_current_merge_comparison(pool, git_dir, mr) catch {
    @domain.StaleVersion(message~) | @domain.BadRequest(message~) =>
      raise ObservationConflict(field=Comparison, message~)
    err => raise err
  }
}
