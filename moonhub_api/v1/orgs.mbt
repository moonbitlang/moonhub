///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgSummary {
  id : ResourceId
  name_key : String
  display_name : String
  kind : String
  member_count : Count
  repository_count : Count
  role : String?
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgMember {
  user_id : ResourceId
  name_key : String
  display_name : String
  role : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgSecretMetadata {
  name : String
  version : Version
  created_at : String
  updated_at : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct SaveOrgSecret {
  value : String
  version : WriteVersion?
}

///|
pub impl WriteRequest for SaveOrgSecret with fn fields() {
  ["value", "version"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgWebhook {
  id : ResourceId
  url : String
  events : Array[String]
  active : Bool
  version : Version
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct CreateOrgWebhook {
  url : String
  secret : String
  events : Array[String]
  active : Bool?
}

///|
pub impl WriteRequest for CreateOrgWebhook with fn fields() {
  ["url", "secret", "events", "active"]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct OrgWebhookDelivery {
  id : ResourceId
  event_id : ResourceId
  kind : String
  status : String
  attempts : Count
  response_code : Count
  error : String
  created_at : String
}
