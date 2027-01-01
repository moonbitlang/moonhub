///|
fn decode_org_team(row : @pgclient.Row) -> OrgTeamSummary raise {
  {
    id: row.get_name("id"),
    organization_id: row.get_name("organization_id"),
    slug: row.get_name("slug"),
    display_name: row.get_name("display_name"),
    description: row.get_name("description"),
    member_count: row.get_name("member_count"),
    repository_count: row.get_name("repository_count"),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}

///|
let org_team_select_sql : String =
  // language = SQL
  #|SELECT
  #|  t.id,
  #|  t.organization_id,
  #|  t.slug,
  #|  t.display_name,
  #|  t.description,
  #|  (SELECT COUNT(*) FROM team_member tm WHERE tm.team_id = t.id AND tm.organization_id = t.organization_id) AS member_count,
  #|  (SELECT COUNT(*) FROM team_repository tr WHERE tr.team_id = t.id AND tr.organization_id = t.organization_id) AS repository_count,
  #|  t.created_at,
  #|  t.updated_at
  #|FROM team t

///|
pub async fn list_org_teams(
  client : @database.Database,
  organization_id : Int64,
) -> Array[OrgTeamSummary] {
  let sql =
    // language = SQL
    $|\{org_team_select_sql}
    #|WHERE t.organization_id = $1
    #|ORDER BY t.slug
  client.query_all(sql, params=[organization_id]).map(decode_org_team)
}

///|
pub async fn find_org_team(
  client : @database.Database,
  organization_id : Int64,
  slug : String,
) -> OrgTeamSummary? {
  let sql =
    // language = SQL
    $|\{org_team_select_sql}
    #|WHERE t.organization_id = $1
    #|  AND t.slug = $2
  client.query_opt(sql, params=[organization_id, slug]).map(decode_org_team)
}

///|
pub async fn find_org_team_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
  slug : String,
) -> OrgTeamSummary? {
  let sql =
    // language = SQL
    $|\{org_team_select_sql}
    #|WHERE t.organization_id = $1
    #|  AND t.slug = $2
  tx.query_opt(sql, params=[organization_id, slug]).map(decode_org_team)
}

///|
pub async fn org_team_count_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS total
    #|FROM team
    #|WHERE organization_id = $1
  tx.query_one(sql, params=[organization_id]).get_name("total")
}

///|
pub async fn insert_org_team(
  tx : @database.DbTransaction,
  organization_id : Int64,
  slug : String,
  display_name : String,
  description : String,
) -> OrgTeamSummary? {
  let sql =
    // language = SQL
    #|INSERT INTO team (organization_id, slug, display_name, description)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (organization_id, slug) DO NOTHING
    #|RETURNING id, organization_id, slug, display_name, description,
    #|  0::bigint AS member_count, 0::bigint AS repository_count,
    #|  created_at, updated_at
  tx
  .query_opt(sql, params=[organization_id, slug, display_name, description])
  .map(decode_org_team)
}

///|
pub async fn org_team_slug_taken_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
  slug : String,
  exclude_team_id : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM team
    #|WHERE organization_id = $1
    #|  AND slug = $2
    #|  AND id <> $3
  tx.query_opt(sql, params=[organization_id, slug, exclude_team_id]) is Some(_)
}

///|
pub async fn update_org_team(
  tx : @database.DbTransaction,
  team_id : Int64,
  organization_id : Int64,
  slug : String,
  display_name : String,
  description : String,
) -> OrgTeamSummary? {
  let sql =
    // language = SQL
    #|UPDATE team
    #|SET
    #|  slug = $3,
    #|  display_name = $4,
    #|  description = $5,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND organization_id = $2
    #|RETURNING id, organization_id, slug, display_name, description,
    #|  (SELECT COUNT(*) FROM team_member tm WHERE tm.team_id = team.id AND tm.organization_id = team.organization_id) AS member_count,
    #|  (SELECT COUNT(*) FROM team_repository tr WHERE tr.team_id = team.id AND tr.organization_id = team.organization_id) AS repository_count,
    #|  created_at, updated_at
  tx
  .query_opt(sql, params=[
    team_id, organization_id, slug, display_name, description,
  ])
  .map(decode_org_team)
}

