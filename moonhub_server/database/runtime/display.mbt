///|
pub struct DisplayRun {
  run : Run
  actor_name : String
  started_at_ms : Int64?
  finished_at_ms : Int64?
}

///|
pub struct DisplayJob {
  id : JobId
  job_key : String
  job_status : JobState
  attempt_id : AttemptId?
  started_at_ms : Int64?
  finished_at_ms : Int64?
  definition : @workflow.Job?
}

///|
pub struct DisplayStep {
  attempt_id : AttemptId
  step_id : String
  state : String
  exit_code : Int64
  started_at_ms : Int64?
  finished_at_ms : Int64?
}

///|
pub struct DisplayEdge {
  job_key : String
  needs_id : JobId
}

///|
pub async fn load_display_rows(
  snapshot : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
  number : RunNumber,
  calls? : Ref[Int32],
) -> (DisplayRun, Array[DisplayJob], Array[DisplayStep], Array[DisplayEdge])? {
  let query = async fn(sql : String, params : Array[&@pgclient.ToSql]) {
    if calls is Some(counter) {
      counter.val += 1
    }
    snapshot.query_all(sql, params~)
  }
  let runs = query(
    "SELECT r.*,u.name_key AS actor_name,(SELECT MIN(a.started_at_ms) FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id=a.job_id WHERE j.run_id=r.id) AS started_at_ms FROM pipeline_current_run r JOIN \"user\" u ON u.id=r.requested_by_user_id WHERE r.repository_id=$1 AND r.number=$2",
    [repository_id.0, number.0],
  )
  guard runs.length() == 1 else { return None }
  let run = runs[0]
  let run_id : RunId = @ids.Id::new(run.get_name("id"))
  let jobs = query(
    "SELECT j.id,j.job_key,j.status AS job_status,a.id AS attempt_id,a.started_at_ms,a.finished_at_ms,d.definition_json AS job_definition_json FROM pipeline_job j LEFT JOIN pipeline_job_attempt a ON a.id=(SELECT latest.id FROM pipeline_job_attempt latest WHERE latest.job_id=j.id ORDER BY latest.number DESC LIMIT 1) LEFT JOIN pipeline_job_definition d ON d.job_id=j.id WHERE j.run_id=$1 ORDER BY j.ordinal",
    [run_id.0],
  )
  let steps = query(
    "SELECT s.* FROM pipeline_step s JOIN pipeline_job_attempt a ON a.id=s.attempt_id JOIN pipeline_job j ON j.id=a.job_id WHERE j.run_id=$1 AND a.id=(SELECT latest.id FROM pipeline_job_attempt latest WHERE latest.job_id=j.id ORDER BY latest.number DESC LIMIT 1) ORDER BY j.ordinal,s.ordinal",
    [run_id.0],
  )
  let needs = query(
    "SELECT n.job_key,j.id AS needs_id FROM pipeline_job_need n JOIN pipeline_job j ON j.run_id=n.run_id AND j.job_key=n.needs_job_key WHERE n.run_id=$1 ORDER BY j.ordinal",
    [run_id.0],
  )
  Some(
    (
      {
        run: Run::from_row(run),
        actor_name: run.get_name("actor_name"),
        started_at_ms: run.get_name("started_at_ms"),
        finished_at_ms: run.get_name("finished_at_ms"),
      },
      jobs.map(row => DisplayJob::{
        id: @ids.Id::new(row.get_name("id")),
        job_key: row.get_name("job_key"),
        job_status: JobState::parse(row.get_name("job_status")),
        attempt_id: match (row.get_name("attempt_id") : Int64?) {
          Some(n) => Some(@ids.Id::new(n))
          None => None
        },
        started_at_ms: row.get_name("started_at_ms"),
        finished_at_ms: row.get_name("finished_at_ms"),
        definition: (row.get_name("job_definition_json") : String?).map(text => {
          @json.from_json(@json.parse(text))
        }),
      }),
      steps.map(row => DisplayStep::{
        attempt_id: @ids.Id::new(row.get_name("attempt_id")),
        step_id: row.get_name("step_id"),
        state: row.get_name("state"),
        exit_code: row.get_name("exit_code"),
        started_at_ms: row.get_name("started_at_ms"),
        finished_at_ms: row.get_name("finished_at_ms"),
      }),
      needs.map(row => DisplayEdge::{
        job_key: row.get_name("job_key"),
        needs_id: @ids.Id::new(row.get_name("needs_id")),
      }),
    ),
  )
}

///|
fn stored_job_definition(
  definitions : Map[String, @workflow.Job],
  key : String,
  expanded : String?,
) -> @workflow.Job raise {
  if expanded is Some(text) {
    return @json.from_json(@json.parse(text))
  }
  guard definitions.get(key) is Some(definition) else { raise InvalidRecord }
  definition
}
