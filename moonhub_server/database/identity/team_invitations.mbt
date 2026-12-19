///|
pub async fn pending_invitations(
  client : @database.DbClient,
  user_id : @domain.UserId,
) -> Array[PendingTeamInvitation] {
  client
  .query_all(
    (
      #|SELECT i.id, t.name_key, t.display_name, i.team_role
      #|FROM invitation AS i JOIN team AS t ON t.id = i.team_id
      #|WHERE i.invited_user_id = ? AND i.status = 'sent'
      #|  AND i.expires_at > datetime('now') AND t.kind = 'org'
      #|ORDER BY i.id DESC
    ),
    params=[user_id],
  )
  .map(row => {
    id: row.get_name("id"),
    team_name_key: row.get_name("name_key"),
    team_display_name: row.get_name("display_name"),
    role: row.get_name("team_role"),
  })
}

///|
pub struct Membership {
  team_id : Int64
  team_role : String
}

///|
pub async fn accept_team_invitation(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  invitation_id : Int64,
) -> Membership? {
  tx
  .query_opt(
    (
      #|UPDATE invitation
      #|SET status = 'accepted', accepted_at = datetime('now'), accepted_user_id = ?
      #|WHERE id = ? AND invited_user_id = ? AND status = 'sent'
      #|  AND expires_at > datetime('now')
      #|  AND EXISTS (SELECT 1 FROM team WHERE team.id = invitation.team_id AND kind = 'org')
      #|RETURNING team_id, team_role
    ),
    params=[user_id, invitation_id, user_id],
  )
  .map(row => {
    team_id: row.get_name("team_id"),
    team_role: row.get_name("team_role"),
  })
}

///|
pub async fn join_team(
  tx : @database.DbTransaction,
  team_id : Int64,
  user_id : @domain.UserId,
  role : String,
) -> Int32 {
  tx.execute(
    (
      #|INSERT INTO team_member (team_id, user_id, role) VALUES (?, ?, ?)
      #|ON CONFLICT (team_id, user_id) DO NOTHING
    ),
    params=[team_id, user_id, role],
  )
}

///|
pub async fn team_name(tx : @database.DbTransaction, team_id : Int64) -> String {
  let row = tx.query_one("SELECT name_key FROM team WHERE id = ?", params=[
    team_id,
  ])
  row.get_name("name_key")
}
