///|
pub async fn protect_main(
  client : @database.Database,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO branch_rule (repository_id, branch)
    #|VALUES ($1, 'main')
  client.execute(sql, params=[scope_id.0])
}

///|
pub struct AuditEntriesRow {
  kind : String
  actor_id : Int64
}

///|
pub async fn audit_entries(
  client : @database.Database,
  scope_id : @ids.RepositoryId,
) -> Array[AuditEntriesRow] {
  let sql =
    // language = SQL
    #|SELECT kind, actor_id
    #|FROM repository_audit
    #|WHERE repository_id = $1
    #|ORDER BY id
  client
  .query_all(sql, params=[scope_id.0])
  .map(row => {
    kind: row.get_name("kind"),
    actor_id: row.get_name("actor_id"),
  })
}

///|
pub async fn delete_demo(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository
    #|WHERE name = 'demo'
  client.execute(sql)
}

///|
pub async fn seed_demo(client : @database.Database) -> Int32 {
  client.execute(insert_repository_sql)
}

///|
pub struct DeletedDeployKeyRow {
  repository_id : Int64?
  revoked_at : String?
}

///|
pub async fn deleted_deploy_key(
  client : @database.Database,
  deleted_id : Int64,
) -> DeletedDeployKeyRow {
  let sql =
    // language = SQL
    #|SELECT repository_id, revoked_at
    #|FROM repository_deploy_key
    #|WHERE id = $1
  let row = client.query_one(sql, params=[deleted_id])
  {
    repository_id: row.get_name("repository_id"),
    revoked_at: row.get_name("revoked_at"),
  }
}

///|
pub async fn add_bob_to_alice(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_collaborator (repository_id, user_id, role)
    #|SELECT id, 2, 'write'
    #|FROM repository
    #|WHERE namespace_id = 1
    #|ON CONFLICT (repository_id, user_id) DO UPDATE SET role = 'write'
  client.execute(sql)
}

///|
pub async fn mark_demo_unready(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET ready = FALSE
    #|WHERE name = 'demo'
  client.execute(sql)
}

///|
pub async fn mark_demo_ready(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET ready = TRUE
    #|WHERE name = 'demo'
  client.execute(sql)
}

///|
pub async fn revoke_ssh_key(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE ssh_key
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
  client.execute(sql, params=[id])
}
