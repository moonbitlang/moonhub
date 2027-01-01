///|
pub async fn delegation_target(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  owner : String,
  name : String,
  admin : Bool,
  permission : String,
) -> @domain.RepositoryId? {
  let sql =
    // language = SQL
    #|SELECT r.id
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|LEFT JOIN organization o ON o.id = n.organization_id
    #|LEFT JOIN organization_member m ON m.organization_id = n.organization_id
    #|  AND m.user_id = $1
    #|LEFT JOIN repository_collaborator rc ON rc.repository_id = r.id
    #|  AND rc.user_id = $2
    #|WHERE n.name_key = $3
    #|  AND r.name = $4
    #|  AND r.ready = TRUE
    #|  AND (
    #|    $5
    #|    OR (n.kind = 'user' AND n.user_id = $1)
    #|    OR m.role IN ('owner', 'admin')
    #|    OR (m.role = 'member' AND o.default_repo_permission = 'write')
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM team_member tm
    #|      JOIN team_repository tr
    #|        ON tr.team_id = tm.team_id
    #|       AND tr.organization_id = tm.organization_id
    #|      WHERE tm.organization_id = n.organization_id
    #|        AND tm.user_id = $1
    #|        AND tr.repository_id = r.id
    #|        AND tr.role IN ('write', 'maintain')
    #|    )
    #|    OR rc.role IN ('write', 'maintain')
    #|    OR (
    #|      $6 = 'read'
    #|      AND (
    #|        (m.role = 'member' AND o.default_repo_permission = 'read')
    #|        OR EXISTS (
    #|          SELECT 1
    #|          FROM team_member tm
    #|          JOIN team_repository tr
    #|            ON tr.team_id = tm.team_id
    #|           AND tr.organization_id = tm.organization_id
    #|          WHERE tm.organization_id = n.organization_id
    #|            AND tm.user_id = $1
    #|            AND tr.repository_id = r.id
    #|            AND tr.role = 'read'
    #|        )
    #|        OR rc.role = 'read'
    #|        OR r.visibility = 'public'
    #|      )
    #|    )
    #|  )
  tx
  .query_opt(sql, params=[user_id.0, user_id.0, owner, name, admin, permission])
  .map(row => @ids.Id::new(row.get_name("id")))
}

///|
pub async fn requested_expiry(
  tx : @database.DbTransaction,
  minutes : Int64,
) -> String {
  let sql =
    // language = SQL
    #|SELECT
    #|  to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + $1::bigint * interval '1 minute',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  ) AS expiry
  let row = tx.query_one(sql, params=[minutes])
  row.get_name("expiry")
}

///|
pub async fn insert_repository_token(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  name : String,
  token_hash : String,
  permission : String,
  expires_at : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO access_token (user_id, name, token_hash, permission, expires_at)
    #|VALUES ($1, $2, $3, $4, $5)
    #|RETURNING id
  let row = tx.query_one(sql, params=[
    user_id.0,
    name,
    token_hash,
    permission,
    expires_at,
  ])
  row.get_name("id")
}

///|
pub async fn record_delegation(
  tx : @database.DbTransaction,
  id : Int64,
  parent_id : Int64,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO delegated_access_token (token_id, parent_token_id, repository_id)
    #|VALUES ($1, $2, $3)
  tx.execute(sql, params=[id, parent_id, repository_id.0])
}

///|
pub async fn matches_repository(
  reader : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
  owner : String,
  name : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT r.id
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.id = $1
    #|  AND n.name_key = $2
    #|  AND r.name = $3
    #|  AND r.ready = TRUE
  reader.query_opt(sql, params=[repository_id.0, owner, name]) is Some(_)
}
