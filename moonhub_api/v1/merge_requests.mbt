///|
#derive(Eq, Debug)
pub(all) enum MergeRequestStatus {
  Open
  Closed
  Merged
}

///|
pub impl ToJson for MergeRequestStatus with fn to_json(self) {
  match self {
    Open => Json::string("open")
    Closed => Json::string("closed")
    Merged => Json::string("merged")
  }
}

///|
pub fn MergeRequestStatus::parse(
  value : String,
) -> MergeRequestStatus raise Failure {
  match value {
    "open" => Open
    "closed" => Closed
    "merged" => Merged
    _ => raise Failure::Failure("invalid MergeRequestStatus")
  }
}

///|
pub impl @json.FromJson for MergeRequestStatus with fn from_json(json, path) {
  MergeRequestStatus::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid MergeRequestStatus")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum MergeJobStatus {
  Pending
  Running
  Succeeded
  Failed
}

///|
pub impl ToJson for MergeJobStatus with fn to_json(self) {
  match self {
    Pending => Json::string("pending")
    Running => Json::string("running")
    Succeeded => Json::string("succeeded")
    Failed => Json::string("failed")
  }
}

///|
pub fn MergeJobStatus::parse(value : String) -> MergeJobStatus raise Failure {
  match value {
    "pending" => Pending
    "running" => Running
    "succeeded" => Succeeded
    "failed" => Failed
    _ => raise Failure::Failure("invalid MergeJobStatus")
  }
}

///|
pub impl @json.FromJson for MergeJobStatus with fn from_json(json, path) {
  MergeJobStatus::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid MergeJobStatus")
  }
}

///|
#derive(ToJson(fields(reference(rename="ref"))), FromJson(fields(reference(rename="ref"))))
pub(all) struct MergeBranch {
  reference : String
  sha : Nullable[CommitId]
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeRequestResponse {
  number : ResourceNumber
  title : String
  description : String
  author : UserSummary
  // Older servers omit this field. Current servers always send an object or null.
  assignee : Nullable[UserSummary]?
  head : MergeBranch
  base : MergeBranch
  merge_base_sha : Nullable[CommitId]
  comparison_state : String
  check_generation : Version
  draft : Bool
  status : MergeRequestStatus
  edit_version : EditVersion
  merged_sha : Nullable[CommitId]
  // Older servers omit this field. Current servers always send an object or null.
  merged_by : Nullable[UserSummary]?
  merge_status : Nullable[MergeJobStatus]
  merge_error : Nullable[String]
  linked_issue_number : Nullable[ResourceNumber]
  closing_issue_numbers : Array[ResourceNumber]
}

///|
#derive(Eq, Debug)
pub(all) enum ReviewDecision {
  Approved
  Withdrawn
  ChangesRequested
  Comment
}

///|
pub impl ToJson for ReviewDecision with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub fn ReviewDecision::parse(value : String) -> ReviewDecision raise Failure {
  match value {
    "approved" => Approved
    "withdrawn" => Withdrawn
    "changes_requested" => ChangesRequested
    "comment" => Comment
    _ => raise Failure::Failure("invalid ReviewDecision")
  }
}

///|
pub impl @json.FromJson for ReviewDecision with fn from_json(json, path) {
  ReviewDecision::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid ReviewDecision")
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct ReviewRequest {
  commit_id : CommitId
  merge_base_sha : CommitId
  target : String
  check_generation : Version
  decision : ReviewDecision
  body : String?
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeRequestEdit {
  edit_version : EditVersion
  title : String?
  description : String?
  target : String?
  assignee : Nullable[UserId]?
}

///|
#derive(ToJson, FromJson)
pub(all) struct RequestReviewer {
  reviewer : UserId
}

///|
#derive(ToJson, FromJson)
pub(all) struct RequestReviewInput {
  reviewer : UserId?
  team_slug : String?
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeRequestAction {
  sha : CommitId
  target : String
  merge_base_sha : CommitId
  check_generation : Version
  edit_version : EditVersion
}

///|
#derive(ToJson, FromJson)
pub(all) struct CreateMergeRequest {
  title : String
  description : String?
  source : String
  target : String
  draft : Bool?
  issue : IssueNumber?
  assignee : Nullable[UserId]?
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeComment {
  body : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct ChangeComment {
  version : Version
  comment : ResourceId
}

///|
#derive(ToJson, FromJson)
pub(all) struct ApproveChecks {
  sha : CommitId
  target : String
  check_generation : Version
}

///|
pub impl WriteRequest for ApproveChecks with fn fields() {
  ["sha", "target", "check_generation"]
}

///|
#derive(ToJson, FromJson)
pub(all) struct DequeueMerge {
  queue_entry : ResourceId
}

///|
pub fn ReviewDecision::to_string(self : ReviewDecision) -> String {
  match self {
    Approved => "approved"
    Withdrawn => "withdrawn"
    ChangesRequested => "changes_requested"
    Comment => "comment"
  }
}

///|
pub impl WriteRequest for MergeComment with fn fields() {
  ["body"]
}

///|
pub impl WriteRequest for ReviewRequest with fn fields() {
  [
    "commit_id", "merge_base_sha", "target", "check_generation", "decision", "body",
  ]
}

///|
pub impl WriteRequest for RequestReviewer with fn fields() {
  ["reviewer"]
}

///|
pub impl WriteRequest for RequestReviewInput with fn fields() {
  ["reviewer", "team_slug"]
}

///|
pub impl WriteRequest for MergeRequestEdit with fn fields() {
  ["edit_version", "title", "description", "target", "assignee"]
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeStackItemResponse {
  number : ResourceNumber
  title : String
  source_branch : String
  target_branch : String
  draft : Bool
  current : Bool
  depth : Int32
  approvals : Count
  requested_changes : Count
  checks : String
  in_queue : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeStackResponse {
  base_branch : String
  current_index : Int32
  has_cycle : Bool
  has_fork : Bool
  truncated : Bool
  items : Array[MergeStackItemResponse]
}

///|
#derive(ToJson, FromJson)
pub(all) struct EnqueueStackLayer {
  number : ResourceNumber
  sha : CommitId
  target : String
  merge_base_sha : CommitId
  check_generation : Version
  edit_version : EditVersion
}

///|
#derive(ToJson, FromJson)
pub(all) struct EnqueueMergeStack {
  layers : Array[EnqueueStackLayer]
  jump_queue : Bool?
}

///|
pub impl WriteRequest for EnqueueMergeStack with fn fields() {
  ["layers", "jump_queue"]
}

///|
pub impl WriteRequest for ChangeComment with fn fields() {
  ["version", "comment"]
}

///|
pub impl WriteRequest for MergeRequestAction with fn fields() {
  ["sha", "target", "merge_base_sha", "check_generation", "edit_version"]
}

///|
pub impl WriteRequest for DequeueMerge with fn fields() {
  ["queue_entry"]
}

///|
pub impl WriteRequest for CreateMergeRequest with fn fields() {
  ["title", "description", "source", "target", "draft", "issue", "assignee"]
}
