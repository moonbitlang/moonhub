///|
#derive(ToJson, FromJson)
pub(all) struct ListResponse[T] {
  items : Array[T]
}

///|
#derive(ToJson, FromJson)
pub(all) struct ErrorResponse {
  error : ApiError
}

///|
#derive(ToJson, FromJson)
pub(all) struct ToolError {
  code : String
  message : String
  status : Int32
}

///|
#derive(ToJson, FromJson)
pub(all) struct ToolErrorResponse {
  error : ToolError
}

///|
#derive(ToJson, FromJson)
pub(all) struct Acknowledgement {
  ok : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct EventResult {
  event_id : ResourceId
}

///|
#derive(ToJson, FromJson)
pub(all) struct NotificationLink {
  url : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct Attachment {
  id : String
  url : String
  filename : String
  markdown : String
  media_type : String
  byte_size : Count
}

///|
#derive(ToJson, FromJson)
pub(all) struct KeyCreated {
  id : ResourceId
  title : String
  fingerprint : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct KeyRevoked {
  id : ResourceId
  revoked : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct BranchPage {
  default_branch : Nullable[String]
  items : Array[Branch]
  has_more : Bool
}

///|
pub(all) struct ProtectionResult {
  branch : String
  enabled : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct IssueActivity {
  actor : String
  kind : String
  body : String
  created_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct IssueDetail {
  issue : IssueResponse
  has_more : Bool
  activity : Array[IssueActivity]
}

///|
#derive(ToJson, FromJson)
pub(all) struct Reviewer {
  id : ResourceId
  display_name : String
  pending : Bool
  version : RevisionVersion
}

///|
#derive(ToJson, FromJson)
pub(all) struct CompactMergeRequest {
  mr : MergeRequestResponse
  activity : Array[CommentDetail]
  checks : Array[MergeCheck]
  has_more : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct MergeRequestDetail {
  mr : MergeRequestResponse
  activity : Array[CommentDetail]
  checks : Array[MergeCheck]
  has_more : Bool
  source_sha : Nullable[CommitId]
  reviewers : Array[Reviewer]
  review_candidates : Array[CurrentUserResponse]
  unresolved_discussions : Count
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiscussionList {
  items : Array[DiscussionDetail]
  has_more : Bool
  unresolved_count : Count
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiscussionCreated {
  discussion : DiscussionDetail
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiscussionChanged {
  discussion : DiscussionDetail
  reply_id : Nullable[ResourceId]
}

///|
#derive(ToJson, FromJson)
pub(all) struct LogChunk {
  id : String
  step : String
  stream : String
  text : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct DeploymentReview {
  actor_id : Nullable[ResourceId]
  decision : String
  policy_version : Version
  created_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct JobDeployment {
  job_id : ResourceId
  job_key : String
  environment_id : ResourceId
  name : String
  url : String
  policy_version : Version
  state : String
  can_review : Bool
  reviews : Array[DeploymentReview]
}

///|
#derive(ToJson, FromJson)
pub(all) struct JobEnvironment {
  name : String
  selector : String
  architecture : String
  image : String
  labels : Array[String]
}

///|
#derive(ToJson, FromJson)
pub(all) struct JobDetail {
  key : String
  status : JobStatus
  conclusion : Nullable[JobConclusion]
  actual_conclusion : Nullable[JobConclusion]
  attempt_id : Nullable[ResourceId]
  reused_from : Nullable[ResourceNumber]
  environment : Nullable[JobEnvironment]
  scheduling_error : Nullable[String]
}

///|
#derive(ToJson, FromJson)
pub(all) struct CompactRunDetail {
  run : CompactRun
  jobs : Array[JobResponse]
}

///|
#derive(ToJson, FromJson)
pub(all) struct RunDetail {
  run : RunResponse
  attempts : Array[RunResponse]
  deployments : Array[JobDeployment]
  jobs : Array[JobDetail]
}

///|
#derive(ToJson, FromJson)
pub(all) struct RunObservation {
  run : RunResponse
  deployments : Array[JobDeployment]
}

///|
#derive(ToJson, FromJson)
pub(all) struct WaitResult[T] {
  status : String
  result : Nullable[T]
}

///|
pub(all) struct DependencyGrant {
  kind : String
  target : String
  reference : String
  version : Version
}

///|
#derive(ToJson, FromJson)
pub(all) struct MirrorList {
  items : Array[Mirror]
  can_write : Bool
}

///|
pub(all) struct CompactRun {
  identity : RunIdentity
  state : RunState
}

///|
pub impl ToJson for CompactRun with fn to_json(self) {
  guard ToJson::to_json(self.identity) is Object(fields) else {
    abort("expected run identity object")
  }
  self.state.write(fields)

  Json::object(fields)
}

///|
pub impl @json.FromJson for CompactRun with fn from_json(json, path) {
  {
    identity: @json.FromJson::from_json(json, path),
    state: @json.FromJson::from_json(json, path),
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct RunContext {
  repository : String
  sha : String
  event_name : String
  head_ref : String
  base_ref : String
  inputs : Map[String, Json]
  variables : Map[String, String]
  event : Map[String, Json]?
  release_tag : String?
}

///|
pub(all) struct RunResponse {
  identity : RunIdentity
  state : RunState
  context : Nullable[RunContext]
}

///|
pub impl ToJson for RunResponse with fn to_json(self) {
  guard ToJson::to_json(self.identity) is Object(fields) else {
    abort("expected run identity object")
  }
  self.state.write(fields)
  fields["context"] = ToJson::to_json(self.context)
  Json::object(fields)
}

///|
pub impl @json.FromJson for RunResponse with fn from_json(json, path) {
  guard json is { "context": context, .. } else {
    raise path.error("missing context")
  }
  {
    identity: @json.FromJson::from_json(json, path),
    state: @json.FromJson::from_json(json, path),
    context: @json.FromJson::from_json(context, path.add_key("context")),
  }
}

///|
pub impl ToJson for ProtectionResult with fn to_json(self) {
  {
    "branch": ToJson::to_json(self.branch),
    "protected": ToJson::to_json(self.enabled),
  }
}

///|
pub impl @json.FromJson for ProtectionResult with fn from_json(json, path) {
  guard json is { "branch": branch, "protected": enabled, .. } else {
    raise path.error("invalid ProtectionResult")
  }
  {
    branch: @json.FromJson::from_json(branch, path),
    enabled: @json.FromJson::from_json(enabled, path),
  }
}

///|
pub impl ToJson for DependencyGrant with fn to_json(self) {
  {
    "kind": ToJson::to_json(self.kind),
    "target": ToJson::to_json(self.target),
    "ref": ToJson::to_json(self.reference),
    "version": ToJson::to_json(self.version),
  }
}

///|
pub impl @json.FromJson for DependencyGrant with fn from_json(json, path) {
  guard json
    is {
      "kind": kind,
      "target": target,
      "ref": reference,
      "version": version,
      ..
    } else {
    raise path.error("invalid DependencyGrant")
  }
  {
    kind: @json.FromJson::from_json(kind, path),
    target: @json.FromJson::from_json(target, path),
    reference: @json.FromJson::from_json(reference, path),
    version: @json.FromJson::from_json(version, path),
  }
}
