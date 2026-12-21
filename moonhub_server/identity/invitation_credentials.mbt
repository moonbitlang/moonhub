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
  guard @queries.invitation_credentials(pool, invitation_id, team_id)
    is Some(row) else {
    raise @domain.NotFound(message="active invitation email not found")
  }
  row
}
