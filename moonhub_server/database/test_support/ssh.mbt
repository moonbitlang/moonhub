///|
pub async fn protect_main(
  client : @database.DbClient,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  client.execute(
    "INSERT INTO branch_rule (repository_id, branch) VALUES (?, 'main')",
    params=[scope_id],
  )
}

///|
pub struct AuditEntriesRow {
  kind : String
  actor_id : Int64
}

///|
pub async fn audit_entries(
  client : @database.DbClient,
  scope_id : @ids.RepositoryId,
) -> Array[AuditEntriesRow] {
  client
  .query_all(
    "SELECT kind, actor_id FROM repository_audit WHERE repository_id = ? ORDER BY id",
    params=[scope_id],
  )
  .map(row => {
    kind: row.get_name("kind"),
    actor_id: row.get_name("actor_id"),
  })
}

///|
pub async fn delete_demo(client : @database.DbClient) -> Int32 {
  client.execute("DELETE FROM repository WHERE name = 'demo'")
}

///|
pub async fn seed_demo(client : @database.DbClient) -> Int32 {
  client.execute("INSERT INTO repository (team_id, name) VALUES (1, 'demo')")
}

///|
pub struct DeletedDeployKeyRow {
  repository_id : Int64?
  revoked_at : String?
}

///|
pub async fn deleted_deploy_key(
  client : @database.DbClient,
  deleted_id : Int64,
) -> DeletedDeployKeyRow {
  let row = client.query_one(
    "SELECT repository_id, revoked_at FROM repository_deploy_key WHERE id = ?",
    params=[deleted_id],
  )
  {
    repository_id: row.get_name("repository_id"),
    revoked_at: row.get_name("revoked_at"),
  }
}

///|
pub async fn add_bob_to_alice(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO team_member (team_id, user_id, role) VALUES (1, 2, 'member')",
  )
}

///|
pub async fn mark_demo_unready(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET ready = 0 WHERE name = 'demo'")
}

///|
pub async fn mark_demo_ready(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET ready = 1 WHERE name = 'demo'")
}

///|
pub async fn revoke_ssh_key(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "UPDATE ssh_key SET revoked_at = datetime('now') WHERE id = ?",
    params=[id],
  )
}
