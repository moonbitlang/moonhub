///|
#derive(ToJson(fields(reference(rename="ref"))))
pub(all) struct MergeGroupEvent {
  action : String
  reference : String
  merge_group : GroupRefs
  repository : WebhookRepository
  sender : GroupSender
  schema_version : Int32?
  event : String?
  occurred_at : String?
}

///|
#derive(ToJson)
pub(all) struct GroupRefs {
  head_sha : String
  head_ref : String
  base_sha : String
  base_ref : String
}

///|
#derive(ToJson)
pub(all) struct GroupSender {
  login : String
  username : String
  id : String
}

///|
#derive(ToJson(fields(reference(rename="ref"))), FromJson(fields(reference(rename="ref"))))
pub(all) struct DispatchEvent {
  action : String
  client_payload : Map[String, Json]
  repository : EventRepository
  reference : String
}
