///|
#derive(Eq, Debug)
pub(all) enum RepositoryVisibility {
  Public
  Private
}

///|
pub fn RepositoryVisibility::to_string(self : RepositoryVisibility) -> String {
  match self {
    Public => "public"
    Private => "private"
  }
}

///|
pub impl ToJson for RepositoryVisibility with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub fn RepositoryVisibility::parse(
  value : String,
) -> RepositoryVisibility raise Failure {
  match value {
    "public" => Public
    "private" => Private
    _ => raise Failure::Failure("invalid RepositoryVisibility")
  }
}

///|
pub impl @json.FromJson for RepositoryVisibility with fn from_json(json, path) {
  RepositoryVisibility::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid RepositoryVisibility")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum RepositoryState {
  Pending
  Running
  Ready
  Failed
  Transferring
}

///|
pub fn RepositoryState::to_string(self : RepositoryState) -> String {
  match self {
    Pending => "pending"
    Running => "running"
    Ready => "ready"
    Transferring => "transferring"
    Failed => "failed"
  }
}

///|
pub impl ToJson for RepositoryState with fn to_json(self) {
  Json::string(self.to_string())
}

///|
pub fn RepositoryState::parse(value : String) -> RepositoryState raise Failure {
  match value {
    "pending" => Pending
    "running" => Running
    "ready" => Ready
    "transferring" => Transferring
    "failed" => Failed
    _ => raise Failure::Failure("invalid RepositoryState")
  }
}

///|
pub impl @json.FromJson for RepositoryState with fn from_json(json, path) {
  RepositoryState::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid RepositoryState")
  }
}

///|
#derive(Eq, Debug, ToJson, FromJson)
pub(all) struct CreateRepositoryRequest {
  owner : String
  name : String
  visibility : RepositoryVisibility?
}

///|
#derive(Eq, Debug, ToJson, FromJson)
pub(all) struct SetRepositoryVisibilityRequest {
  visibility : RepositoryVisibility
}

///|
#derive(Eq, Debug, ToJson, FromJson)
pub(all) struct RepositoryResponse {
  owner : String
  name : String
  full_name : String
  visibility : RepositoryVisibility
  state : RepositoryState
  default_branch : Nullable[String]
  clone_url : Nullable[String]
  https_clone_url : String?
}

///|
pub impl WriteRequest for CreateRepositoryRequest with fn fields() {
  ["owner", "name", "visibility"]
}

///|
pub impl WriteRequest for SetRepositoryVisibilityRequest with fn fields() {
  ["visibility"]
}
