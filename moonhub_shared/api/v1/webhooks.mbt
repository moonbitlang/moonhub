///|
#derive(ToJson, FromJson)
pub(all) struct Hook {
  id : ResourceId
  url : String
  active : Bool
  events : Array[String]
  version : Version
}

///|
#derive(ToJson, FromJson)
pub(all) struct Delivery {
  id : ResourceId
  event_id : ResourceId
  event : String
  status : String
  attempts : Count
  response_code : Nullable[Count]
  error : String
  created_at : String
  next_attempt_at : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct DeliveryAttempt {
  attempt : ResourceNumber
  response_code : Nullable[Count]
  error : String
  started_at : String
  completed_at : Nullable[String]
}

///|
#derive(ToJson, FromJson)
pub(all) struct DeliveryDetail {
  payload : String
  attempts : Array[DeliveryAttempt]
}
