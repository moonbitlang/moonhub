///|
#derive(ToJson, FromJson)
pub(all) struct HostCheck {
  challenge : String
  fingerprints : Array[String]
}

///|
#derive(ToJson, FromJson)
pub(all) struct Mirror {
  id : ResourceId
  version : Version
  url : String
  branch : Nullable[String]
  active : Bool
  force_push : Bool
  prune : Bool
  public_key : String
  fingerprints : Array[String]
  host_check : Nullable[HostCheck]
  status : String
  attempts : Count
  error : String
  last_success_at : Nullable[String]
  next_attempt_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct MirrorAttempt {
  status : String
  error : String
  started_at : String
  completed_at : Nullable[String]
}
