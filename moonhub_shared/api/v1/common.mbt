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
#derive(Eq, Debug)
pub(all) enum Patch[T] {
  Unchanged
  Clear
  Set(T)
}

///|
pub fn[T : @json.FromJson] Patch::read(
  fields : Map[String, Json],
  key : String,
) -> Patch[T] raise @json.JsonDecodeError {
  match fields.get(key) {
    None => Unchanged
    Some(Null) => Clear
    Some(value) => Set(@json.from_json(value))
  }
}

///|
pub fn[T : ToJson] Patch::write(
  self : Patch[T],
  fields : Map[String, Json],
  key : String,
) -> Unit {
  match self {
    Unchanged => fields.remove(key)
    Clear => fields[key] = Json::null()
    Set(value) => fields[key] = ToJson::to_json(value)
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
#derive(Eq, Debug)
pub struct ResourceId(Int64)

///|
pub impl ToJson for ResourceId with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn ResourceId::new(n : Int64) -> ResourceId raise Failure {
  guard n >= 1L else { raise Failure::Failure("invalid ResourceId") }
  ResourceId(n)
}

///|
pub impl @json.FromJson for ResourceId with fn from_json(json, path) {
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid ResourceId")
  }
  guard n.to_string() == value else { raise path.error("invalid ResourceId") }
  ResourceId::new(n) catch {
    _ => raise path.error("invalid ResourceId")
  }
}

///|
#derive(Eq, Debug)
pub struct ResourceNumber(Int64)

///|
pub impl ToJson for ResourceNumber with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn ResourceNumber::new(n : Int64) -> ResourceNumber raise Failure {
  guard n >= 1L else { raise Failure::Failure("invalid ResourceNumber") }
  ResourceNumber(n)
}

///|
pub impl @json.FromJson for ResourceNumber with fn from_json(json, path) {
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid ResourceNumber")
  }
  guard n.to_string() == value else {
    raise path.error("invalid ResourceNumber")
  }
  ResourceNumber::new(n) catch {
    _ => raise path.error("invalid ResourceNumber")
  }
}

///|
#derive(Eq, Debug)
pub struct Version(Int64)

///|
pub impl ToJson for Version with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn Version::new(n : Int64) -> Version raise Failure {
  guard n >= 1L else { raise Failure::Failure("invalid Version") }
  Version(n)
}

///|
pub impl @json.FromJson for Version with fn from_json(json, path) {
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid Version")
  }
  guard n.to_string() == value else { raise path.error("invalid Version") }
  Version::new(n) catch {
    _ => raise path.error("invalid Version")
  }
}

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
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid WriteVersion")
  }
  guard n.to_string() == value else { raise path.error("invalid WriteVersion") }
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
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid Cursor")
  }
  guard n.to_string() == value else { raise path.error("invalid Cursor") }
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
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid Count")
  }
  guard n.to_string() == value else { raise path.error("invalid Count") }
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
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid Page")
  }
  guard n.to_string() == value else { raise path.error("invalid Page") }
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
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid RevisionVersion")
  }
  guard n.to_string() == value else {
    raise path.error("invalid RevisionVersion")
  }
  RevisionVersion::new(n) catch {
    _ => raise path.error("invalid RevisionVersion")
  }
}

///|
#derive(Eq, Debug)
pub struct EditVersion(Int64)

///|
pub impl ToJson for EditVersion with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn EditVersion::new(n : Int64) -> EditVersion raise Failure {
  guard n >= 1L else { raise Failure::Failure("invalid EditVersion") }
  EditVersion(n)
}

///|
pub impl @json.FromJson for EditVersion with fn from_json(json, path) {
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid EditVersion")
  }
  guard n.to_string() == value else { raise path.error("invalid EditVersion") }
  EditVersion::new(n) catch {
    _ => raise path.error("invalid EditVersion")
  }
}

///|
#derive(Eq, Debug)
pub struct DiscussionStateVersion(Int64)

///|
pub impl ToJson for DiscussionStateVersion with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub fn DiscussionStateVersion::new(
  n : Int64,
) -> DiscussionStateVersion raise Failure {
  guard n >= 1L else {
    raise Failure::Failure("invalid DiscussionStateVersion")
  }
  DiscussionStateVersion(n)
}

///|
pub impl @json.FromJson for DiscussionStateVersion with fn from_json(json, path) {
  let value : String = @json.FromJson::from_json(json, path)
  let n = @string.parse_int64(value) catch {
    _ => raise path.error("invalid DiscussionStateVersion")
  }
  guard n.to_string() == value else {
    raise path.error("invalid DiscussionStateVersion")
  }
  DiscussionStateVersion::new(n) catch {
    _ => raise path.error("invalid DiscussionStateVersion")
  }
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
