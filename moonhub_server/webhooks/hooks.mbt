///|
#derive(ToJson)
priv struct PingEvent {
  schema_version : Int32
  event : String
  action : String
  repository : @database.WebhookRepository
  sender : @database.WebhookSender
}

///|
pub using @queries {type Hook, type Delivery, type Event, event_kinds}

///|
pub fn parse_events(names : Array[String]) -> Array[Event] raise {
  guard names.length() <= event_kinds.length() &&
    @queries.parse_events(names) is Some(events) else {
    raise @domain.BadRequest(
      message="select at least one supported webhook event",
    )
  }
  events
}

///|
pub async fn require_manager(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> @repository.RepositoryScope {
  let scope = @repository.repository_scope(pool, actor, repo)
  @repository.authorize_repository(pool, actor, repo, Write)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="repository owner or admin required")
  }
  scope
}

///|
pub async fn list_hooks(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[Hook] {
  let scope = require_manager(pool, actor, repo)
  @queries.list_hooks(pool, scope.id)
}

///|
pub async fn get_hook(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
) -> Hook {
  guard list_hooks(pool, actor, repo).iter().find_first(h => h.id == id)
    is Some(hook) else {
    raise @domain.NotFound(message="webhook not found")
  }
  hook
}

///|
pub async fn save_hook(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
  expected : Int64,
  url : String,
  secret : String,
  events : Array[Event],
  active : Bool,
  policy : Policy,
) -> Int64 {
  let scope = require_manager(pool, actor, repo)
  ignore(parse_target(url, policy))
  guard !events.is_empty() &&
    events.length() <= event_kinds.length() &&
    events.all(kind => event_kinds.contains(kind)) else {
    raise @domain.BadRequest(
      message="select at least one supported webhook event",
    )
  }
  guard (id != 0L && secret.is_empty()) ||
    (
      secret.length() >= 16 &&
      secret.length() <= 256 &&
      secret.iter().all(ch => ch.to_int() >= 33 && ch.to_int() <= 126)
    ) else {
    raise @domain.BadRequest(
      message="signing secret must be 16-256 printable ASCII characters without spaces",
    )
  }
  let selected = event_kinds.filter(kind => events.contains(kind))
  pool.with_transaction(tx => {
    lock_hook_settings(tx, actor, scope)
    let hook_id = if id == 0L {
      guard @queries.hook_count(tx, scope.id) < 20L else {
        raise @domain.BadRequest(message="at most 20 webhooks per repository")
      }
      @queries.insert_hook(
        tx,
        scope.id,
        actor.id,
        url,
        secret,
        selected,
        active,
      )
    } else {
      let changed = @queries.update_hook(
        tx,
        scope.id,
        actor.id,
        url,
        secret,
        selected,
        active,
        id,
        expected,
      )

      guard changed == 1 else {
        raise @domain.BadRequest(
          message="webhook changed or was removed; reload before saving",
        )
      }
      @queries.cancel_deliveries(tx, id)

      id
    }
    @repo_db.record_audit(
      tx,
      scope.id,
      actor.id,
      "webhook_saved",
      hook_id.to_string(),
    )

    hook_id
  })
}

///|
pub async fn delete_hook(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
  expected : Int64,
) -> Unit {
  let scope = require_manager(pool, actor, repo)
  pool.with_transaction(tx => {
    lock_hook_settings(tx, actor, scope)
    guard @queries.delete_hook(tx, scope.id, id, expected) == 1 else {
      raise @domain.BadRequest(
        message="webhook changed or was removed; reload before deleting",
      )
    }
    @repo_db.record_audit(
      tx,
      scope.id,
      actor.id,
      "webhook_deleted",
      id.to_string(),
    )
  })
}

///|
pub async fn deliveries(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  hook_id : Int64,
  page~ : Int64 = 1L,
  lookahead~ : Bool = false,
) -> Array[Delivery] {
  ignore(get_hook(pool, actor, repo, hook_id))
  guard page >= 1L && page <= @domain.max_page else {
    raise @domain.BadRequest(message="invalid delivery page")
  }
  @queries.deliveries(pool, hook_id, page, lookahead)
}

///|
pub async fn delivery_detail(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  hook_id : Int64,
  id : Int64,
) -> @v1.DeliveryDetail {
  ignore(get_hook(pool, actor, repo, hook_id))
  guard @queries.delivery_detail(pool, hook_id, id) is Some(result) else {
    raise @domain.NotFound(message="delivery not found")
  }
  result
}

///|
pub async fn redeliver(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  hook_id : Int64,
  id : Int64,
) -> Unit {
  let scope = require_manager(pool, actor, repo)
  let hook = get_hook(pool, actor, repo, hook_id)
  guard hook.active else {
    raise @domain.BadRequest(message="enable the webhook before redelivery")
  }
  pool.with_transaction(tx => {
    lock_hook_settings(tx, actor, scope)
    guard @queries.redeliver(tx, hook_id, id) == 1 else {
      raise @domain.BadRequest(
        message="delivery is pending, sending or missing",
      )
    }
    @repo_db.record_audit(
      tx,
      scope.id,
      actor.id,
      "webhook_redeliver",
      id.to_string(),
    )
  })
}

///|
pub async fn ping(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
) -> Unit {
  let scope = require_manager(pool, actor, repo)
  let hook = get_hook(pool, actor, repo, id)
  guard hook.active else {
    raise @domain.BadRequest(message="enable the webhook before sending a test")
  }
  pool.with_transaction(tx => {
    lock_hook_settings(tx, actor, scope)
    @queries.insert_ping(
      tx,
      scope.id,
      id,
      "ping:" + @identity.random_hex(16),
      (
        ToJson::to_json(PingEvent::{
          schema_version: 1,
          event: "ping",
          action: "ping",
          repository: @database.WebhookRepository::{
            id: scope.id.to_string(),
            full_name: repo.path(),
          },
          sender: @database.WebhookSender::{
            kind: None,
            id: actor.id.to_string(),
            username: Some(actor.name_key),
          },
        }) : Json).stringify(),
    )
  })
}

///|
async fn lock_hook_settings(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
) -> Unit {
  let current = @repository.repository_scope_tx(
    tx,
    actor,
    scope.repo,
    operation=Write,
  )
  guard current.id == scope.id &&
    @identity.can_manage_team_tx(tx, actor, current.team_id) else {
    raise @domain.Forbidden(message="repository owner or admin required")
  }
  tx.lock(HookSet(current.id.0))
}
