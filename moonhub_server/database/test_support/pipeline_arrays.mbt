///|
pub async fn seed_completed_merge_run(
  client : @database.Database,
  number : Int64,
  definition_version : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|WITH checks AS (
    #|  INSERT INTO merge_check (
    #|    merge_request_id, generation, workflow_path, state, conclusion, run_number, active
    #|  )
    #|  SELECT id, check_generation, '.github/workflows/build.yml', 'completed', 'success', $1, FALSE
    #|  FROM merge_request WHERE id = 1
    #|  RETURNING id, workflow_path, run_number
    #|)
    #|INSERT INTO pipeline_current_run (
    #|  repository_id, number, requested_by_user_id, workflow_path, workflow_name,
    #|  source_branch, commit_sha, source_ref, definition_version, workflow_source,
    #|  definition_json, merge_check_id, status, conclusion
    #|)
    #|SELECT 1, run_number, 1, workflow_path, 'Build', 'main', repeat('a', 40),
    #|  'refs/runs/' || run_number, $2, 'build', '{}', id, 'completed', 'success'
    #|FROM checks
  client.execute(sql, params=[number, definition_version])
}
