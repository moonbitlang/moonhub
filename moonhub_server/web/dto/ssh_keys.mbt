///|
pub fn ssh_key_json(key : @ssh.UserSshKey) -> Json {
  {
    "id": key.id.to_string(),
    "title": key.title,
    "fingerprint": key.fingerprint,
    "created_at": key.created_at,
    "last_used_at": key.last_used_at.map(Json::string).unwrap_or(Json::null()),
    "revoked_at": key.revoked_at.map(Json::string).unwrap_or(Json::null()),
  }
}
