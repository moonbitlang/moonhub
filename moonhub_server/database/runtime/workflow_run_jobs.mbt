///|
pub(all) struct WorkflowRunJob {
  id : @ids.JobId
  name : String
  status : String
  conclusion : String?
}

///|
pub async fn workflow_run_jobs(
  tx : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
  public_run_id : @ids.PublicRunId,
  page : Int32,
  per_page : Int32,
) -> (Int64, Array[WorkflowRunJob])? {
  let select_run_definition_sql =
    // language = SQL
    #|SELECT id, definition_json
    #|FROM pipeline_current_run
    #|WHERE repository_id = $1
    #|  AND COALESCE(public_run_id, id) = $2
    #|ORDER BY run_attempt DESC
    #|LIMIT 1
  let select_pipeline_job_sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM pipeline_job
    #|WHERE run_id = $1
  let list_jobs =
    // language = SQL
    #|SELECT
    #|  j.id,
    #|  j.job_key,
    #|  j.status,
    #|  COALESCE(j.actual_conclusion, j.conclusion) AS conclusion,
    #|  COALESCE(previous.definition_json, d.definition_json) AS definition_json
    #|FROM pipeline_job j
    #|LEFT JOIN pipeline_job_definition d ON d.job_id = j.id
    #|LEFT JOIN pipeline_job_reuse reuse ON reuse.job_id = j.id
    #|LEFT JOIN pipeline_job_definition previous ON previous.job_id = reuse.source_job_id
    #|WHERE j.run_id = $1
    #|ORDER BY j.ordinal
    #|LIMIT $2
    #|OFFSET $3
  let run = tx.query_opt(select_run_definition_sql, params=[
    repository_id.0,
    public_run_id.0,
  ])
  guard run is Some(run) else { return None }
  let id : @ids.RunId = @ids.Id::new(run.get_name("id"))
  let count : Int64 = tx
    .query_one(select_pipeline_job_sql, params=[id.0])
    .get_name("n")
  let rows = tx.query_all(list_jobs, params=[
    id.0,
    per_page.to_int64(),
    ((page - 1) * per_page).to_int64(),
  ])
  let workflow : @workflow.Workflow = @json.from_json(
    @json.parse((run.get_name("definition_json") : String)),
  )
  let definitions : Map[String, @workflow.Job] = Map([])
  for job in workflow.jobs {
    definitions[job.id] = job
  }
  Some(
    (
      count,
      rows.map(row => {
        let key : String = row.get_name("job_key")
        let name = match (row.get_name("definition_json") : String?) {
          Some(text) => {
            let job : @workflow.Job = @json.from_json(@json.parse(text))
            job.name
          }
          None =>
            match definitions.get(key) {
              Some(job) => job.name
              None =>
                workflow
                .reusable_job(key, Map([]))
                .map(job => job.name)
                .unwrap_or("")
            }
        }
        {
          id: @ids.Id::new(row.get_name("id")),
          name: if name.is_empty() {
            key
          } else {
            name
          },
          status: match (row.get_name("status") : String) {
            "completed" => "completed"
            "leased" | "running" => "in_progress"
            _ => "queued"
          },
          conclusion: row.get_name("conclusion"),
        }
      }),
    ),
  )
}
