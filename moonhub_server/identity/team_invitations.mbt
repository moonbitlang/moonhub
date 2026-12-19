///|
pub async fn pending_team_invitations(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Array[PendingTeamInvitation] {
  pool.with_client(client => @queries.pending_invitations(client, actor.id))
}

///|
pub async fn accept_team_invitation(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  invitation_id : Int64,
) -> String {
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard @queries.accept_team_invitation(tx, actor.id, invitation_id)
        is Some(invitation) else {
        raise @domain.NotFound(message="pending team invitation not found")
      }
      let team_id : Int64 = invitation.team_id
      let role : String = invitation.team_role
      let _ = @queries.join_team(tx, team_id, actor.id, role)

      @queries.team_name(tx, team_id)
    })
  })
}
