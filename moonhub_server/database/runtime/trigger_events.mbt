///|
pub struct TriggerEvent {
  id : Int64
  reference : String
  commit_sha : String
  state : String
  error : String
  created_at : String
  runs : Array[Run]
}

///|
pub async fn list_trigger_events(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[TriggerEvent] {
  let select_repository_ref_event_sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_ref_event
    #|WHERE repository_id = $1
    #|ORDER BY id DESC
    #|LIMIT 10
  let select_triggered_runs_sql =
    // language = SQL
    #|SELECT p.*
    #|FROM pipeline_current_run p
    #|WHERE p.repository_id = $1
    #|  AND p.trigger_event_id IN (
    #|    SELECT id
    #|    FROM repository_ref_event
    #|    WHERE repository_id = $2
    #|    ORDER BY id DESC
    #|    LIMIT 10
    #|  )
    #|ORDER BY p.number
  let rows = client.query_all(select_repository_ref_event_sql, params=[
    repository_id.0,
  ])
  let runs : Map[Int64, Array[Run]] = Map([])
  for
    row in client.query_all(select_triggered_runs_sql, params=[
      repository_id.0,
      repository_id.0,
    ]) {
    let id : Int64 = row.get_name("trigger_event_id")
    let group = runs.get_or_default(id, [])
    group.push(Run::from_row(row))
    runs[id] = group
  }
  rows.map(row => {
    let id : Int64 = row.get_name("id")
    {
      id,
      reference: row.get_name("reference"),
      commit_sha: row.get_name("new_sha"),
      state: row.get_name("state"),
      error: row.get_name("last_error"),
      created_at: row.get_name("created_at"),
      runs: runs.get_or_default(id, []),
    }
  })
}
