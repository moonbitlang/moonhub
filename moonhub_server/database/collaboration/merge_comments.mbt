///|
pub struct Comment {
  actor_id : @domain.UserId?
  kind : String
  version : Int64
  body : String
}

///|
fn decode_comment(row : @pgclient.Row) -> Comment raise {
  {
    actor_id: match (row.get_name("actor_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    kind: row.get_name("kind"),
    version: row.get_name("version"),
    body: row.get_name("body"),
  }
}

///|
pub async fn comment(
  tx : @database.DbTransaction,
  comment_id : Int64,
  merge_id : Int64,
) -> Comment? {
  let sql =
    // language = SQL
    #|SELECT actor_id, kind, version, body
    #|FROM merge_activity
    #|WHERE id = $1
    #|  AND merge_request_id = $2
  tx.query_opt(sql, params=[comment_id, merge_id]).map(decode_comment)
}

///|
pub async fn replace_comment(
  tx : @database.DbTransaction,
  next : String,
  body : String,
  comment_id : Int64,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_activity
    #|SET kind = $1,
    #|  body = $2
    #|WHERE id = $3
    #|  AND merge_request_id = $4
  tx.execute(sql, params=[next, body, comment_id, merge_id])
}

///|
pub async fn update_comment_body(
  tx : @database.DbTransaction,
  body : String,
  comment_id : Int64,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_activity
    #|SET body = $1
    #|WHERE id = $2
    #|  AND merge_request_id = $3
    #|  AND kind = 'comment'
  tx.execute(sql, params=[body, comment_id, merge_id])
}
