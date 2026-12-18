///|
#derive(ToJson, FromJson)
pub(all) struct Notification {
  id : ResourceId
  repository : String
  number : ResourceNumber
  title : String
  kind : String
  read : Bool
  discussion_id : Nullable[ResourceId]
  comment_id : Nullable[ResourceId]
  url : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct InboxPage {
  unread : Count
  has_more : Bool
  items : Array[Notification]
}
