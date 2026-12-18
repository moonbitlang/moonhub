///|
pub using @queries {type InvitationCredentials}

///|
pub async fn invitation_credentials(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team_id : Int64,
  invitation_id : Int64,
) -> InvitationCredentials {
  guard actor.is_site_admin else {
    raise @domain.Forbidden(message="site administrator required")
  }
  pool.with_client(client => {
    guard @queries.invitation_credentials(client, invitation_id, team_id)
      is Some(row) else {
      raise @domain.NotFound(message="active invitation email not found")
    }
    row
  })
}
