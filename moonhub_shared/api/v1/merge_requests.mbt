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
#derive(ToJson, FromJson)
pub(all) struct MergeRequestResponse {
  number : ResourceNumber
  title : String
  description : String
  author : UserSummary
  source : String
  target : String
  draft : Bool
  status : MergeRequestStatus
  version : RevisionVersion
  edit_version : EditVersion
  merged_sha : Nullable[CommitId]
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
  version : Version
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
}

///|
#derive(ToJson, FromJson)
pub(all) struct RequestReviewer {
  version : Version
  reviewer : ResourceId
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeRequestAction {
  version : Version
  edit_version : EditVersion?
}

///|
#derive(ToJson, FromJson)
pub(all) struct CreateMergeRequest {
  title : String
  description : String?
  source : String
  target : String
  draft : Bool?
  issue : ResourceNumber?
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeComment {
  version : Version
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
  version : Version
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
  ["version", "body"]
}

///|
pub impl WriteRequest for ReviewRequest with fn fields() {
  ["version", "decision", "body"]
}

///|
pub impl WriteRequest for RequestReviewer with fn fields() {
  ["version", "reviewer"]
}

///|
pub impl WriteRequest for MergeRequestEdit with fn fields() {
  ["edit_version", "title", "description", "target"]
}

///|
pub impl WriteRequest for ChangeComment with fn fields() {
  ["version", "comment"]
}

///|
pub impl WriteRequest for MergeRequestAction with fn fields() {
  ["version", "edit_version"]
}

///|
pub impl WriteRequest for DequeueMerge with fn fields() {
  ["queue_entry"]
}

///|
pub impl WriteRequest for ApproveChecks with fn fields() {
  ["version"]
}

///|
pub impl WriteRequest for CreateMergeRequest with fn fields() {
  ["title", "description", "source", "target", "draft", "issue"]
}
