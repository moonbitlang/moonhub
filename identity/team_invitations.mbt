///|
pub fn pending_team_invitations(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Array[PendingTeamInvitation] raise {
  pool.with_client(client => {
    client
    .query_all(
      (
        #|SELECT i.id, t.name_key, t.display_name, i.team_role
        #|FROM invitation AS i JOIN team AS t ON t.id = i.team_id
        #|WHERE i.invited_user_id = ? AND i.status = 'sent'
        #|  AND i.expires_at > datetime('now') AND t.kind = 'org'
        #|ORDER BY i.id DESC
      ),
      params=[actor.id],
    )
    .map(row => {
      id: row.get_name("id"),
      team_name_key: row.get_name("name_key"),
      team_display_name: row.get_name("display_name"),
      role: row.get_name("team_role"),
    })
  })
}

///|
pub fn accept_team_invitation(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  invitation_id : Int64,
) -> String raise {
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard tx.query_opt(
          (
            #|UPDATE invitation
            #|SET status = 'accepted', accepted_at = datetime('now'), accepted_user_id = ?
            #|WHERE id = ? AND invited_user_id = ? AND status = 'sent'
            #|  AND expires_at > datetime('now')
            #|  AND EXISTS (SELECT 1 FROM team WHERE team.id = invitation.team_id AND kind = 'org')
            #|RETURNING team_id, team_role
          ),
          params=[actor.id, invitation_id, actor.id],
        )
        is Some(invitation) else {
        raise @domain.NotFound(message="pending team invitation not found")
      }
      let team_id : Int64 = invitation.get_name("team_id")
      let role : String = invitation.get_name("team_role")
      let _ = tx.execute(
        (
          #|INSERT INTO team_member (team_id, user_id, role) VALUES (?, ?, ?)
          #|ON CONFLICT (team_id, user_id) DO NOTHING
        ),
        params=[team_id, actor.id, role],
      )
      tx
      .query_one("SELECT name_key FROM team WHERE id = ?", params=[team_id])
      .get_name("name_key")
    })
  })
}
