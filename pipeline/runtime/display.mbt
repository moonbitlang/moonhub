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
  number : Int64,
) -> RunDisplay {
  let run = get_run(self.pool, actor, repo, number)
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let rows = tx.query_all(
        "SELECT j.id,j.job_key,j.status AS job_status,a.id AS attempt_id,a.started_at_ms,a.finished_at_ms FROM pipeline_job j LEFT JOIN pipeline_job_attempt a ON a.id=(SELECT latest.id FROM pipeline_job_attempt latest WHERE latest.job_id=j.id ORDER BY latest.number DESC LIMIT 1) WHERE j.run_id=? ORDER BY j.ordinal",
        params=[run.id],
      )
      let jobs : Array[JobDisplay] = []
      for row in rows {
        let id : Int64 = row.get_name("id")
        let key : String = row.get_name("job_key")
        let (definition, _) = saved_job(tx, run, id, key)
        let records = tx.query_all(
          "SELECT * FROM pipeline_step WHERE attempt_id=? ORDER BY ordinal",
          params=[(row.get_name("attempt_id") : Int64?).unwrap_or(0L)],
        )
        let steps = definition.steps.mapi((index, step) => {
          let record = records
            .iter()
            .find_first(row => (row.get_name("step_id") : String) == step.id)
          StepDisplay::{
            step_id: step.id,
            name: if !step.name.is_empty() {
              step.name
            } else {
              step.uses
              .map(value => "Run " + value)
              .unwrap_or("Run " + step.run)
            },
            ordinal: index,
            state: record
            .map(row => row.get_name("state"))
            .unwrap_or(
              if (row.get_name("job_status") : String) == "completed" {
                "skipped"
              } else {
                "pending"
              },
            ),
            exit_code: record
            .map(row => (row.get_name("exit_code") : Int64).to_int())
            .unwrap_or(0),
            completed: record
            .map(row => {
              (row.get_name("state") : String) != "running" &&
              (row.get_name("state") : String) != "pending"
            })
            .unwrap_or((row.get_name("job_status") : String) == "completed"),
            started_at_ms: record.bind(row => {
              (row.get_name("started_at_ms") : Int64?)
            }),
            finished_at_ms: record.bind(row => {
              (row.get_name("finished_at_ms") : Int64?)
            }),
          }
        })
        let needs = tx
          .query_all(
            "SELECT j.id FROM pipeline_job_need n JOIN pipeline_job j ON j.run_id=n.run_id AND j.job_key=n.needs_job_key WHERE n.run_id=? AND n.job_key=? ORDER BY j.ordinal",
            params=[run.id, key],
          )
          .map(row => (row.get_name("id") : Int64).to_string())
        jobs.push(JobDisplay::{
          id: id.to_string(),
          name: if definition.name.is_empty() {
            key
          } else {
            definition.name
          },
          needs,
          required_labels: definition.runs_on,
          completed: (row.get_name("job_status") : String) == "completed",
          started_at_ms: row.get_name("started_at_ms"),
          finished_at_ms: row.get_name("finished_at_ms"),
          steps,
        })
      }
      let timing = tx.query_one(
        "SELECT MIN(a.started_at_ms) AS started, MAX(a.finished_at_ms) AS finished FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id=a.job_id WHERE j.run_id=?",
        params=[run.id],
      )
      let user = tx.query_one("SELECT name_key FROM \"user\" WHERE id=?", params=[
        run.requested_by_user_id,
      ])
      RunDisplay::{
        title: if run.display_title.is_empty() {
          run.workflow_name
        } else {
          run.display_title
        },
        workflow_number: run.workflow_run_number,
        actor: user.get_name("name_key"),
        event: run.context
        .map(context => context.event_name)
        .unwrap_or("workflow_dispatch"),
        now_ms: (self.clock)(),
        completed: run.state is Completed,
        started_at_ms: timing.get_name("started"),
        finished_at_ms: if run.state is Completed {
          timing.get_name("finished")
        } else {
          None
        },
        jobs,
      }
    })
  })
}
