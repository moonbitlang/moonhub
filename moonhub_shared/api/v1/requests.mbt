///|
pub(open) trait WriteRequest: @json.FromJson + ToJson {
  fn fields() -> Array[String]
  fn valid_nested(Map[String, Json]) -> Bool = _
  fn validate(Self) -> Bool = _
}

///|
impl WriteRequest with fn valid_nested(_) {
  true
}

///|
impl WriteRequest with fn validate(_) {
  true
}

///|
/// Only writes reject extensions. Keep response decoders forward compatible.
pub fn[T : WriteRequest] decode_request(json : Json) -> T raise Failure {
  let allowed = T::fields()
  guard json is Object(fields) &&
    fields.keys().all(key => allowed.contains(key)) &&
    T::valid_nested(fields) else {
    raise Failure::Failure("invalid request fields")
  }
  let request : T = @json.from_json(json) catch {
    _ => raise Failure::Failure("invalid request")
  }
  guard request.validate() else { raise Failure::Failure("invalid request") }
  request
}

///|
pub(all) struct EmptyRequest {}

///|
pub impl ToJson for EmptyRequest with fn to_json(_) {
  Json::empty_object()
}

///|
pub impl @json.FromJson for EmptyRequest with fn from_json(json, path) {
  guard json is Object(fields) && fields.is_empty() else {
    raise path.error("empty object required")
  }
  EmptyRequest::{ }
}

///|
#derive(ToJson, FromJson)
pub(all) struct VersionRequest {
  version : Version
}

///|
#derive(ToJson, FromJson)
pub(all) struct CreateMirror {
  url : String
  branch : Nullable[String]?
  active : Bool?
  force_push : Bool?
  prune : Bool?
}

///|
#derive(ToJson, FromJson)
pub(all) struct EditMirror {
  version : Version
  url : String?
  branch : Nullable[String]?
  active : Bool?
  force_push : Bool?
  prune : Bool?
}

///|
#derive(ToJson, FromJson)
pub(all) struct ConfirmMirrorHost {
  version : Version
  challenge : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct SetVariable {
  version : WriteVersion
  value : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct SetSecret {
  version : WriteVersion
  branch : String
  workflow : String
  value : String?
}

///|
#derive(ToJson, FromJson)
pub(all) struct CreateRelease {
  tag : String
  target : String?
  title : String?
  body : String?
  draft : Bool?
  prerelease : Bool?
  latest : Bool?
}

///|
#derive(ToJson, FromJson)
pub(all) struct PublishRelease {
  latest : Bool?
}

///|
#derive(ToJson, FromJson)
pub(all) struct CreateWebhook {
  url : String
  events : Array[String]
  active : Bool?
  secret : String?
}

///|
#derive(ToJson, FromJson)
pub(all) struct EditWebhook {
  version : Version
  url : String
  events : Array[String]
  active : Bool?
  secret : String?
}

///|
#derive(ToJson, FromJson)
pub(all) struct AddSshKey {
  title : String
  public_key : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct CreateRepositoryToken {
  name : String
  permission : RepositoryTokenPermission
  minutes : Count
}

///|
#derive(ToJson, FromJson)
pub(all) struct RerunRun {
  failed_only : Bool?
}

///|
pub impl WriteRequest for VersionRequest with fn fields() {
  ["version"]
}

///|
pub impl WriteRequest for CreateMirror with fn fields() {
  ["url", "branch", "active", "force_push", "prune"]
}

///|
pub impl WriteRequest for EditMirror with fn fields() {
  ["version", "url", "branch", "active", "force_push", "prune"]
}

///|
pub impl WriteRequest for ConfirmMirrorHost with fn fields() {
  ["version", "challenge"]
}

///|
pub impl WriteRequest for SetVariable with fn fields() {
  ["version", "value"]
}

///|
pub impl WriteRequest for SetSecret with fn fields() {
  ["version", "branch", "workflow", "value"]
}

///|
pub impl WriteRequest for CreateRelease with fn fields() {
  ["tag", "target", "title", "body", "draft", "prerelease", "latest"]
}

///|
pub impl WriteRequest for PublishRelease with fn fields() {
  ["latest"]
}

///|
pub impl WriteRequest for CreateWebhook with fn fields() {
  ["url", "events", "active", "secret"]
}

///|
pub impl WriteRequest for EditWebhook with fn fields() {
  ["version", "url", "events", "active", "secret"]
}

///|
pub impl WriteRequest for AddSshKey with fn fields() {
  ["title", "public_key"]
}

///|
pub impl WriteRequest for CreateRepositoryToken with fn fields() {
  ["name", "permission", "minutes"]
}

///|
pub impl WriteRequest for RerunRun with fn fields() {
  ["failed_only"]
}

///|
pub impl WriteRequest for EmptyRequest with fn fields() {
  []
}

///|
pub impl WriteRequest for EditMirror with fn validate(self) {
  self.url is Some(_) ||
  self.branch is Some(_) ||
  self.active is Some(_) ||
  self.force_push is Some(_) ||
  self.prune is Some(_)
}

///|
pub impl WriteRequest for SetSecret with fn validate(self) {
  match self.value {
    None => self.version.0 > 0L
    Some(value) => !value.is_empty() && !value.contains("\u0000")
  }
}

///|
pub impl WriteRequest for CreateRepositoryToken with fn validate(self) {
  self.minutes.0 >= 1L && self.minutes.0 <= 1440L
}
