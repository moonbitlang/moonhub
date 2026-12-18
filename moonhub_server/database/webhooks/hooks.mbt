///|
#derive(Eq)
pub(all) enum Event {
  Push
  Issue
  MergeRequest
  MergeGroup
  Review
  WorkflowRun
  Ping
}

///|
pub fn Event::name(self : Event) -> String {
  match self {
    Push => "push"
    Issue => "issue"
    MergeRequest => "merge_request"
    MergeGroup => "merge_group"
    Review => "review"
    WorkflowRun => "workflow_run"
    Ping => "ping"
  }
}

///|
pub let event_kinds : Array[Event] = [
  Push,
  Issue,
  MergeRequest,
  MergeGroup,
  Review,
  WorkflowRun,
  Ping,
]

///|
pub fn parse_events(names : Array[String]) -> Array[Event] raise {
  guard names.length() <= event_kinds.length() &&
    names.all(n => event_kinds.any(e => e.name() == n)) else {
    raise @domain.BadRequest(
      message="select at least one supported webhook event",
    )
  }
  event_kinds.filter(e => names.contains(e.name()))
}

///|
pub(all) struct Hook {
  id : Int64
  url : String
  events : Array[Event]
  active : Bool
  version : Int64
}

///|
pub struct Delivery {
  id : Int64
  event_id : Int64
  kind : String
  status : String
  attempts : Int64
  response_code : Int64
  error : String
  created_at : String
  next_attempt_at : String
}

///|
fn hook_row(row : @database.DbRow) -> Hook raise {
  {
    id: row.get_name("id"),
    url: row.get_name("url"),
    events: parse_events(
      (row.get_name("events") : String)
      .split(",")
      .map(s => s.to_owned())
      .collect(),
    ),
    active: row.get_name("active"),
    version: row.get_name("version"),
  }
}

///|
pub async fn list_hooks(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
) -> Array[Hook] {
  client
  .query_all(
    "SELECT id,url,events,active,version FROM repository_webhook WHERE repository_id=? ORDER BY id",
    params=[repository_id],
  )
  .map(hook_row)
}

///|
pub async fn hook_count(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int64 {
  tx
  .query_one(
    "SELECT COUNT(*) AS count FROM repository_webhook WHERE repository_id=?",
    params=[repository_id],
  )
  .get_name("count")
}

///|
pub async fn insert_hook(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  url : String,
  secret : String,
  events : Array[Event],
  active : Bool,
) -> Int64 {
  (
    tx
    .query_one(
      "INSERT INTO repository_webhook(repository_id,creator_id,url,secret,events,active) VALUES(?,?,?,?,?,?) RETURNING id",
      params=[
        repository_id,
        actor_id,
        url,
        secret,
        events.map(e => e.name()).join(","),
        active,
      ],
    )
    .get_name("id") : Int64)
}

///|
pub async fn update_hook(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  url : String,
  secret : String,
  events : Array[Event],
  active : Bool,
  id : Int64,
  expected : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE repository_webhook SET creator_id=?,url=?,secret=CASE WHEN ?='' THEN secret ELSE ? END,events=?,active=?,version=version+1 WHERE id=? AND repository_id=? AND version=?",
    params=[
      actor_id,
      url,
      secret,
      secret,
      events.map(e => e.name()).join(","),
      active,
      id,
      repository_id,
      expected,
    ],
  )
}

///|
pub async fn cancel_deliveries(
  tx : @database.DbTransaction,
  id : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE webhook_delivery SET status='cancelled',lease=NULL,locked_at=NULL,last_error='Webhook configuration changed',completed_at=datetime('now') WHERE webhook_id=? AND status IN ('pending','sending')",
      params=[id],
    ),
  )
}

///|
pub async fn delete_hook(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  id : Int64,
  expected : Int64,
) -> Int32 {
  tx.execute(
    "DELETE FROM repository_webhook WHERE id=? AND repository_id=? AND version=?",
    params=[id, repository_id, expected],
  )
}

///|
pub async fn redeliver(
  tx : @database.DbTransaction,
  hook_id : Int64,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE webhook_delivery SET status='pending',max_attempts=attempts+5,next_attempt_at=datetime('now'),last_error='',completed_at=NULL WHERE id=? AND webhook_id=? AND status IN ('failed','succeeded','cancelled')",
    params=[id, hook_id],
  )
}

///|
pub async fn deliveries(
  client : @database.DbClient,
  hook_id : Int64,
  page : Int64,
  lookahead : Bool,
) -> Array[Delivery] {
  client
  .query_all(
    "SELECT d.*,e.kind,e.created_at FROM webhook_delivery d JOIN webhook_event e ON e.id=d.event_id WHERE d.webhook_id=? ORDER BY d.id DESC LIMIT ? OFFSET ?",
    params=[hook_id, if lookahead { 51L } else { 50L }, (page - 1L) * 50L],
  )
  .map(row => {
    id: row.get_name("id"),
    event_id: row.get_name("event_id"),
    kind: row.get_name("kind"),
    status: row.get_name("status"),
    attempts: row.get_name("attempts"),
    response_code: row.get_name("response_code"),
    error: row.get_name("last_error"),
    created_at: row.get_name("created_at"),
    next_attempt_at: row.get_name("next_attempt_at"),
  })
}

///|
pub async fn delivery_detail(
  client : @database.DbClient,
  hook_id : Int64,
  id : Int64,
) -> @v1.DeliveryDetail {
  guard client.query_opt(
      "SELECT e.payload FROM webhook_delivery d JOIN webhook_event e ON e.id=d.event_id WHERE d.id=? AND d.webhook_id=?",
      params=[id, hook_id],
    )
    is Some(row) else {
    raise @domain.NotFound(message="delivery not found")
  }
  {
    payload: (row.get_name("payload") : String),
    attempts: client
    .query_all(
      "SELECT attempt,response_code,error,replace(started_at,' ','T') || 'Z' AS started_at,replace(completed_at,' ','T') || 'Z' AS completed_at FROM webhook_attempt WHERE delivery_id=? ORDER BY attempt",
      params=[id],
    )
    .map(a => {
      (
        {
          attempt: @v1.ResourceNumber::new(a.get_name("attempt")),
          response_code: Nullable(
            match (a.get_name("response_code") : Int64) {
              0L => None
              code => Some(@v1.Count::new(code))
            },
          ),
          error: (a.get_name("error") : String),
          started_at: (a.get_name("started_at") : String),
          completed_at: Nullable(a.get_name("completed_at")),
        } : @v1.DeliveryAttempt)
    }),
  }
}

///|
pub async fn insert_ping(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  id : Int64,
  key : String,
  payload : String,
) -> Unit {
  let event_id : Int64 = tx
    .query_one(
      "INSERT INTO webhook_event(repository_id,event_key,kind,payload) VALUES(?,?,'ping',?) RETURNING id",
      params=[repository_id, key, payload],
    )
    .get_name("id")
  // A test is addressed to exactly this hook, independent of its subscriptions.
  ignore(
    tx.execute("DELETE FROM webhook_delivery WHERE event_id=?", params=[
      event_id,
    ]),
  )
  ignore(
    tx.execute(
      "INSERT INTO webhook_delivery(webhook_id,event_id) VALUES(?,?)",
      params=[id, event_id],
    ),
  )
}
