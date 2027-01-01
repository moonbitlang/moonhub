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
// Read the persisted expansion, never re-evaluate a matrix against current data.
// SSR and polling consume the same names, order and server-owned timestamps.
pub async fn Coordinator::read_display(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
) -> RunDisplay {
  let scope = @repository.repository_scope(self.pool, actor, repo)
  self.read_display_for_scope(scope.id, number)
}

///|
pub struct LiveRunSnapshot {
  run : Run
  reasons : Map[String, QueueReason]
  environments : Map[String, @environment.Definition]
  jobs : Array[JobRun]
  display : RunDisplay
  deployments : Array[JobDeployment]
}

///|
pub async fn Coordinator::read_live_snapshot(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : RunNumber,
) -> LiveRunSnapshot {
  let run = get_run(self.pool, actor, repo, number)
  let reasons = self.queue_reasons_for_run(run)
  let environments = @queries.job_environments(self.pool, run.id)
  let jobs = @queries.list_jobs(self.pool, run.id)
  let display = self.read_display_for_scope(run.repository_id, number)
  let deployments = job_deployments_for_run(self.pool, actor, run)
  { run, reasons, environments, jobs, display, deployments, }
}

///|
async fn Coordinator::read_display_for_scope(
  self : Coordinator,
  repository_id : @domain.RepositoryId,
  number : RunNumber,
) -> RunDisplay {
  let (row, rows, records, edges) = self.pool.with_read_snapshot(snapshot => {
    guard @queries.load_display_rows(snapshot, repository_id, number)
      is Some(record) else {
      raise @domain.NotFound(message="pipeline run not found")
    }
    record
  })
  let run = row.run
  let definitions : Map[String, @workflow.Job] = Map([])
  for job in run.definition.jobs {
    definitions[job.id] = job
  }
  let steps_by_attempt : Map[AttemptId, Map[String, @queries.DisplayStep]] = Map([],
  )
  for record in records {
    guard record.exit_code.to_int().to_int64() == record.exit_code else {
      raise InvalidRecord
    }
    let attempt : AttemptId = record.attempt_id
    let steps = steps_by_attempt.get_or_init(attempt, () => Map([]))
    steps[record.step_id] = record
  }
  let needs_by_key : Map[String, Array[String]] = Map([])
  for edge in edges {
    let needs = needs_by_key.get_or_init(edge.job_key, () => [])
    needs.push(edge.needs_id.to_string())
  }
  let jobs = rows.map(row => {
    let id = row.id
    let key : String = row.job_key
    let definition = row.definition.unwrap_or_else(() => {
      definitions.get(key).unwrap_or_else(() => raise InvalidRecord)
    })
    let completed = row.job_status is Completed
    let records = row.attempt_id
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
        .map(row => row.state)
        .unwrap_or(if completed { "skipped" } else { "pending" }),
        exit_code: record
        .map(row => (row.exit_code : Int64).to_int())
        .unwrap_or(0),
        completed: record
        .map(row => {
          (row.state : String) != "running" && (row.state : String) != "pending"
        })
        .unwrap_or(completed),
        started_at_ms: record.bind(row => (row.started_at_ms : Int64?)),
        finished_at_ms: record.bind(row => (row.finished_at_ms : Int64?)),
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
      started_at_ms: row.started_at_ms,
      finished_at_ms: row.finished_at_ms,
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
    actor: row.actor_name,
    event: run.context
    .map(context => context.event_name)
    .unwrap_or("workflow_dispatch"),
    now_ms: (self.clock)(),
    completed: run.state is Completed(_),
    started_at_ms: row.started_at_ms,
    finished_at_ms: row.finished_at_ms,
    jobs,
  }
}
