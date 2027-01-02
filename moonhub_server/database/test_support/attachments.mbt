///|
pub async fn attachment_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM attachment
  client.query_all(sql).length()
}

///|
pub async fn attachment_garbage_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM attachment_file_garbage
  client.query_all(sql).length()
}

///|
pub struct AttachmentCleanupFailureRow {
  attempts : Int64
  last_error : String
}

///|
pub async fn attachment_cleanup_failure(
  client : @database.Database,
) -> AttachmentCleanupFailureRow {
  let sql =
    // language = SQL
    #|SELECT attempts, last_error
    #|FROM attachment_file_garbage
  let row = client.query_one(sql)
  {
    attempts: row.get_name("attempts"),
    last_error: row.get_name("last_error"),
  }
}

///|
pub async fn retry_attachment_cleanup(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE attachment_file_garbage
    #|SET
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  client.execute(sql)
}

///|
pub async fn enqueue_attachment_cleanup(
  client : @database.Database,
  id : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO attachment_file_garbage (id)
    #|VALUES ($1),
    #|  ('../outside')
  client.execute(sql, params=[id])
}

///|
pub struct RemainingAttachmentGarbageRow {
  id : String
  attempts : Int64
}

///|
pub async fn remaining_attachment_garbage(
  client : @database.Database,
) -> Array[RemainingAttachmentGarbageRow] {
  let sql =
    // language = SQL
    #|SELECT id, attempts
    #|FROM attachment_file_garbage
  client
  .query_all(sql)
  .map(row => { id: row.get_name("id"), attempts: row.get_name("attempts"), })
}

///|
pub async fn seed_attachment_targets(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO issue (id, repository_id, number, author_id, title)
    #|VALUES (1, 1, 1, 1, 'Attached issue');
    #|
    #|INSERT INTO merge_request (id, repository_id, number, author_id, title, source_branch, target_branch)
    #|VALUES (1, 1, 1, 1, 'Attached PR', 'feature', 'master');
    #|
    #|INSERT INTO issue_activity (id, issue_id, actor_id, kind)
    #|VALUES (1, 1, 1, 'comment');
    #|
    #|INSERT INTO merge_activity (id, merge_request_id, actor_id, kind, version)
    #|VALUES (1, 1, 1, 'comment', 1);
  client.batch_execute(sql)
}

///|
pub async fn set_target_markdown(
  client : @database.DbTransaction,
  table : String,
  column : String,
  before : String,
) -> Int32 {
  let sql =
    // language = SQL
    $|UPDATE \{table}
    $|SET \{column} = $1
    #|WHERE id = 1
  guard ["issue", "merge_request", "issue_activity", "merge_activity"].contains(
    table,
  ) else {
    fail("unknown fixture table")
  }
  guard ["description", "body"].contains(column) else {
    fail("unknown fixture column")
  }
  client.execute(sql, params=[before])
}

///|
pub async fn target_markdown(
  client : @database.DbTransaction,
  column : String,
  table : String,
) -> String {
  let sql =
    // language = SQL
    $|SELECT \{column} AS markdown
    $|FROM \{table}
    #|WHERE id = 1
  guard ["issue", "merge_request", "issue_activity", "merge_activity"].contains(
    table,
  ) else {
    fail("unknown fixture table")
  }
  guard ["description", "body"].contains(column) else {
    fail("unknown fixture column")
  }
  client.query_one(sql).get_name("markdown")
}

///|
pub async fn attachment_reference_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM attachment_reference
  client.query_all(sql).length()
}

///|
pub async fn repository_attachment_count(
  client : @database.Database,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM attachment
    #|WHERE repository_id = $1
  client.query_all(sql, params=[scope_id.0]).length()
}

///|
pub async fn seed_attached_issue(
  client : @database.DbTransaction,
  scope_id : @ids.RepositoryId,
  alice_id : @ids.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO issue (id, repository_id, number, author_id, title)
    #|VALUES (99, $1, 99, $2, 'Files')
  client.execute(sql, params=[scope_id.0, alice_id.0])
}

///|
let select_attachment_reference_sql : String =
  // language = SQL
  #|SELECT attachment_id
  #|FROM attachment_reference

///|
pub async fn referenced_attachment_count(
  client : @database.DbTransaction,
) -> Int32 {
  client.query_all(select_attachment_reference_sql).length()
}

///|
pub async fn seed_attachment_activity(
  client : @database.DbTransaction,
  scope_id : @ids.RepositoryId,
  alice_id : @ids.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO issue (id, repository_id, number, author_id, title)
    #|VALUES (99, $1, 99, $2, 'Image')
  client.execute(sql, params=[scope_id.0, alice_id.0])
}

///|
pub async fn age_attachments(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE attachment
    #|SET
    #|  created_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 days',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  client.execute(sql)
}

///|
pub async fn age_attachment(
  client : @database.Database,
  pending_id : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE attachment
    #|SET
    #|  created_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 days',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $1
  client.execute(sql, params=[pending_id])
}

///|
pub async fn attachment_exists(
  client : @database.Database,
  pending_id : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM attachment
    #|WHERE id = $1
  client.query_opt(sql, params=[pending_id]) is Some(_)
}

///|
pub async fn cas_object_count_by_oid(
  client : @database.Database,
  oid : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM cas_object
    #|WHERE oid = $1
  client.query_one(sql, params=[oid]).get_name("n")
}

///|
pub async fn seed_oauth_scope_token(
  client : @database.Database,
  user_id : Int64,
  token_hash : String,
  scopes : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO access_token (
    #|  user_id, name, token_hash, permission, permission_set, oauth_scopes, expires_at
    #|)
    #|VALUES (
    #|  $1, 'OAuth CAS Test', $2, 'oauth', NULL, $3,
    #|  to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '1 hour', 'YYYY-MM-DD HH24:MI:SS')
    #|)
  ignore(client.execute(sql, params=[user_id, token_hash, scopes]))
}
