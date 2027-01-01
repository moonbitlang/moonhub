///|
pub struct DeployBinding {
  id : @domain.RepositoryId
  team_id : Int64
  repo : @domain.RepoId
  write_access : Bool
}

///|
pub async fn deploy_key_binding(
  client : @database.Database,
  key_id : Int64,
) -> DeployBinding? {
  let sql =
    // language = SQL
    #|SELECT r.id, r.namespace_id AS team_id, n.name_key AS owner, r.name,
    #|  k.write_access
    #|FROM repository_deploy_key k
    #|JOIN repository r ON r.id = k.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE k.id = $1
    #|  AND k.revoked_at IS NULL
    #|  AND r.ready = TRUE
  let row = client.query_opt(sql, params=[key_id])
  guard row is Some(row) else { return None }
  Some({
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
    repo: { owner: row.get_name("owner"), name: row.get_name("name"), },
    write_access: row.get_name("write_access"),
  })
}
