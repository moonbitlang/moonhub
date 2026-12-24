///|
pub struct ManagedKey {
  id : Int64
  name_key : String
  title : String
  fingerprint : String
  last_used_at : String?
  revoked_at : String?
}

///|
pub async fn list_managed_keys(
  client : @database.Database,
  user : String,
) -> Array[ManagedKey] {
  let sql =
    // language = SQL
    #|SELECT
    #|  ssh_key.id,
    #|  "user".name_key,
    #|  ssh_key.title,
    #|  ssh_key.fingerprint,
    #|  ssh_key.last_used_at,
    #|  ssh_key.revoked_at
    #|FROM ssh_key
    #|JOIN "user" ON "user".id = ssh_key.user_id
    #|WHERE $1 = ''
    #|  OR "user".name_key = $2
    #|ORDER BY ssh_key.id
  client
  .query_all(sql, params=[user, user])
  .map(row => {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    title: row.get_name("title"),
    fingerprint: row.get_name("fingerprint"),
    last_used_at: row.get_name("last_used_at"),
    revoked_at: row.get_name("revoked_at"),
  })
}

///|
pub async fn admin_revoke_key(
  client : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE ssh_key
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND revoked_at IS NULL
  lock_key(client, id, deploy=false)
  client.execute(sql, params=[id])
}
