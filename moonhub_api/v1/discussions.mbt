///|
pub type CommentPreview = CommentDetail

///|
#derive(ToJson, FromJson)
pub(all) struct CommentDetail {
  id : ResourceId
  actor_id : Nullable[UserId]
  actor : String
  kind : String
  body : String
  body_truncated : Bool
  version : Count
  created_at : String
  discussion_id : Nullable[ResourceId]
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiscussionMutationResult {
  discussion_id : ResourceId
  reply_id : Nullable[ResourceId]
  resolved : Bool
  state_version : DiscussionStateVersion
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiscussionSummary {
  id : ResourceId
  resolved : Bool
  state_version : DiscussionStateVersion
  root : CommentPreview
  replies : Array[CommentPreview]
  reply_count : Count
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiscussionDetail {
  id : ResourceId
  resolved : Bool
  state_version : DiscussionStateVersion
  state_actor : String
  state_changed_at : String
  can_resolve : Bool
  root : CommentDetail
  anchor : Nullable[DiscussionAnchor]
  replies : Array[CommentDetail]
  reply_count : Count
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiscussionPage {
  discussion : DiscussionDetail
  has_more : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct ChangeDiscussionState {
  discussion : ResourceId
  state_version : DiscussionStateVersion
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiscussionReply {
  discussion : ResourceId
  body : String
}

///|
#derive(Eq, Debug)
pub(all) enum Comparison {
  All
  Commit
}

///|
pub impl ToJson for Comparison with fn to_json(self) {
  match self {
    All => Json::string("all")
    Commit => Json::string("commit")
  }
}

///|
pub fn Comparison::parse(value : String) -> Comparison raise Failure {
  match value {
    "all" => All
    "commit" => Commit
    _ => raise Failure::Failure("invalid Comparison")
  }
}

///|
pub impl @json.FromJson for Comparison with fn from_json(json, path) {
  Comparison::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid Comparison")
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiffMetadata {
  source_sha : CommitId
  target_sha : CommitId
  target : String
  comparison : Comparison
  base_sha : CommitId
  head_sha : CommitId
  commit_sha : Nullable[CommitId]
  parent_count : Int32
}

///|
#derive(ToJson, FromJson)
pub(all) struct DiscussionAnchor {
  comparison : Comparison
  commit_sha : Nullable[CommitId]
  base_sha : CommitId
  head_sha : CommitId
  old_path : String
  new_path : String
  side : String
  start_line : ResourceNumber
  end_line : ResourceNumber
  context : String
  context_truncated : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct PatchContent {
  patch : String
}

///|
/// Patch content and the existing structured diff protocol share a flat
/// metadata prefix. The selected revision owns any overlapping SHA fields.
pub(all) struct DiffResponse[T] {
  metadata : DiffMetadata
  content : T
}

///|
pub impl[T : ToJson] ToJson for DiffResponse[T] with fn to_json(self) {
  guard ToJson::to_json(self.metadata) is Object(fields) &&
    ToJson::to_json(self.content) is Object(content) else {
    abort("expected diff objects")
  }
  for key, value in content {
    if !fields.contains(key) {
      fields[key] = value
    }
  }
  Json::object(fields)
}

///|
pub impl[T : @json.FromJson] @json.FromJson for DiffResponse[T] with fn from_json(
  json,
  path,
) {
  {
    metadata: @json.FromJson::from_json(json, path),
    content: @json.FromJson::from_json(json, path),
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct InlineComment {
  target_sha : CommitId?
  base_sha : CommitId
  head_sha : CommitId
  target : String
  body : String
  commit : String?
  path : String
  side : String
  start_line : ResourceNumber
  end_line : ResourceNumber?
  document_id : String?
  file_id : String?
  hunk_id : String?
  diff_page : Page?
  mode : String?
  ignore_comments : Bool?
  ignore_tests : Bool?
  context_lines : Count?
}

///|
pub impl WriteRequest for InlineComment with fn fields() {
  [
    "base_sha", "head_sha", "target", "target_sha", "body", "commit", "path", "side",
    "start_line", "end_line", "document_id", "file_id", "hunk_id", "diff_page", "mode",
    "ignore_comments", "ignore_tests", "context_lines",
  ]
}

///|
pub impl WriteRequest for DiscussionReply with fn fields() {
  ["discussion", "body"]
}

///|
pub impl WriteRequest for ChangeDiscussionState with fn fields() {
  ["discussion", "state_version"]
}
