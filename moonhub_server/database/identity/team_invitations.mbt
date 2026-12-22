///|
pub async fn pending_invitations(
  client : @database.Database,
  user_id : @domain.UserId,
) -> Array[PendingTeamInvitation] {
  let sql =
    // language = SQL
    #|SELECT i.id, t.name_key, t.display_name, i.team_role
    #|FROM invitation AS i
    #|JOIN team AS t ON t.id = i.team_id
    #|WHERE i.invited_user_id = $1
    #|  AND i.status = 'sent'
    #|  AND i.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND t.kind = 'org'
    #|ORDER BY i.id DESC
  client
  .query_all(sql, params=[user_id.0])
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
  let sql =
    // language = SQL
    #|UPDATE invitation
    #|SET
    #|  status = 'accepted',
    #|  accepted_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  accepted_user_id = $1
    #|WHERE id = $2
    #|  AND invited_user_id = $3
    #|  AND status = 'sent'
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND EXISTS (
    #|    SELECT 1
    #|    FROM team
    #|    WHERE team.id = invitation.team_id
    #|      AND kind = 'org'
    #|  )
    #|RETURNING team_id, team_role
  tx
  .query_opt(sql, params=[user_id.0, invitation_id, user_id.0])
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
  let sql =
    // language = SQL
    #|INSERT INTO team_member (team_id, user_id, role)
    #|VALUES ($1, $2, $3)
    #|ON CONFLICT (team_id, user_id) DO NOTHING
  tx.execute(sql, params=[team_id, user_id.0, role])
}

///|
pub async fn team_name(tx : @database.DbTransaction, team_id : Int64) -> String {
  let sql =
    // language = SQL
    #|SELECT name_key
    #|FROM team
    #|WHERE id = $1
  let row = tx.query_one(sql, params=[team_id])
  row.get_name("name_key")
}
