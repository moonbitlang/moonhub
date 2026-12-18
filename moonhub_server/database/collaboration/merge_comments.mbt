///|
pub struct Comment {
  actor_id : @domain.UserId?
  kind : String
  version : Int64
  body : String
}

///|
fn decode_comment(row : @database.DbRow) -> Comment raise {
  {
    actor_id: row.get_name("actor_id"),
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
  tx
  .query_opt(
    "SELECT actor_id, kind, version, body FROM merge_activity WHERE id = ? AND merge_request_id = ?",
    params=[comment_id, merge_id],
  )
  .map(decode_comment)
}

///|
pub async fn replace_comment(
  tx : @database.DbTransaction,
  next : String,
  body : String,
  comment_id : Int64,
  merge_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE merge_activity SET kind = ?, body = ? WHERE id = ? AND merge_request_id = ?",
    params=[next, body, comment_id, merge_id],
  )
}
