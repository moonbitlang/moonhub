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
