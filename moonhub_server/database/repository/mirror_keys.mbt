///|
pub async fn mirror_version(
  client : @database.Database,
  id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_mirror
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND version = $3
  client.query_opt(sql, params=[id, repository_id.0, version]).map(_ => ())
}

///|
pub async fn rotate_mirror_key(
  tx : @database.DbTransaction,
  actor_id : @domain.UserId,
  id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  creator_id = $1,
    #|  active = FALSE,
    #|  status = 'disabled',
    #|  version = version + 1,
    #|  generation = generation + 1,
    #|  attempts = 0,
    #|  last_error = '',
    #|  lease = NULL,
    #|  locked_at = NULL
    #|WHERE id = $2
    #|  AND repository_id = $3
    #|  AND version = $4
    #|RETURNING id
  tx
  .query_opt(sql, params=[actor_id.0, id, repository_id.0, version])
  .map(_ => ())
}

///|
pub async fn insert_key(
  tx : @database.DbTransaction,
  id : Int64,
  private_key : String,
  public_key : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO mirror_ssh_key (mirror_id, private_key, public_key)
    #|VALUES ($1, $2, $3)
    #|ON CONFLICT (mirror_id) DO UPDATE
    #|SET private_key = excluded.private_key,
    #|  public_key = excluded.public_key
  tx.execute(sql, params=[id, private_key, public_key])
}
