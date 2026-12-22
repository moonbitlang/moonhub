///|
pub async fn due_cleanup_ids(client : @database.Database) -> Array[String] {
  // language = SQL
  let sql =
    #|SELECT id
    #|FROM attachment_file_garbage
    #|WHERE next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|LIMIT 100
  client.query_all(sql).map(row => row.get_name("id"))
}

///|
pub async fn finish_cleanup(client : @database.Database, id : String) -> Unit {
  // language = SQL
  let sql =
    #|DELETE FROM attachment_file_garbage
    #|WHERE id = $1
  ignore(client.execute(sql, params=[id]))
}

///|
pub async fn retry_cleanup(
  client : @database.Database,
  message : String,
  id : String,
) -> Unit {
  // language = SQL
  let sql =
    #|UPDATE attachment_file_garbage
    #|SET
    #|  attempts = attempts + 1,
    #|  last_error = $1,
    #|  next_attempt_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '+1 minute',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $2
  ignore(client.execute(sql, params=[message, id]))
}