///|
pub async fn delete_org_team(
  tx : @database.DbTransaction,
  team_id : Int64,
  organization_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM team
    #|WHERE id = $1
    #|  AND organization_id = $2
  tx.execute(sql, params=[team_id, organization_id])
}

///|
fn decode_org_team_member(row : @pgclient.Row) -> OrgTeamMember raise {
  {
    user_id: @ids.Id::new(row.get_name("user_id")),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    email: row.get_name("email"),
    role: row.get_name("role"),
    created_at: row.get_name("created_at"),
  }
}

///|
pub async fn list_org_team_members(
  client : @database.Database,
  team_id : Int64,
  organization_id : Int64,
) -> Array[OrgTeamMember] {
  let sql =
    // language = SQL
    #|SELECT u.id AS user_id, u.name_key, u.display_name, u.email, tm.role, tm.created_at
    #|FROM team_member tm
    #|JOIN "user" u ON u.id = tm.user_id
    #|WHERE tm.team_id = $1
    #|  AND tm.organization_id = $2
    #|ORDER BY
    #|  CASE tm.role WHEN 'maintainer' THEN 0 ELSE 1 END,
    #|  u.name_key
  client
  .query_all(sql, params=[team_id, organization_id])
  .map(decode_org_team_member)
}

///|
pub async fn org_team_member_role(
  client : @database.Database,
  team_id : Int64,
  organization_id : Int64,
  user_id : @domain.UserId,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT role
    #|FROM team_member
    #|WHERE team_id = $1
    #|  AND organization_id = $2
    #|  AND user_id = $3
  client
  .query_opt(sql, params=[team_id, organization_id, user_id.0])
  .map(row => row.get_name("role"))
}

///|
pub async fn org_team_member_role_tx(
  tx : @database.DbTransaction,
  team_id : Int64,
  organization_id : Int64,
  user_id : @domain.UserId,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT role
    #|FROM team_member
    #|WHERE team_id = $1
    #|  AND organization_id = $2
    #|  AND user_id = $3
  tx
  .query_opt(sql, params=[team_id, organization_id, user_id.0])
  .map(row => row.get_name("role"))
}

///|
pub async fn upsert_org_team_member(
  tx : @database.DbTransaction,
  team_id : Int64,
  organization_id : Int64,
  user_id : @domain.UserId,
  role : String,
) -> String {
  let sql =
    // language = SQL
    #|INSERT INTO team_member (team_id, organization_id, user_id, role)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (team_id, user_id)
    #|DO UPDATE SET role = EXCLUDED.role
    #|RETURNING created_at
  tx
  .query_one(sql, params=[team_id, organization_id, user_id.0, role])
  .get_name("created_at")
}

///|
pub async fn delete_org_team_member(
  tx : @database.DbTransaction,
  team_id : Int64,
  organization_id : Int64,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM team_member
    #|WHERE team_id = $1
    #|  AND organization_id = $2
    #|  AND user_id = $3
  tx.execute(sql, params=[team_id, organization_id, user_id.0])
}

///|
/// Transactionally enqueue a `team_membership` organization webhook event for
/// RFC 0009 flat team membership mutations (`scope = "team"`), matching the
/// delivery fanout contract of `webhook_organization_membership_change`.
pub async fn emit_org_team_membership_webhook(
  tx : @database.DbTransaction,
  organization_id : Int64,
  org_name_key : String,
  team_id : Int64,
  team_slug : String,
  team_name : String,
  user_id : @domain.UserId,
  username : String,
  role : String,
  action : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO organization_webhook_event (organization_id, repository_id, event_key, kind, payload)
    #|SELECT
    #|  $1::bigint,
    #|  NULL,
    #|  'org_team_membership:' || $1::bigint || ':' || $3::bigint || ':' || $6::bigint || ':' || $9::text || ':' || $8::text || ':' || extract(epoch FROM clock_timestamp())::text,
    #|  'team_membership',
    #|  jsonb_build_object(
    #|    'schema_version', 1,
    #|    'event', 'team_membership',
    #|    'scope', 'team',
    #|    'action', $9::text,
    #|    'organization', $2::text,
    #|    'team', jsonb_build_object(
    #|      'id', $3::bigint,
    #|      'slug', $4::text,
    #|      'name', $5::text
    #|    ),
    #|    'member', jsonb_build_object(
    #|      'id', $6::bigint,
    #|      'username', $7::text,
    #|      'role', $8::text
    #|    ),
    #|    'occurred_at', to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  )::text
    #|WHERE EXISTS (
    #|  SELECT 1
    #|  FROM organization_webhook h
    #|  WHERE h.organization_id = $1::bigint
    #|    AND h.active = TRUE
    #|    AND strpos(',' || h.events || ',', ',team_membership,') > 0
    #|)
    #|ON CONFLICT DO NOTHING
  ignore(
    tx.execute(sql, params=[
      organization_id,
      org_name_key,
      team_id,
      team_slug,
      team_name,
      user_id.0,
      username,
      role,
      action,
    ]),
  )
}

