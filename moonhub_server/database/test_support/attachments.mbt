///|
pub async fn attachment_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT * FROM attachment").length()
}

///|
pub async fn attachment_garbage_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT * FROM attachment_file_garbage").length()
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
  let row = client.query_one(
    "SELECT attempts,last_error FROM attachment_file_garbage",
  )
  {
    attempts: row.get_name("attempts"),
    last_error: row.get_name("last_error"),
  }
}

///|
pub async fn retry_attachment_cleanup(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE attachment_file_garbage SET next_attempt_at=to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')",
  )
}

///|
pub async fn enqueue_attachment_cleanup(
  client : @database.Database,
  id : String,
) -> Int32 {
  client.execute(
    "INSERT INTO attachment_file_garbage(id) VALUES($1),('../outside')",
    params=[id],
  )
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
  client
  .query_all("SELECT id,attempts FROM attachment_file_garbage")
  .map(row => { id: row.get_name("id"), attempts: row.get_name("attempts"), })
}

///|
pub async fn seed_attachment_targets(client : @database.Database) -> Unit {
  client.batch_execute(
    (
      #|INSERT INTO issue(id,repository_id,number,author_id,title) VALUES(1,1,1,1,'Attached issue');
      #|INSERT INTO merge_request(id,repository_id,number,author_id,title,source_branch,target_branch) VALUES(1,1,1,1,'Attached PR','feature','master');
      #|INSERT INTO issue_activity(id,issue_id,actor_id,kind) VALUES(1,1,1,'comment');
      #|INSERT INTO merge_activity(id,merge_request_id,actor_id,kind,version) VALUES(1,1,1,'comment',1);
    ),
  )
}

///|
pub async fn set_target_markdown(
  client : @database.DbTransaction,
  table : String,
  column : String,
  before : String,
) -> Int32 {
  guard ["issue", "merge_request", "issue_activity", "merge_activity"].contains(
    table,
  ) else {
    fail("unknown fixture table")
  }
  guard ["description", "body"].contains(column) else {
    fail("unknown fixture column")
  }
  client.execute("UPDATE \{table} SET \{column}=$1 WHERE id=1", params=[before])
}

///|
pub async fn target_markdown(
  client : @database.DbTransaction,
  column : String,
  table : String,
) -> String {
  guard ["issue", "merge_request", "issue_activity", "merge_activity"].contains(
    table,
  ) else {
    fail("unknown fixture table")
  }
  guard ["description", "body"].contains(column) else {
    fail("unknown fixture column")
  }
  client
  .query_one("SELECT \{column} AS markdown FROM \{table} WHERE id=1")
  .get_name("markdown")
}

///|
pub async fn attachment_reference_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT * FROM attachment_reference").length()
}

///|
pub async fn repository_attachment_count(
  client : @database.Database,
  scope_id : @ids.RepositoryId,
) -> Int32 {
  client
  .query_all("SELECT id FROM attachment WHERE repository_id=$1", params=[
    scope_id.0,
  ])
  .length()
}

///|
pub async fn seed_attached_issue(
  client : @database.DbTransaction,
  scope_id : @ids.RepositoryId,
  alice_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO issue(id,repository_id,number,author_id,title) VALUES(99,$1,99,$2,'Files')",
    params=[scope_id.0, alice_id.0],
  )
}

///|
pub async fn referenced_attachment_count(
  client : @database.DbTransaction,
) -> Int32 {
  client.query_all("SELECT attachment_id FROM attachment_reference").length()
}

///|
pub async fn seed_attachment_activity(
  client : @database.DbTransaction,
  scope_id : @ids.RepositoryId,
  alice_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO issue(id, repository_id, number, author_id, title) VALUES(99, $1, 99, $2, 'Image')",
    params=[scope_id.0, alice_id.0],
  )
}

///|
pub async fn age_attachments(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE attachment SET created_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 days', 'YYYY-MM-DD HH24:MI:SS')",
  )
}

///|
pub async fn age_attachment(
  client : @database.Database,
  pending_id : String,
) -> Int32 {
  client.execute(
    "UPDATE attachment SET created_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 days', 'YYYY-MM-DD HH24:MI:SS') WHERE id = $1",
    params=[pending_id],
  )
}

///|
pub async fn attachment_exists(
  client : @database.Database,
  pending_id : String,
) -> Bool {
  client.query_opt("SELECT id FROM attachment WHERE id = $1", params=[
    pending_id,
  ])
  is Some(_)
}
