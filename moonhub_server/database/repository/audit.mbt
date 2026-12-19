///|
pub async fn record_audit(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  kind : String,
  detail : String,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO repository_audit(repository_id,actor_id,kind,detail) VALUES(?,?,?,?)",
      params=[repository_id, actor_id, kind, detail],
    ),
  )
}

///|
#derive(ToJson)
priv struct CommentAudit {
  mr : String
  comment : String
  version : String
  body : String
}

///|
pub async fn deleted_body(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  comment : Int64,
  merge_id : Int64,
) -> String {
  tx
  .query_one(
    "SELECT json_extract(detail, '$.body') AS body FROM repository_audit WHERE repository_id = ? AND kind = 'mr_comment_deleted' AND json_extract(detail, '$.comment') = ? AND json_extract(detail, '$.mr') = ? ORDER BY id DESC LIMIT 1",
    params=[repository_id, comment.to_string(), merge_id.to_string()],
  )
  .get_name("body")
}

///|
pub async fn record_comment_change(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  merge_id : Int64,
  comment_id : Int64,
  version : Int64,
  deleted : Bool,
  body : String,
) -> Unit {
  let detail : CommentAudit = {
    mr: merge_id.to_string(),
    comment: comment_id.to_string(),
    version: version.to_string(),
    body: if deleted {
      body
    } else {
      ""
    },
  }
  record_audit(
    tx,
    repository_id,
    actor_id,
    if deleted {
      "mr_comment_deleted"
    } else {
      "mr_comment_restored"
    },
    Json(detail).stringify(),
  )
}
