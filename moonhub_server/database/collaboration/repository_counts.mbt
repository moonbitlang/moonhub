///|
pub struct Counts {
  issues : Int64
  pull_requests : Int64
}

///|
fn decode_counts(row : @pgclient.Row) -> Counts raise {
  {
    issues: row.get_name("issues"),
    pull_requests: row.get_name("pull_requests"),
  }
}

///|
pub async fn counts(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Counts {
  let sql =
    // language = SQL
    #|SELECT
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM issue
    #|    WHERE repository_id = $1
    #|      AND status = 'open'
    #|  ) AS issues,
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM merge_request
    #|    WHERE repository_id = $1
    #|      AND status = 'open'
    #|  ) AS pull_requests
  decode_counts(client.query_one(sql, params=[repository_id.0]))
}

///|
pub async fn public_counts(
  client : @database.Database,
  owner : String,
  name : String,
) -> Counts? {
  let sql =
    // language = SQL
    #|SELECT
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM issue
    #|    WHERE repository_id = r.id
    #|      AND status = 'open'
    #|  ) AS issues,
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM merge_request
    #|    WHERE repository_id = r.id
    #|      AND status = 'open'
    #|  ) AS pull_requests
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE n.name_key = $1
    #|  AND r.name = $2
    #|  AND r.ready = TRUE
    #|  AND r.visibility = 'public'
  client.query_opt(sql, params=[owner, name]).map(decode_counts)
}

///|
pub async fn readable_counts(
  client : @database.Database,
  actor_id : @domain.UserId,
  owner : String,
  name : String,
) -> Counts? {
  let sql =
    // language = SQL
    #|SELECT
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM issue
    #|    WHERE repository_id = r.id
    #|      AND status = 'open'
    #|  ) AS issues,
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM merge_request
    #|    WHERE repository_id = r.id
    #|      AND status = 'open'
    #|  ) AS pull_requests
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN collaboration_access a ON a.repository_id = r.id
    #|  AND a.user_id = $3
    #|WHERE n.name_key = $1
    #|  AND r.name = $2
  client.query_opt(sql, params=[owner, name, actor_id.0]).map(decode_counts)
}
