///|
#derive(ToJson, FromJson)
pub(all) struct EventRepository {
  full_name : String
}

///|
#derive(ToJson(fields(reference(rename="ref"))), FromJson(fields(reference(rename="ref"))))
pub(all) struct CompletedEvent {
  action : String
  repository : EventRepository
  reference : String
  workflow_run : CompletedRun
}

///|
#derive(ToJson, FromJson)
pub(all) struct CompletedRun {
  id : Double
  run_attempt : Int32
  record_number : Double
  name : String
  path : String
  conclusion : @v1.Nullable[String]
  head_branch : String
  head_sha : String
  status : String
}

///|
#derive(ToJson(fields(reference(rename="ref"))), FromJson(fields(reference(rename="ref"))))
pub(all) struct PullEvent {
  action : String
  number : Double
  reference : String
  repository : EventRepository
  pull_request : PullRecord
}

///|
#derive(ToJson, FromJson)
pub(all) struct PullRecord {
  id : Double
  number : Double
  title : String
  body : String
  draft : Bool
  merged : Bool
  state : String
  head : PullSide
  base : PullSide
}

///|
#derive(ToJson(fields(reference(rename="ref"))), FromJson(fields(reference(rename="ref"))))
pub(all) struct PullSide {
  sha : String
  reference : String
  repo : EventRepository
}

///|
#derive(ToJson, FromJson)
pub(all) struct WebhookRepository {
  id : String
  full_name : String
}

///|
#derive(ToJson(fields(kind(rename="type"))), FromJson(fields(kind(rename="type"))))
pub(all) struct WebhookSender {
  kind : String?
  id : String
  username : String?
}

///|
#derive(FromJson)
pub(all) struct IssueEvent {
  schema_version : Int32
  occurred_at : String
  event : String
  action : String
  repository : WebhookRepository
  sender : @v1.Nullable[WebhookSender]
  issue : IssueSnapshot
  activity : IssueActivity
}

///|
#derive(FromJson)
pub(all) struct IssueSnapshot {
  number : String
  title : String
  body : String
  state : String
  edit_version : String
}

///|
#derive(FromJson)
pub(all) struct IssueActivity {
  id : String
  body : String
}

///|
#derive(FromJson)
pub(all) struct MergeEvent {
  schema_version : Int32
  occurred_at : String
  event : String
  action : String
  repository : WebhookRepository
  sender : @v1.Nullable[WebhookSender]
  merge_request : MergeSnapshot
  activity : MergeActivity
}

///|
#derive(FromJson)
pub(all) struct MergeSnapshot {
  number : String
  title : String
  body : String
  state : String
  draft : Bool
  merge_base_sha : @v1.Nullable[String]
  source_branch : String
  target_branch : String
  merged_sha : @v1.Nullable[String]
  source_sha : @v1.Nullable[String]
  target_sha : @v1.Nullable[String]
}

///|
#derive(FromJson)
pub(all) struct MergeActivity {
  id : String
  body : String
  head_sha : @v1.Nullable[String]
  discussion_id : @v1.Nullable[String]
}

///|
#derive(FromJson)
pub(all) struct ReviewRequestEvent {
  schema_version : Int32
  occurred_at : String
  event : String
  action : String
  repository : WebhookRepository
  sender : @v1.Nullable[WebhookSender]
  merge_request : ReviewTarget
  reviewer_id : String
}

///|
#derive(FromJson)
pub(all) struct ReviewTarget {
  number : String
  head_sha : @v1.Nullable[String]
}

///|
#derive(FromJson)
pub(all) struct WorkflowEvent {
  schema_version : Int32
  occurred_at : String
  event : String
  action : String
  repository : WebhookRepository
  sender : @v1.Nullable[WebhookSender]
  run : RunSnapshot
}

///|
#derive(FromJson)
pub(all) struct RunSnapshot {
  number : String
  workflow : String
  branch : String
  sha : String
  state : String
  conclusion : @v1.Nullable[String]
}

///|
#derive(FromJson(fields(reference(rename="ref"))))
pub(all) struct PushEvent {
  schema_version : Int32
  occurred_at : String
  event : String
  action : String
  repository : WebhookRepository
  sender : @v1.Nullable[WebhookSender]
  reference : String
  before : String
  after : String
}
