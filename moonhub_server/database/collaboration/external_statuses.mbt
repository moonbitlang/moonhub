///|
pub struct StatusAppRow {
  id : Int64
  repository_id : @domain.RepositoryId
  slug : String
  name : String
  created_by_user_id : @domain.UserId?
  created_at : String
  revoked_at : String?
}

///|
fn decode_status_app(row : @pgclient.Row) -> StatusAppRow raise {
  {
    id: row.get_name("id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    slug: row.get_name("slug"),
    name: row.get_name("name"),
    created_by_user_id: match (row.get_name("created_by_user_id") : Int64?) {
      Some(uid) => Some(@ids.Id::new(uid))
      None => None
    },
    created_at: row.get_name("created_at"),
    revoked_at: row.get_name("revoked_at"),
  }
}

///|
pub struct CommitStatusRow {
  id : Int64
  repository_id : @domain.RepositoryId
  app_id : Int64
  app_slug : String
  app_name : String
  commit_sha : String
  context : String
  state : String
  description : String
  target_url : String
  created_at : String
  updated_at : String
  updated_at_ms : Int64
}

///|
fn decode_commit_status(row : @pgclient.Row) -> CommitStatusRow raise {
  {
    id: row.get_name("id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    app_id: row.get_name("app_id"),
    app_slug: row.get_name("app_slug"),
    app_name: row.get_name("app_name"),
    commit_sha: row.get_name("commit_sha"),
    context: row.get_name("context"),
    state: row.get_name("state"),
    description: row.get_name("description"),
    target_url: row.get_name("target_url"),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
    updated_at_ms: row.get_name("updated_at_ms"),
  }
}

///|
pub struct RequiredStatusRow {
  app_id : Int64
  app_slug : String
  app_name : String
  context : String
}

///|
fn decode_required_status(row : @pgclient.Row) -> RequiredStatusRow raise {
  {
    app_id: row.get_name("app_id"),
    app_slug: row.get_name("app_slug"),
    app_name: row.get_name("app_name"),
    context: row.get_name("context"),
  }
}

///|
pub async fn create_status_app(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  slug : String,
  name : String,
  token_hash : String,
  created_by : @domain.UserId,
) -> StatusAppRow? {
  let sql =
    // language = SQL
    #|INSERT INTO repository_status_app
    #|  (repository_id, slug, name, token_hash, created_by_user_id)
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT (repository_id, slug) DO NOTHING
    #|RETURNING id, repository_id, slug, name, created_by_user_id, created_at, revoked_at
  tx
  .query_opt(sql, params=[repository_id.0, slug, name, token_hash, created_by.0])
  .map(decode_status_app)
}

///|
pub async fn list_status_apps(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[StatusAppRow] {
  let sql =
    // language = SQL
    #|SELECT id, repository_id, slug, name, created_by_user_id, created_at, revoked_at
    #|FROM repository_status_app
    #|WHERE repository_id = $1
    #|ORDER BY (revoked_at IS NOT NULL), slug, id
  client.query_all(sql, params=[repository_id.0]).map(decode_status_app)
}

///|
pub async fn find_active_status_app_by_slug(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  slug : String,
) -> StatusAppRow? {
  let sql =
    // language = SQL
    #|SELECT id, repository_id, slug, name, created_by_user_id, created_at, revoked_at
    #|FROM repository_status_app
    #|WHERE repository_id = $1
    #|  AND slug = $2
    #|  AND revoked_at IS NULL
  tx.query_opt(sql, params=[repository_id.0, slug]).map(decode_status_app)
}

///|
pub async fn find_status_app_by_slug_read(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  slug : String,
) -> StatusAppRow? {
  let sql =
    // language = SQL
    #|SELECT id, repository_id, slug, name, created_by_user_id, created_at, revoked_at
    #|FROM repository_status_app
    #|WHERE repository_id = $1
    #|  AND slug = $2
  client.query_opt(sql, params=[repository_id.0, slug]).map(decode_status_app)
}

///|
pub async fn authenticate_status_app_by_token_hash(
  client : @database.Database,
  owner : String,
  name : String,
  token_hash : String,
) -> StatusAppRow? {
  let sql =
    // language = SQL
    #|SELECT a.id, a.repository_id, a.slug, a.name, a.created_by_user_id, a.created_at, a.revoked_at
    #|FROM repository_status_app a
    #|JOIN repository r ON r.id = a.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE n.name_key = $1
    #|  AND r.name = $2
    #|  AND r.ready = TRUE
    #|  AND a.token_hash = $3
    #|  AND a.revoked_at IS NULL
  client.query_opt(sql, params=[owner, name, token_hash]).map(decode_status_app)
}

///|
pub async fn revoke_status_app(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  app_id : Int64,
) -> StatusAppRow? {
  let sql =
    // language = SQL
    #|UPDATE repository_status_app
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND revoked_at IS NULL
    #|RETURNING id, repository_id, slug, name, created_by_user_id, created_at, revoked_at
  tx.query_opt(sql, params=[app_id, repository_id.0]).map(decode_status_app)
}

///|
pub async fn put_required_status(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  app_id : Int64,
  context : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO branch_required_status (repository_id, branch, app_id, context)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (repository_id, branch, app_id, context) DO NOTHING
  tx.execute(sql, params=[repository_id.0, branch, app_id, context])
}

///|
pub async fn clear_required_statuses(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM branch_required_status
    #|WHERE repository_id = $1
    #|  AND branch = $2
  tx.execute(sql, params=[repository_id.0, branch])
}

///|
pub async fn required_statuses(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Array[RequiredStatusRow] {
  let sql =
    // language = SQL
    #|SELECT s.app_id, a.slug AS app_slug, a.name AS app_name, s.context
    #|FROM branch_required_status s
    #|JOIN repository_status_app a ON a.id = s.app_id
    #|WHERE s.repository_id = $1
    #|  AND s.branch = $2
    #|ORDER BY a.slug, s.context
  client
  .query_all(sql, params=[repository_id.0, branch])
  .map(decode_required_status)
}

///|
pub async fn upsert_commit_status(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  app_id : Int64,
  commit_sha : String,
  context : String,
  state : String,
  description : String,
  target_url : String,
) -> CommitStatusRow {
  let sql =
    // language = SQL
    #|INSERT INTO repository_commit_status
    #|  (repository_id, app_id, commit_sha, context, state, description, target_url)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7)
    #|ON CONFLICT (repository_id, app_id, commit_sha, context) DO UPDATE
    #|SET
    #|  state = excluded.state,
    #|  description = excluded.description,
    #|  target_url = excluded.target_url,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|RETURNING id, repository_id, app_id, commit_sha, context, state, description, target_url,
    #|  created_at, updated_at,
    #|  (SELECT slug FROM repository_status_app WHERE id = app_id) AS app_slug,
    #|  (SELECT name FROM repository_status_app WHERE id = app_id) AS app_name,
    #|  (extract(epoch FROM (updated_at::timestamp AT TIME ZONE 'UTC')) * 1000)::bigint AS updated_at_ms
  decode_commit_status(
    tx.query_one(sql, params=[
      repository_id.0,
      app_id,
      commit_sha,
      context,
      state,
      description,
      target_url,
    ]),
  )
}

///|
pub async fn list_commit_statuses_for_sha(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  commit_sha : String,
) -> Array[CommitStatusRow] {
  let sql =
    // language = SQL
    #|SELECT s.id, s.repository_id, s.app_id, a.slug AS app_slug, a.name AS app_name,
    #|  s.commit_sha, s.context, s.state, s.description, s.target_url,
    #|  s.created_at, s.updated_at,
    #|  (extract(epoch FROM (s.updated_at::timestamp AT TIME ZONE 'UTC')) * 1000)::bigint AS updated_at_ms
    #|FROM repository_commit_status s
    #|JOIN repository_status_app a ON a.id = s.app_id
    #|WHERE s.repository_id = $1
    #|  AND s.commit_sha = $2
    #|ORDER BY s.context, a.slug, s.id
  client
  .query_all(sql, params=[repository_id.0, commit_sha])
  .map(decode_commit_status)
}
