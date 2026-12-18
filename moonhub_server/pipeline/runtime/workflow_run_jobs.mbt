///|
pub struct WorkflowRunJob {
  id : @ids.JobId
  name : String
  status : String
  conclusion : String?
}

///|
pub async fn workflow_run_jobs(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  public_run_id : @ids.PublicRunId,
  page~ : Int32,
  per_page~ : Int32,
) -> (Int64, Array[WorkflowRunJob]) {
  guard page >= 1 && page <= 100000 && per_page >= 1 && per_page <= 100 else {
    raise @domain.BadRequest(message="invalid jobs page")
  }
  let scope = @repository.repository_scope(pool, actor, repo)
  let (run, count, rows) = pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let run = tx.query_opt(
        "SELECT id,definition_json FROM pipeline_current_run WHERE repository_id=? AND COALESCE(public_run_id,id)=? ORDER BY run_attempt DESC LIMIT 1",
        params=[scope.id, public_run_id],
      )
      guard run is Some(run) else {
        raise @domain.NotFound(message="workflow run not found")
      }
      let id : @ids.RunId = run.get_name("id")
      let count : Int64 = tx
        .query_one("SELECT count(*) n FROM pipeline_job WHERE run_id=?", params=[
          id,
        ])
        .get_name("n")
      let list_jobs =
        #| SELECT j.id,j.job_key,j.status,COALESCE(j.actual_conclusion,j.conclusion) AS conclusion,d.definition_json
        #| FROM pipeline_job j LEFT JOIN pipeline_job_definition d ON d.job_id=j.id
        #| WHERE j.run_id=? ORDER BY j.ordinal LIMIT ? OFFSET ?
      let rows = tx.query_all(list_jobs, params=[
        id,
        per_page.to_int64(),
        ((page - 1) * per_page).to_int64(),
      ])
      (run, count, rows)
    })
  })
  let workflow : @workflow.Workflow = @json.from_json(
    @json.parse((run.get_name("definition_json") : String)),
  )
  let definitions : Map[String, @workflow.Job] = Map([])
  for job in workflow.jobs {
    definitions[job.id] = job
  }
  (
    count,
    rows.map(row => {
      let key : String = row.get_name("job_key")
      let definition = stored_job_definition(
        definitions,
        key,
        row.get_name("definition_json"),
      )
      {
        id: row.get_name("id"),
        name: if definition.name.is_empty() {
          key
        } else {
          definition.name
        },
        status: match (row.get_name("status") : String) {
          "completed" => "completed"
          "leased" | "running" => "in_progress"
          _ => "queued"
        },
        conclusion: row.get_name("conclusion"),
      }
    }),
  )
}
