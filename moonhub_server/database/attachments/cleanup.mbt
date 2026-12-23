///|
pub async fn due_cleanup_ids(
  client : @database.Database,
) -> Array[(String, String)] {
  let sql =
    // language = SQL
    #|WITH due AS (SELECT id
    #|FROM attachment_file_garbage
    #|WHERE next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|ORDER BY next_attempt_at,id LIMIT 100 FOR UPDATE SKIP LOCKED)
    #|UPDATE attachment_file_garbage g
    #|SET next_attempt_at=to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '1 minute','YYYY-MM-DD HH24:MI:SS')
    #|FROM due WHERE g.id=due.id RETURNING g.id,g.next_attempt_at
  client
  .query_all(sql)
  .map(row => (row.get_name("id"), row.get_name("next_attempt_at")))
}

///|
pub async fn finish_cleanup(
  client : @database.Database,
  id : String,
  lease : String,
) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM attachment_file_garbage
    #|WHERE id = $1 AND next_attempt_at=$2
  ignore(client.execute(sql, params=[id, lease]))
}

///|
pub async fn retry_cleanup(
  client : @database.Database,
  message : String,
  id : String,
  lease : String,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE attachment_file_garbage
    #|SET
    #|  attempts = attempts + 1,
    #|  last_error = $1,
    #|  next_attempt_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '+1 minute',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $2 AND next_attempt_at=$3
  ignore(client.execute(sql, params=[message, id, lease]))
}
