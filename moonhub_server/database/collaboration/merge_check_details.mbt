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
  head : String,
  tip : String,
  target : String,
  base : String,
  use_rules : Bool,
) -> Array[Details] {
  let sql =
    // language = SQL
    #|WITH request AS (
    #|  SELECT id, check_generation, $6::boolean AS live
    #|  FROM merge_request WHERE id=$1
    #|), selected AS (
    #|  SELECT id FROM merge_check
    #|  WHERE merge_request_id=$1 AND active AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND generation=(SELECT check_generation FROM request WHERE live)
    #|  UNION ALL
    #|  SELECT max(id) FROM merge_check
    #|  WHERE merge_request_id=$1 AND head_sha=$2 AND target_sha=$3 AND target_branch=$4 AND merge_base_sha=$5
    #|    AND NOT (SELECT live FROM request)
    #|  GROUP BY workflow_path
    #|)
    #|SELECT c.*, r.id AS run_id, r.number AS linked_run_number, r.workflow_name,
    #|  COALESCE(c.candidate_sha,r.commit_sha) AS commit_sha
    #|FROM selected s JOIN merge_check_result c ON c.id=s.id
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|LEFT JOIN pipeline_current_run r ON (r.merge_check_id = c.id OR COALESCE(r.public_run_id,r.id) = c.head_run_id)
    #|  AND r.number = c.run_number
    #|  AND r.workflow_path = c.workflow_path
    #|  AND r.commit_sha = c.candidate_sha
    #|  AND r.repository_id = m.repository_id
    #|ORDER BY c.workflow_path
  client
  .query_all(sql, params=[merge_id, head, tip, target, base, use_rules])
  .map(decode_details)
}

///|
pub async fn merge_check_history(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
  merge_id : Int64,
) -> Array[(String, String, Int64)] {
  let sql =
    // language = SQL
    #|SELECT DISTINCT r.commit_sha, r.workflow_path, r.number
    #|FROM merge_check c
    #|JOIN pipeline_run r ON r.repository_id = $1 AND r.workflow_path = c.workflow_path
    #|  AND (r.merge_check_id = c.id OR COALESCE(r.public_run_id, r.id) = c.head_run_id)
    #|WHERE c.merge_request_id = $2
    #|ORDER BY r.number DESC
    #|LIMIT 30
  client
  .query_all(sql, params=[repository_id.0, merge_id])
  .map(row => {
    (
      row.get_name("commit_sha"),
      row.get_name("workflow_path"),
      row.get_name("number"),
    )
  })
}
