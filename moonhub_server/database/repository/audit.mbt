///|
pub async fn record_audit(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  kind : String,
  detail : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_audit (repository_id, actor_id, kind, detail)
    #|VALUES ($1, $2, $3, $4)
  ignore(tx.execute(sql, params=[repository_id.0, actor_id.0, kind, detail]))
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
  let sql =
    // language = SQL
    #|SELECT (detail::jsonb ->> 'body') AS body
    #|FROM repository_audit
    #|WHERE repository_id = $1
    #|  AND kind = 'mr_comment_deleted'
    #|  AND (detail::jsonb ->> 'comment') = $2
    #|  AND (detail::jsonb ->> 'mr') = $3
    #|ORDER BY id DESC
    #|LIMIT 1
  tx
  .query_one(sql, params=[
    repository_id.0,
    comment.to_string(),
    merge_id.to_string(),
  ])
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
