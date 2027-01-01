///|
pub async fn fork_pr_check_policy(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT fork_pr_check_policy
    #|FROM repository
    #|WHERE id = $1
  client
  .query_one(sql, params=[repository_id.0])
  .get_name("fork_pr_check_policy")
}

///|
pub async fn fork_pr_check_policy_tx(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT fork_pr_check_policy
    #|FROM repository
    #|WHERE id = $1
  tx.query_one(sql, params=[repository_id.0]).get_name("fork_pr_check_policy")
}

///|
pub async fn set_fork_pr_check_policy(
  tx : @database.DbTransaction,
  policy : String,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET fork_pr_check_policy = $1
    #|WHERE id = $2
  let updated = tx.execute(sql, params=[policy, repository_id.0])
  let wake_sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET checks_poll_after = 0
    #|WHERE repository_id = $1
    #|  AND source_repository_id IS NOT NULL
    #|  AND status = 'open'
  ignore(tx.execute(wake_sql, params=[repository_id.0]))
  updated
}

///|
pub async fn fork_source_repository_id(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> @domain.RepositoryId? {
  let sql =
    // language = SQL
    #|SELECT fork_source_repository_id
    #|FROM repository
    #|WHERE id = $1
  match
    (
      client
      .query_one(sql, params=[repository_id.0])
      .get_name("fork_source_repository_id") : Int64?) {
    Some(id) => Some(@ids.Id::new(id))
    None => None
  }
}

///|
pub async fn repository_repo_id(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> @domain.RepoId? {
  let sql =
    // language = SQL
    #|SELECT n.name_key AS owner, r.name
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.id = $1 AND r.ready = TRUE
  client
  .query_opt(sql, params=[repository_id.0])
  .map(row => { owner: row.get_name("owner"), name: row.get_name("name"), })
}

///|
pub async fn insert_fork_repository(
  tx : @database.DbTransaction,
  namespace_id : Int64,
  name : String,
  visibility : String,
  default_branch : String,
  fork_source_id : @domain.RepositoryId,
) -> @domain.RepositoryId? {
  let sql =
    // language = SQL
    #|INSERT INTO repository
    #|  (namespace_id, name, visibility, default_branch, ready, fork_source_repository_id)
    #|VALUES ($1, $2, $3, $4, TRUE, $5)
    #|ON CONFLICT (namespace_id, name) DO NOTHING
    #|RETURNING id
  tx
  .query_opt(sql, params=[
    namespace_id,
    name,
    visibility,
    default_branch,
    fork_source_id.0,
  ])
  .map(row => @ids.Id::new(row.get_name("id")))
}
