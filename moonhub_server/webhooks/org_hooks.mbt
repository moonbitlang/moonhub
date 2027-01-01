///|
pub async fn list_org_hooks(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
) -> Array[Hook] {
  guard @identity.can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(message="organization owner or admin required")
  }
  @queries.list_team_hooks(pool, team.id)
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
    guard @queries.team_hook_count(tx, team.id) < 20L else {
      raise @domain.BadRequest(message="at most 20 webhooks per organization")
    }
    @queries.insert_team_hook(
      tx,
      team.id,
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
pub async fn delete_org_hook(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  id : Int64,
  expected : Int64,
) -> Unit {
  pool.with_transaction(tx => {
    tx.lock(Namespace(team.name_key))
    guard @identity.can_manage_team_tx(tx, actor, team.id) else {
      raise @domain.Forbidden(message="organization owner or admin required")
    }
    guard @queries.delete_team_hook(tx, team.id, id, expected) == 1 else {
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
  guard @identity.can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(message="organization owner or admin required")
  }
  @queries.list_team_deliveries(pool, team.id, hook_id)
}
