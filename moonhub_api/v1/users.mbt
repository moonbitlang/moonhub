///|
#derive(ToJson, FromJson)
pub(all) struct UserSummary {
  id : UserId
  display_name : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct CurrentTokenInfo {
  permissions : Array[String]
  expires_at : String
  repository : Nullable[String]
}

///|
#derive(ToJson, FromJson)
pub(all) struct CurrentUserResponse {
  id : UserId
  username : String
  display_name : String
  token : CurrentTokenInfo?
}

///|
#derive(Eq, Debug)
pub(all) enum RepositoryTokenPermission {
  Read
  Write
}

///|
pub impl ToJson for RepositoryTokenPermission with fn to_json(self) {
  match self {
    Read => Json::string("read")
    Write => Json::string("write")
  }
}

///|
pub fn RepositoryTokenPermission::parse(
  value : String,
) -> RepositoryTokenPermission raise Failure {
  match value {
    "read" => Read
    "write" => Write
    _ => raise Failure::Failure("invalid RepositoryTokenPermission")
  }
}

///|
pub impl @json.FromJson for RepositoryTokenPermission with fn from_json(
  json,
  path,
) {
  RepositoryTokenPermission::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid RepositoryTokenPermission")
  }
}

///|
#derive(ToJson, FromJson)
pub(all) struct SshKeyResponse {
  id : ResourceId
  title : String
  fingerprint : String
  created_at : String
  last_used_at : Nullable[String]
  revoked_at : Nullable[String]
}

///|
#derive(ToJson, FromJson)
pub(all) struct RepositoryTokenMetadata {
  id : ResourceId
  repository : String
  permission : RepositoryTokenPermission
  expires_at : String
}

///|
/// The server encodes a String. Clients can use a decode-only token type
/// to prevent accidental serialization of the entire response.
#derive(ToJson, FromJson)
pub(all) struct IssuedRepositoryToken[T] {
  id : ResourceId
  repository : String
  permission : RepositoryTokenPermission
  expires_at : String
  token : T
}
