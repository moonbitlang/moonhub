///|
#derive(ToJson, FromJson)
pub(all) struct Variable {
  name : String
  value : String
  version : Version
  created_at : String
  updated_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct SecretMetadata {
  name : String
  branch : String
  workflow : String
  version : Version
  created_at : String
  updated_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct Schedule {
  enabled : Bool
  last_error : Nullable[String]
}
