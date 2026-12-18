///|
#derive(Eq, Debug)
pub(all) struct Nullable[T](T?)

///|
pub impl[T : ToJson] ToJson for Nullable[T] with fn to_json(self) {
  self.0.map(x => ToJson::to_json(x)).unwrap_or(Json::null())
}

///|
pub impl[T : @json.FromJson] @json.FromJson for Nullable[T] with fn from_json(
  json,
  path,
) {
  match json {
    Null => Nullable(None)
    _ => Nullable(Some(@json.FromJson::from_json(json, path)))
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct PageResponse[T] {
  items : Array[T]
  has_more : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct ApiError {
  code : String
  message : String
}

///|
pub type ResourceId = @ids.ResourceId

///|
pub type ResourceNumber = @ids.ResourceNumber

///|
pub type Version = @ids.Version[@ids.ResourceTag]

///|
#derive(Eq, Debug)
pub struct WriteVersion(Int64)

///|
pub impl ToJson for WriteVersion with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn WriteVersion::new(n : Int64) -> WriteVersion raise Failure {
  guard n >= 0L else { raise Failure::Failure("invalid WriteVersion") }
  WriteVersion(n)
}

///|
pub impl @json.FromJson for WriteVersion with fn from_json(json, path) {
  let n = @ids.decimal(json, path)
  WriteVersion::new(n) catch {
    _ => raise path.error("invalid WriteVersion")
  }
}

///|
#derive(Eq, Debug)
pub struct Cursor(Int64)

///|
pub impl ToJson for Cursor with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn Cursor::new(n : Int64) -> Cursor raise Failure {
  guard n >= 0L else { raise Failure::Failure("invalid Cursor") }
  Cursor(n)
}

///|
pub impl @json.FromJson for Cursor with fn from_json(json, path) {
  let n = @ids.decimal(json, path)
  Cursor::new(n) catch {
    _ => raise path.error("invalid Cursor")
  }
}

///|
#derive(Eq, Debug)
pub struct Count(Int64)

///|
pub impl ToJson for Count with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn Count::new(n : Int64) -> Count raise Failure {
  guard n >= 0L else { raise Failure::Failure("invalid Count") }
  Count(n)
}

///|
pub impl @json.FromJson for Count with fn from_json(json, path) {
  let n = @ids.decimal(json, path)
  Count::new(n) catch {
    _ => raise path.error("invalid Count")
  }
}

///|
#derive(Eq, Debug)
pub struct Page(Int64)

///|
pub impl ToJson for Page with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn Page::new(n : Int64) -> Page raise Failure {
  guard n >= 1L && n <= 100000L else { raise Failure::Failure("invalid Page") }
  Page(n)
}

///|
pub impl @json.FromJson for Page with fn from_json(json, path) {
  let n = @ids.decimal(json, path)
  Page::new(n) catch {
    _ => raise path.error("invalid Page")
  }
}

///|
#derive(Eq, Debug)
pub struct RevisionVersion(Int64)

///|
pub impl ToJson for RevisionVersion with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn RevisionVersion::new(n : Int64) -> RevisionVersion raise Failure {
  guard n >= 0L else { raise Failure::Failure("invalid RevisionVersion") }
  RevisionVersion(n)
}

///|
pub impl @json.FromJson for RevisionVersion with fn from_json(json, path) {
  let n = @ids.decimal(json, path)
  RevisionVersion::new(n) catch {
    _ => raise path.error("invalid RevisionVersion")
  }
}

///|
pub type EditVersion = @ids.MergeEditVersion

///|
pub type DiscussionStateVersion = @ids.DiscussionStateVersion

///|
#derive(ToJson, FromJson)
pub(all) struct ChangeIssueStatus {
  edit_version : IssueEditVersion
}

///|
pub impl WriteRequest for ChangeIssueStatus with fn fields() {
  ["edit_version"]
}

///|
#derive(ToJson, FromJson)
pub(all) struct ChangeStatus {
  edit_version : EditVersion
}

///|
pub impl WriteRequest for ChangeStatus with fn fields() {
  ["edit_version"]
}

///|
/// Missing fields preserve the current value. Explicit JSON null removes it.
pub fn[T, U] patch(field : Nullable[T]?, convert : (T) -> U) -> @core.Patch[U] {
  match field {
    None => Unchanged
    Some(Nullable(None)) => Clear
    Some(Nullable(Some(value))) => Set(convert(value))
  }
}

///|
pub type RunId = @ids.RunId

///|
pub type PublicRunId = @ids.PublicRunId

///|
pub type AttemptId = @ids.AttemptId

///|
pub type JobId = @ids.JobId

///|
pub type UserId = @ids.UserId

///|
pub type RunNumber = @ids.RunNumber

///|
pub type RunAttempt = @ids.RunAttempt

///|
pub type IssueNumber = @ids.IssueNumber

///|
pub type IssueEditVersion = @ids.IssueEditVersion
