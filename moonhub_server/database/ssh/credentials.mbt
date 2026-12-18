///|
pub struct DeployBinding {
  id : @domain.RepositoryId
  team_id : Int64
  repo : @domain.RepoId
  write_access : Bool
}

///|
pub async fn deploy_key_binding(
  client : @database.DbClient,
  key_id : Int64,
) -> DeployBinding {
  let row = client.query_opt(
    (
      #|SELECT r.id, r.team_id, t.name_key AS owner, r.name, k.write_access
      #|FROM repository_deploy_key k JOIN repository r ON r.id = k.repository_id
      #|JOIN team t ON t.id = r.team_id
      #|WHERE k.id = ? AND k.revoked_at IS NULL AND r.ready = 1
    ),
    params=[key_id],
  )
  guard row is Some(row) else {
    raise @domain.Unauthorized(message="SSH key is not authorized")
  }
  {
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    repo: { owner: row.get_name("owner"), name: row.get_name("name"), },
    write_access: row.get_name("write_access"),
  }
}
