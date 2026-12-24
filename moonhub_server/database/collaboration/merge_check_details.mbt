///|
pub struct Details {
  workflow_path : String
  state : String
  commit_sha : String?
  run_id : @ids.RunId?
  conclusion : String
  workflow_name : String?
  linked_run_number : @ids.RunNumber?
  last_error : String
  automatic : Bool
}

///|
fn decode_details(row : @pgclient.Row) -> Details raise {
  {
    workflow_path: row.get_name("workflow_path"),
    state: row.get_name("state"),
    commit_sha: row.get_name("commit_sha"),
    run_id: match (row.get_name("run_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    conclusion: row.get_name("conclusion"),
    workflow_name: row.get_name("workflow_name"),
    linked_run_number: match (row.get_name("linked_run_number") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    last_error: row.get_name("last_error"),
    automatic: row.get_name("automatic"),
  }
}

///|
pub async fn details(
  client : @database.Database,
  merge_id : Int64,
  version : Int64,
  use_rules : Bool,
) -> Array[Details] {
  let sql =
    // language = SQL
    #|SELECT c.*, r.id AS run_id, r.number AS linked_run_number, r.workflow_name,
    #|  r.commit_sha
    #|FROM merge_check c
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|LEFT JOIN pipeline_current_run r ON r.merge_check_id = c.id
    #|  AND r.number = c.run_number
    #|  AND r.repository_id = m.repository_id
    #|WHERE m.id = $1
    #|  AND c.version = $2
    #|  AND c.generation = CASE
    #|    WHEN $3 AND c.version = m.current_version THEN m.check_generation
    #|    ELSE (
    #|      SELECT MAX(n.generation)
    #|      FROM merge_check n
    #|      WHERE n.merge_request_id = c.merge_request_id
    #|        AND n.version = c.version
    #|    )
    #|  END
    #|ORDER BY c.workflow_path
  client
  .query_all(sql, params=[merge_id, version, use_rules])
  .map(decode_details)
}