///|
fn decode_org_team_repository(row : @pgclient.Row) -> OrgTeamRepository raise {
  {
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    name: row.get_name("name"),
    visibility: row.get_name("visibility"),
    role: row.get_name("role"),
    created_at: row.get_name("created_at"),
  }
}

///|
pub async fn list_org_team_repositories(
  client : @database.Database,
  team_id : Int64,
  organization_id : Int64,
) -> Array[OrgTeamRepository] {
  let sql =
    // language = SQL
    #|SELECT r.id AS repository_id, r.name, r.visibility, tr.role, tr.created_at
    #|FROM team_repository tr
    #|JOIN repository r ON r.id = tr.repository_id
    #|WHERE tr.team_id = $1
    #|  AND tr.organization_id = $2
    #|  AND r.ready = TRUE
    #|ORDER BY r.name
  client
  .query_all(sql, params=[team_id, organization_id])
  .map(decode_org_team_repository)
}

///|
pub async fn list_repository_org_teams(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[RepositoryOrgTeamGrant] {
  let sql =
    // language = SQL
    #|SELECT t.id AS team_id, t.slug, t.display_name, tr.role, tr.created_at
    #|FROM team_repository tr
    #|JOIN team t ON t.id = tr.team_id
    #|  AND t.organization_id = tr.organization_id
    #|WHERE tr.repository_id = $1
    #|ORDER BY t.slug
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => {
    team_id: row.get_name("team_id"),
    slug: row.get_name("slug"),
    display_name: row.get_name("display_name"),
    role: row.get_name("role"),
    created_at: row.get_name("created_at"),
  })
}

///|
pub struct OrgRepositoryTarget {
  id : @domain.RepositoryId
  name : String
  visibility : String
}

///|
pub async fn find_org_repository_tx(
  tx : @database.DbTransaction,
  organization_id : Int64,
  repo_name : String,
) -> OrgRepositoryTarget? {
  let sql =
    // language = SQL
    #|SELECT r.id, r.name, r.visibility
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE n.organization_id = $1
    #|  AND r.name = $2
    #|  AND r.ready = TRUE
  tx
  .query_opt(sql, params=[organization_id, repo_name])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    name: row.get_name("name"),
    visibility: row.get_name("visibility"),
  })
}

///|
pub async fn upsert_org_team_repository(
  tx : @database.DbTransaction,
  team_id : Int64,
  organization_id : Int64,
  repository_id : @domain.RepositoryId,
  role : String,
) -> String {
  let sql =
    // language = SQL
    #|INSERT INTO team_repository (team_id, organization_id, repository_id, role)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (team_id, repository_id)
    #|DO UPDATE SET role = EXCLUDED.role
    #|RETURNING created_at
  tx
  .query_one(sql, params=[team_id, organization_id, repository_id.0, role])
  .get_name("created_at")
}

///|
pub async fn delete_org_team_repository(
  tx : @database.DbTransaction,
  team_id : Int64,
  organization_id : Int64,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM team_repository
    #|WHERE team_id = $1
    #|  AND organization_id = $2
    #|  AND repository_id = $3
  tx.execute(sql, params=[team_id, organization_id, repository_id.0])
}
