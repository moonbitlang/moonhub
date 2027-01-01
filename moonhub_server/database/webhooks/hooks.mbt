///|
#derive(Eq)
pub(all) enum Event {
  Push
  Issue
  MergeRequest
  MergeGroup
  Review
  WorkflowRun
  CheckRun
  DeploymentStatus
  OrganizationMembership
  TeamMembership
  TeamRepository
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
    CheckRun => "check_run"
    DeploymentStatus => "deployment_status"
    OrganizationMembership => "organization_membership"
    TeamMembership => "team_membership"
    TeamRepository => "team_repository"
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
  CheckRun,
  DeploymentStatus,
  OrganizationMembership,
  TeamMembership,
  TeamRepository,
  Ping,
]

///|
pub fn parse_events(names : Array[String]) -> Array[Event]? {
  guard names.all(n => event_kinds.any(e => e.name() == n)) else { return None }
  Some(event_kinds.filter(e => names.contains(e.name())))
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
fn hook_row(row : @pgclient.Row) -> Hook raise {
  {
    id: row.get_name("id"),
    url: row.get_name("url"),
    events: match
      parse_events(
        (row.get_name("events") : String)
        .split(",")
        .map(s => s.to_owned())
        .collect(),
      ) {
      Some(events) => events
      None => raise Failure::Failure("invalid stored webhook events")
    },
    active: row.get_name("active"),
    version: row.get_name("version"),
  }
}

///|
pub async fn list_hooks(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[Hook] {
  let sql =
    // language = SQL
    #|SELECT id, url, events, active, version
    #|FROM repository_webhook
    #|WHERE repository_id = $1
    #|ORDER BY id
  client.query_all(sql, params=[repository_id.0]).map(hook_row)
}

///|
pub async fn hook_count(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM repository_webhook
    #|WHERE repository_id = $1
  tx.query_one(sql, params=[repository_id.0]).get_name("count")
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
  let sql =
    // language = SQL
    #|INSERT INTO repository_webhook (repository_id, creator_id, url, secret, events, active)
    #|VALUES ($1, $2, $3, $4, $5, $6)
    #|RETURNING id
  (
    tx
    .query_one(sql, params=[
      repository_id.0,
      actor_id.0,
      url,
      secret,
      events.map(e => e.name()).join(","),
      active,
    ])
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
  let sql =
    // language = SQL
    #|UPDATE repository_webhook
    #|SET
    #|  creator_id = $1,
    #|  url = $2,
    #|  secret = CASE WHEN $3 = '' THEN secret ELSE $4 END,
    #|  events = $5,
    #|  active = $6,
    #|  version = version + 1
    #|WHERE id = $7
    #|  AND repository_id = $8
    #|  AND version = $9
  tx.execute(sql, params=[
    actor_id.0,
    url,
    secret,
    secret,
    events.map(e => e.name()).join(","),
    active,
    id,
    repository_id.0,
    expected,
  ])
}

///|
pub async fn cancel_deliveries(
  tx : @database.DbTransaction,
  id : Int64,
) -> Unit {
  // A pending manual redelivery can still point at an unfinished historical
  // attempt. Only a sending delivery owns an attempt we can close now.
  let sql =
    // language = SQL
    #|WITH targets AS (
    #|  SELECT id, status FROM webhook_delivery
    #|  WHERE webhook_id = $1 AND status IN ('pending', 'sending')
    #|  FOR UPDATE
    #|), cancelled AS (
    #|  UPDATE webhook_delivery d
    #|  SET status = 'cancelled',
    #|      lease = NULL,
    #|      locked_at = NULL,
    #|      last_error = 'Webhook configuration changed',
    #|      completed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  FROM targets t WHERE d.id = t.id
    #|  RETURNING d.id, d.attempts, d.completed_at, d.last_error, t.status AS prior_status
    #|)
    #|UPDATE webhook_attempt a
    #|SET completed_at = d.completed_at, error = d.last_error
    #|FROM cancelled d
    #|WHERE d.prior_status = 'sending' AND a.delivery_id = d.id
    #|  AND a.attempt = d.attempts AND a.completed_at IS NULL
  ignore(tx.execute(sql, params=[id]))
}

///|
pub async fn delete_hook(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  id : Int64,
  expected : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_webhook
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND version = $3
  tx.execute(sql, params=[id, repository_id.0, expected])
}

///|
pub async fn redeliver(
  tx : @database.DbTransaction,
  hook_id : Int64,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE webhook_delivery
    #|SET
    #|  status = 'pending',
    #|  max_attempts = attempts + 5,
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  last_error = '',
    #|  completed_at = NULL
    #|WHERE id = $1
    #|  AND webhook_id = $2
    #|  AND status IN ('failed', 'succeeded', 'cancelled')
  tx.execute(sql, params=[id, hook_id])
}

///|
pub async fn deliveries(
  client : @database.Database,
  hook_id : Int64,
  page : Int64,
  lookahead : Bool,
) -> Array[Delivery] {
  let sql =
    // language = SQL
    #|SELECT d.*, e.kind, e.created_at
    #|FROM webhook_delivery d
    #|JOIN webhook_event e ON e.id = d.event_id
    #|WHERE d.webhook_id = $1
    #|ORDER BY d.id DESC
    #|LIMIT $2
    #|OFFSET $3
  client
  .query_all(sql, params=[
    hook_id,
    if lookahead {
      51L
    } else {
      50L
    },
    (page - 1L) * 50L,
  ])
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
  client : @database.Database,
  hook_id : Int64,
  id : Int64,
) -> @v1.DeliveryDetail? {
  let select_webhook_delivery_sql =
    // language = SQL
    #|SELECT e.payload
    #|FROM webhook_delivery d
    #|JOIN webhook_event e ON e.id = d.event_id
    #|WHERE d.id = $1
    #|  AND d.webhook_id = $2
  let select_webhook_attempt_sql =
    // language = SQL
    #|SELECT
    #|  attempt,
    #|  response_code,
    #|  error,
    #|  replace(started_at, ' ', 'T') || 'Z' AS started_at,
    #|  replace(completed_at, ' ', 'T') || 'Z' AS completed_at
    #|FROM webhook_attempt
    #|WHERE delivery_id = $1
    #|ORDER BY attempt
  guard client.query_opt(select_webhook_delivery_sql, params=[id, hook_id])
    is Some(row) else {
    return None
  }
  Some({
    payload: (row.get_name("payload") : String),
    attempts: client
    .query_all(select_webhook_attempt_sql, params=[id])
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
  })
}

///|
pub async fn insert_ping(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  id : Int64,
  key : String,
  payload : String,
) -> Unit {
  let insert_webhook_event_sql =
    // language = SQL
    #|INSERT INTO webhook_event (repository_id, event_key, kind, payload)
    #|VALUES ($1, $2, 'ping', $3)
    #|RETURNING id
  let delete_webhook_delivery_sql =
    // language = SQL
    #|DELETE FROM webhook_delivery
    #|WHERE event_id = $1
  let insert_webhook_delivery_sql =
    // language = SQL
    #|INSERT INTO webhook_delivery (webhook_id, event_id)
    #|VALUES ($1, $2)
  let event_id : Int64 = tx
    .query_one(insert_webhook_event_sql, params=[repository_id.0, key, payload])
    .get_name("id")
  // A test is addressed to exactly this hook, independent of its subscriptions.
  ignore(tx.execute(delete_webhook_delivery_sql, params=[event_id]))
  ignore(tx.execute(insert_webhook_delivery_sql, params=[id, event_id]))
}
