///|
pub using @queries {type UserProfile}

///|
pub async fn user_profile(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> UserProfile {
  pool.with_client(client => {
    let row = @queries.user_profile(client, actor.id)

    guard row is Some(row) else {
      raise @domain.NotFound(message="account not found")
    }
    row
  })
}

///|
pub async fn update_profile(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  display_name : String,
  time_zone : String?,
) -> Unit {
  guard valid_display_time_zone(time_zone) else {
    raise @domain.BadRequest(message="Choose a valid display time zone.")
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      let changed = @queries.set_display_name(tx, display_name, actor.id)

      guard changed == 1 else {
        raise @domain.NotFound(message="account not found")
      }
      let _ = @queries.set_time_zone(tx, actor.id, time_zone.unwrap_or(""))

      // The personal namespace of an account carries its display name.
      let _ = @queries.rename_personal_namespace(
        tx,
        display_name,
        actor.name_key,
      )
    })
  })
}
