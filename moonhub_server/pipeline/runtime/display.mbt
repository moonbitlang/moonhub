///|
#derive(Debug, ToJson)
pub struct StepDisplay {
  step_id : String
  name : String
  ordinal : Int32
  state : String
  exit_code : Int32
  completed : Bool
  started_at_ms : Int64?
  finished_at_ms : Int64?
}

///|
#derive(Debug, ToJson)
pub struct JobDisplay {
  id : String
  name : String
  needs : Array[String]
  required_labels : Array[String]
  completed : Bool
  started_at_ms : Int64?
  finished_at_ms : Int64?
  steps : Array[StepDisplay]
}

///|
#derive(Debug, ToJson)
pub struct RunDisplay {
  title : String
  workflow_number : Int64?
  actor : String
  event : String
  now_ms : Int64
  completed : Bool
  started_at_ms : Int64?
  finished_at_ms : Int64?
  jobs : Array[JobDisplay]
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

///|
// Keep all display IO here so the query budget can be checked independently of
// job count. The callback only loads rows; decoding and indexing happen after
// the caller releases the snapshot.
async fn load_display_rows(
  query : async (String, Array[&@database.DbParam]) -> Array[@database.DbRow],
  repository_id : @domain.RepositoryId,
  number : RunNumber,
) -> (
  @database.DbRow,
  Array[@database.DbRow],
  Array[@database.DbRow],
  Array[@database.DbRow],
) {
  let runs = query(
    "SELECT r.*,u.name_key AS actor_name,(SELECT MIN(a.started_at_ms) FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id=a.job_id WHERE j.run_id=r.id) AS started_at_ms FROM pipeline_current_run r JOIN \"user\" u ON u.id=r.requested_by_user_id WHERE r.repository_id=? AND r.number=?",
    [repository_id, number],
  )
  guard runs.length() == 1 else {
    raise @domain.NotFound(message="pipeline run not found")
  }
  let run = runs[0]
  let run_id : RunId = run.get_name("id")
  let jobs = query(
    "SELECT j.id,j.job_key,j.status AS job_status,a.id AS attempt_id,a.started_at_ms,a.finished_at_ms,d.definition_json AS job_definition_json FROM pipeline_job j LEFT JOIN pipeline_job_attempt a ON a.id=(SELECT latest.id FROM pipeline_job_attempt latest WHERE latest.job_id=j.id ORDER BY latest.number DESC LIMIT 1) LEFT JOIN pipeline_job_definition d ON d.job_id=j.id WHERE j.run_id=? ORDER BY j.ordinal",
    [run_id],
  )
  let steps = query(
    "SELECT s.* FROM pipeline_step s JOIN pipeline_job_attempt a ON a.id=s.attempt_id JOIN pipeline_job j ON j.id=a.job_id WHERE j.run_id=? AND a.id=(SELECT latest.id FROM pipeline_job_attempt latest WHERE latest.job_id=j.id ORDER BY latest.number DESC LIMIT 1) ORDER BY j.ordinal,s.ordinal",
    [run_id],
  )
  let needs = query(
    "SELECT n.job_key,j.id AS needs_id FROM pipeline_job_need n JOIN pipeline_job j ON j.run_id=n.run_id AND j.job_key=n.needs_job_key WHERE n.run_id=? ORDER BY j.ordinal",
    [run_id],
  )
  (run, jobs, steps, needs)
}

///|
// Read the persisted expansion, never re-evaluate a matrix against current data.
// SSR and polling consume the same names, order and server-owned timestamps.
pub async fn Coordinator::read_display(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
) -> RunDisplay {
  let scope = @repository.repository_scope(self.pool, actor, repo)
  let (row, rows, records, edges) = self.pool.with_client(client => {
    client.with_read_snapshot(snapshot => {
      load_display_rows(
        (sql, params) => snapshot.query_all(sql, params~),
        scope.id,
        number,
      )
    })
  })
  let run = Run::from_row(row)
  let definitions : Map[String, @workflow.Job] = Map([])
  for job in run.definition.jobs {
    definitions[job.id] = job
  }
  let steps_by_attempt : Map[Int64, Map[String, @database.DbRow]] = Map([])
  for record in records {
    let attempt : Int64 = record.get_name("attempt_id")
    let steps = steps_by_attempt.get_or_init(attempt, () => Map([]))
    steps[record.get_name("step_id")] = record
  }
  let needs_by_key : Map[String, Array[String]] = Map([])
  for edge in edges {
    let needs = needs_by_key.get_or_init(edge.get_name("job_key"), () => [])
    needs.push((edge.get_name("needs_id") : Int64).to_string())
  }
  let jobs = rows.map(row => {
    let id : Int64 = row.get_name("id")
    let key : String = row.get_name("job_key")
    let definition = stored_job_definition(
      definitions,
      key,
      row.get_name("job_definition_json"),
    )
    let completed = (row.get_name("job_status") : String) == "completed"
    let records = (row.get_name("attempt_id") : Int64?)
      .bind(id => steps_by_attempt.get(id))
      .unwrap_or(Map([]))
    let steps = definition.steps.mapi((index, step) => {
      let record = records.get(step.id)
      StepDisplay::{
        step_id: step.id,
        name: if !step.name.is_empty() {
          step.name
        } else {
          "Run " +
          (match step.kind {
            Run(script) => script.run
            Action(action) => action.reference.render()
            Checkout => "moonhub/checkout@v1"
            SetupMoonBit(_) => "moonhub/setup-moonbit@v1"
          })
        },
        ordinal: index,
        state: record
        .map(row => row.get_name("state"))
        .unwrap_or(if completed { "skipped" } else { "pending" }),
        exit_code: record
        .map(row => (row.get_name("exit_code") : Int64).to_int())
        .unwrap_or(0),
        completed: record
        .map(row => {
          (row.get_name("state") : String) != "running" &&
          (row.get_name("state") : String) != "pending"
        })
        .unwrap_or(completed),
        started_at_ms: record.bind(row => {
          (row.get_name("started_at_ms") : Int64?)
        }),
        finished_at_ms: record.bind(row => {
          (row.get_name("finished_at_ms") : Int64?)
        }),
      }
    })
    JobDisplay::{
      id: id.to_string(),
      name: if definition.name.is_empty() {
        key
      } else {
        definition.name
      },
      needs: needs_by_key.get(key).unwrap_or([]),
      required_labels: definition.runs_on,
      completed,
      started_at_ms: row.get_name("started_at_ms"),
      finished_at_ms: row.get_name("finished_at_ms"),
      steps,
    }
  })
  RunDisplay::{
    title: if run.display_title.is_empty() {
      run.workflow_name
    } else {
      run.display_title
    },
    workflow_number: run.workflow_run_number,
    actor: row.get_name("actor_name"),
    event: run.context
    .map(context => context.event_name)
    .unwrap_or("workflow_dispatch"),
    now_ms: (self.clock)(),
    completed: run.state is Completed,
    started_at_ms: row.get_name("started_at_ms"),
    finished_at_ms: row.get_name("finished_at_ms"),
    jobs,
  }
}
