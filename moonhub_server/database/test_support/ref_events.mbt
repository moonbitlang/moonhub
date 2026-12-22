///|
pub struct RefEvent {
  reference : String
  commit_sha : String
  state : String
  error : String
}

///|
pub async fn ref_events(
  pool : @database.Database,
  repository_id : @ids.RepositoryId,
) -> Array[RefEvent] {
  let sql =
    // language = SQL
    #|SELECT reference, new_sha, state,
    #|  last_error
    #|FROM repository_ref_event
    #|WHERE repository_id = $1
    #|ORDER BY id DESC
    #|LIMIT 10
  pool
  .query_all(sql, params=[repository_id.0])
  .map(row => {
    reference: row.get_name("reference"),
    commit_sha: row.get_name("new_sha"),
    state: row.get_name("state"),
    error: row.get_name("last_error"),
  })
}
