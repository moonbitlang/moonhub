///|
#derive(Eq, Debug)
pub(all) enum IssueStatus {
  Open
  Closed
}

///|
pub impl ToJson for IssueStatus with fn to_json(self) {
  match self {
    Open => Json::string("open")
    Closed => Json::string("closed")
  }
}

///|
pub fn IssueStatus::parse(value : String) -> IssueStatus raise Failure {
  match value {
    "open" => Open
    "closed" => Closed
    _ => raise Failure::Failure("invalid IssueStatus")
  }
}

///|
pub impl @json.FromJson for IssueStatus with fn from_json(json, path) {
  IssueStatus::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid IssueStatus")
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct IssueResponse {
  number : IssueNumber
  title : String
  description : String
  status : IssueStatus
  author : UserSummary
  assignee : Nullable[UserSummary]
  edit_version : IssueEditVersion
  updated_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct IssueSummary {
  number : IssueNumber
  title : String
  status : IssueStatus
  author : UserSummary
  assignee : Nullable[UserSummary]
  edit_version : IssueEditVersion
  updated_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct CreateIssue {
  title : String
  description : String?
  assignee : Nullable[UserId]?
}

///|
#derive(ToJson, FromJson)
pub(all) struct EditIssue {
  edit_version : IssueEditVersion
  title : String?
  description : String?
  assignee : Nullable[UserId]?
}

///|
#derive(ToJson, FromJson)
pub(all) struct IssueComment {
  body : String
}

///|
pub impl WriteRequest for CreateIssue with fn fields() {
  ["title", "description", "assignee"]
}

///|
pub impl WriteRequest for EditIssue with fn fields() {
  ["edit_version", "title", "description", "assignee"]
}

///|
pub impl WriteRequest for IssueComment with fn fields() {
  ["body"]
}
