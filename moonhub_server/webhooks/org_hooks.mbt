///|
fn require_org_id(team : @identity.TeamSummary) -> Int64 raise {
  guard team.kind == "org" && team.organization_id is Some(org_id) else {
    raise @domain.BadRequest(message="organization required")
  }
  org_id
}

///|
pub async fn list_org_hooks(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
) -> Array[Hook] {
  let org_id = require_org_id(team)
  guard @identity.can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(message="organization owner or admin required")
  }
  @queries.list_team_hooks(pool, org_id)
}

///|
pub async fn create_org_hook(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  url : String,
  secret : String,
  events : Array[Event],
  active : Bool,
  policy : Policy,
) -> Hook {
  let org_id = require_org_id(team)
  guard @identity.can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(message="organization owner or admin required")
  }
  ignore(parse_target(url, policy))
  guard !events.is_empty() &&
    events.length() <= event_kinds.length() &&
    events.all(kind => event_kinds.contains(kind)) else {
    raise @domain.BadRequest(
      message="select at least one supported webhook event",
    )
  }
  guard secret.length() >= 16 &&
    secret.length() <= 256 &&
    secret.iter().all(ch => ch.to_int() >= 33 && ch.to_int() <= 126) else {
    raise @domain.BadRequest(
      message="signing secret must be 16-256 printable ASCII characters without spaces",
    )
  }
  let selected = event_kinds.filter(kind => events.contains(kind))
  let id = pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    guard @identity.can_manage_team_tx(tx, actor, team.id) else {
      raise @domain.Forbidden(message="organization owner or admin required")
    }
    guard @queries.team_hook_count(tx, org_id) < 20L else {
      raise @domain.BadRequest(message="at most 20 webhooks per organization")
    }
    @queries.insert_team_hook(
      tx,
      org_id,
      actor.id,
      url,
      secret,
      selected,
      active,
    )
  })
  { id, url, events: selected, active, version: 1L, }
}

///|
#derive(ToJson)
priv struct OrgPingEvent {
  schema_version : Int32
  event : String
  action : String
  organization : String
  sender : @database.WebhookSender
}

///|
pub async fn update_org_hook(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  id : Int64,
  expected : Int64,
  url : String,
  secret : String,
  events : Array[Event],
  active : Bool,
  policy : Policy,
) -> Hook {
  let org_id = require_org_id(team)
  guard @identity.can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(message="organization owner or admin required")
  }
  ignore(parse_target(url, policy))
  guard !events.is_empty() &&
    events.length() <= event_kinds.length() &&
    events.all(kind => event_kinds.contains(kind)) else {
    raise @domain.BadRequest(
      message="select at least one supported webhook event",
    )
  }
  guard secret.is_empty() ||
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
    tx.lock(Namespace(team.name_key))
    guard @identity.can_manage_team_tx(tx, actor, team.id) else {
      raise @domain.Forbidden(message="organization owner or admin required")
    }
    guard @queries.update_team_hook(
        tx,
        org_id,
        actor.id,
        url,
        secret,
        selected,
        active,
        id,
        expected,
      ) ==
      1 else {
      raise @domain.BadRequest(
        message="organization webhook changed or was removed; reload before saving",
      )
    }
    @queries.cancel_team_deliveries(tx, id)
    { id, url, events: selected, active, version: expected + 1L, }
  })
}

///|
pub async fn ping_org_hook(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  id : Int64,
) -> Unit {
  let org_id = require_org_id(team)
  pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    guard @identity.can_manage_team_tx(tx, actor, team.id) else {
      raise @domain.Forbidden(message="organization owner or admin required")
    }
    guard @queries.get_team_hook(tx, org_id, id) is Some(hook) else {
      raise @domain.NotFound(message="organization webhook not found")
    }
    guard hook.active else {
      raise @domain.BadRequest(
        message="enable the webhook before sending a test",
      )
    }
    @queries.insert_team_ping(
      tx,
      org_id,
      id,
      "org-ping:" + @identity.random_hex(16),
      (
        ToJson::to_json(OrgPingEvent::{
          schema_version: 1,
          event: "ping",
          action: "ping",
          organization: team.name_key,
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
pub async fn redeliver_org_delivery(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  hook_id : Int64,
  delivery_id : Int64,
) -> Unit {
  let org_id = require_org_id(team)
  pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    guard @identity.can_manage_team_tx(tx, actor, team.id) else {
      raise @domain.Forbidden(message="organization owner or admin required")
    }
    guard @queries.get_team_hook(tx, org_id, hook_id) is Some(hook) else {
      raise @domain.NotFound(message="organization webhook not found")
    }
    guard hook.active else {
      raise @domain.BadRequest(message="enable the webhook before redelivery")
    }
    guard @queries.redeliver_team_delivery(tx, hook_id, delivery_id) == 1 else {
      raise @domain.BadRequest(
        message="delivery is pending, sending or missing",
      )
    }
  })
}

///|
pub async fn delete_org_hook(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  id : Int64,
  expected : Int64,
) -> Unit {
  let org_id = require_org_id(team)
  pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    guard @identity.can_manage_team_tx(tx, actor, team.id) else {
      raise @domain.Forbidden(message="organization owner or admin required")
    }
    guard @queries.delete_team_hook(tx, org_id, id, expected) == 1 else {
      raise @domain.NotFound(
        message="organization webhook not found or version changed",
      )
    }
  })
}

///|
pub async fn list_org_deliveries(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  hook_id : Int64,
) -> Array[Delivery] {
  let org_id = require_org_id(team)
  guard @identity.can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(message="organization owner or admin required")
  }
  @queries.list_team_deliveries(pool, org_id, hook_id)
}
