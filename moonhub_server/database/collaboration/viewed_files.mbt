///|
pub async fn view_file(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  merge_id : Int64,
  file_id : String,
) -> Int32 {
  client.execute(
    "INSERT INTO merge_viewed_file(user_id,merge_request_id,file_id) VALUES(?,?,?) ON CONFLICT DO NOTHING",
    params=[actor_id, merge_id, file_id],
  )
}

///|
pub async fn unview_file(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  merge_id : Int64,
  file_id : String,
) -> Int32 {
  client.execute(
    "DELETE FROM merge_viewed_file WHERE user_id=? AND merge_request_id=? AND file_id=?",
    params=[actor_id, merge_id, file_id],
  )
}

///|
pub struct File {
  file_id : String
}

///|
fn decode_file(row : @database.DbRow) -> File raise {
  { file_id: row.get_name("file_id"), }
}

///|
pub async fn viewed(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  merge_id : Int64,
  files : Array[String],
) -> Array[File] {
  let params : Array[&@database.DbParam] = [actor_id, merge_id]
  for id in files {
    params.push(id)
  }
  let placeholders = files.map(_ => "?").join(",")
  client
  .query_all(
    "SELECT file_id FROM merge_viewed_file WHERE user_id=? AND merge_request_id=? AND file_id IN (\{placeholders})",
    params~,
  )
  .map(decode_file)
}

///|
pub struct Anchors {
  old_path : String
  new_path : String
  n : Int64
}

///|
fn decode_anchors(row : @database.DbRow) -> Anchors raise {
  {
    old_path: row.get_name("old_path"),
    new_path: row.get_name("new_path"),
    n: row.get_name("n"),
  }
}

///|
pub async fn anchor_counts(
  client : @database.DbClient,
  merge_id : Int64,
  base_sha : String,
  head_sha : String,
) -> Array[Anchors] {
  client
  .query_all(
    "SELECT json_extract(anchor,'$.old_path') AS old_path,json_extract(anchor,'$.new_path') AS new_path,COUNT(*) AS n FROM merge_discussion WHERE merge_request_id=? AND json_extract(anchor,'$.base_sha')=? AND json_extract(anchor,'$.head_sha')=? GROUP BY 1,2",
    params=[merge_id, base_sha, head_sha],
  )
  .map(decode_anchors)
}

///|
pub async fn discussions_for_file(
  client : @database.DbClient,
  merge_id : Int64,
  after : Int64,
  base_sha : String,
  head_sha : String,
  old_path : String,
  new_path : String,
) -> Array[Identifier] {
  client
  .query_all(
    "SELECT id FROM merge_discussion WHERE merge_request_id=? AND id>? AND json_extract(anchor,'$.base_sha')=? AND json_extract(anchor,'$.head_sha')=? AND json_extract(anchor,'$.old_path')=? AND json_extract(anchor,'$.new_path')=? ORDER BY id LIMIT 51",
    params=[merge_id, after, base_sha, head_sha, old_path, new_path],
  )
  .map(decode_identifier)
}

///|
pub async fn file_comments(
  client : @database.DbClient,
  discussion : Int64,
  after : Int64,
) -> Array[Activity] {
  client
  .query_all(
    "SELECT a.*,COALESCE(u.display_name,'Moonhub') AS actor FROM merge_activity a LEFT JOIN \"user\" u ON u.id=a.actor_id WHERE a.discussion_id=? AND a.id<>? AND a.id>? AND a.kind IN ('comment','comment_deleted') ORDER BY a.id LIMIT 51",
    params=[discussion, discussion, after],
  )
  .map(decode_activity)
}
