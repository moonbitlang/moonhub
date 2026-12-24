///|
pub async fn pending_team_invitations(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Array[PendingTeamInvitation] {
  @queries.pending_invitations(pool, actor.id)
}

///|
pub async fn accept_team_invitation(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  invitation_id : Int64,
) -> String {
  pool.with_transaction(tx => {
    guard @queries.accept_team_invitation(tx, actor.id, invitation_id)
      is Some(invitation) else {
      raise @domain.NotFound(message="pending team invitation not found")
    }
    @outbox.invalidate_invitations(tx, [invitation_id])
    let team_id : Int64 = invitation.team_id
    let role : String = invitation.team_role
    let _ = @queries.join_team(tx, team_id, actor.id, role)

    @queries.team_name(tx, team_id)
  })
}
