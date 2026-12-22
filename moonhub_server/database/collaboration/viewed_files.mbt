///|
pub async fn view_file(
  client : @database.Database,
  actor_id : @domain.UserId,
  merge_id : Int64,
  file_id : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_viewed_file (user_id, merge_request_id, file_id)
    #|VALUES ($1, $2, $3)
    #|ON CONFLICT DO NOTHING
  client.execute(sql, params=[actor_id.0, merge_id, file_id])
}

///|
pub async fn unview_file(
  client : @database.Database,
  actor_id : @domain.UserId,
  merge_id : Int64,
  file_id : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_viewed_file
    #|WHERE user_id = $1
    #|  AND merge_request_id = $2
    #|  AND file_id = $3
  client.execute(sql, params=[actor_id.0, merge_id, file_id])
}

///|
pub struct File {
  file_id : String
}

///|
fn decode_file(row : @pgclient.Row) -> File raise {
  { file_id: row.get_name("file_id"), }
}

///|
pub async fn viewed(
  client : @database.Database,
  actor_id : @domain.UserId,
  merge_id : Int64,
  files : Array[String],
) -> Array[File] {
  let placeholders = files.mapi((i, _) => "$" + (i + 3).to_string()).join(",")
  let sql =
    // language = SQL
    #|SELECT file_id
    #|FROM merge_viewed_file
    #|WHERE user_id = $1
    #|  AND merge_request_id = $2
    $|  AND file_id IN (\{placeholders})
  let params : Array[&@pgclient.ToSql] = [actor_id.0, merge_id]
  for id in files {
    params.push(id)
  }
  client.query_all(sql, params~).map(decode_file)
}

///|
pub struct Anchors {
  old_path : String
  new_path : String
  n : Int64
}

///|
fn decode_anchors(row : @pgclient.Row) -> Anchors raise {
  {
    old_path: row.get_name("old_path"),
    new_path: row.get_name("new_path"),
    n: row.get_name("n"),
  }
}

///|
pub async fn anchor_counts(
  client : @database.Database,
  merge_id : Int64,
  base_sha : String,
  head_sha : String,
) -> Array[Anchors] {
  let sql =
    // language = SQL
    #|SELECT
    #|  (anchor::jsonb ->> 'old_path') AS old_path,
    #|  (anchor::jsonb ->> 'new_path') AS new_path,
    #|  COUNT(*) AS n
    #|FROM merge_discussion
    #|WHERE merge_request_id = $1
    #|  AND (anchor::jsonb ->> 'base_sha') = $2
    #|  AND (anchor::jsonb ->> 'head_sha') = $3
    #|GROUP BY 1, 2
  client
  .query_all(sql, params=[merge_id, base_sha, head_sha])
  .map(decode_anchors)
}

///|
pub async fn discussions_for_file(
  client : @database.Database,
  merge_id : Int64,
  after : Int64,
  base_sha : String,
  head_sha : String,
  old_path : String,
  new_path : String,
) -> Array[Identifier] {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_discussion
    #|WHERE merge_request_id = $1
    #|  AND id > $2
    #|  AND (anchor::jsonb ->> 'base_sha') = $3
    #|  AND (anchor::jsonb ->> 'head_sha') = $4
    #|  AND (anchor::jsonb ->> 'old_path') = $5
    #|  AND (anchor::jsonb ->> 'new_path') = $6
    #|ORDER BY id
    #|LIMIT 51
  client
  .query_all(sql, params=[
    merge_id, after, base_sha, head_sha, old_path, new_path,
  ])
  .map(decode_identifier)
}

///|
pub async fn file_comments(
  client : @database.Database,
  discussion : Int64,
  after : Int64,
) -> Array[Activity] {
  let sql =
    // language = SQL
    #|SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor
    #|FROM merge_activity a
    #|LEFT JOIN "user" u ON u.id = a.actor_id
    #|WHERE a.discussion_id = $1
    #|  AND a.id <> $2
    #|  AND a.id > $3
    #|  AND a.kind IN ('comment', 'comment_deleted')
    #|ORDER BY a.id
    #|LIMIT 51
  client
  .query_all(sql, params=[discussion, discussion, after])
  .map(decode_activity)
}
