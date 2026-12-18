///|
#derive(Eq, Debug)
pub struct GitObjectId(String)

///|
pub fn GitObjectId::parse(s : String) -> GitObjectId raise Failure {
  guard (s.length() == 40 || s.length() == 64) &&
    s.iter().all(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) else {
    raise Failure::Failure("invalid Git object ID")
  }
  GitObjectId(s)
}

///|
pub impl @json.FromJson for GitObjectId with fn from_json(json, path) {
  GitObjectId::parse(@json.FromJson::from_json(json, path)) catch {
    _ => raise path.error("invalid Git object ID")
  }
}

///|
pub impl ToJson for GitObjectId with fn to_json(self) {
  Json::string(self.0)
}
