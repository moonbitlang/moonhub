///|
fn ci_command() -> @argparse.Command {
  let number = @argparse.PositionArg(
    "number",
    num_args=@argparse.ValueRange::single(),
    about="Workflow run number.",
  )
  @argparse.Command(
    "ci",
    about="Inspect workflow runs and logs. Use an execute token to control runs.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List up to 50 workflow runs. Use ci view NUMBER for the full context.
          #|Example: moonhub ci list
        ),
        options=[repo_option(), page_option()],
      ),
      @argparse.Command(
        "run",
        about=(
          #|Start a workflow on an existing branch.
          #|Example: moonhub ci run --branch main --workflow .github/workflows/build.yml
        ),
        options=[
          repo_option(),
          @argparse.OptionArg(
            "branch",
            required=true,
            about="Branch to run CI on.",
          ),
          @argparse.OptionArg(
            "workflow",
            required=true,
            about="Workflow file path.",
          ),
          @argparse.OptionArg(
            "jobs",
            about="Up to \{@dispatch.MaxJobs} comma-separated job IDs or static matrix keys. Dependencies are included.",
          ),
          @argparse.OptionArg(
            "runner-group",
            about="Limit selected jobs and their dependencies to a granted runner group.",
          ),
          @argparse.OptionArg(
            "inputs-file",
            about="UTF-8 JSON object with up to \{@dispatch.MaxInputs} inputs (\{@dispatch.DispatchInputValue::json_types().join(", ")}), at most \{@dispatch.MaxBytes} bytes.",
          ),
        ],
      ),
      @argparse.Command(
        "view",
        about=(
          #|Show run status and attempt IDs for ci logs.
          #|Example: moonhub ci view 42 --json
        ),
        positionals=[number],
        options=[repo_option()],
      ),
      @argparse.Command(
        "watch",
        about=(
          #|Wait for a run to finish and report its conclusion.
          #|Example: moonhub ci watch 42 --timeout 120
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "timeout",
            default_values=["300"],
            about="Maximum wait in seconds (1–86400).",
          ),
        ],
      ),
      @argparse.Command(
        "logs",
        about=(
          #|Read logs for a run attempt.
          #|Example: moonhub ci logs 42 --attempt 14
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "attempt",
            required=true,
            about="Attempt ID from ci view --json.",
          ),
          @argparse.OptionArg(
            "after",
            default_values=["0"],
            about="Log cursor. Continue with the returned next_cursor.",
          ),
        ],
      ),
      @argparse.Command(
        "acceptance",
        about=(
          #|Read structured RFC 0004 acceptance reports for a workflow run.
          #|Example: moonhub ci acceptance 42
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "attempt",
            about="Optional historical attempt ID within this run.",
          ),
        ],
      ),
      @argparse.Command(
        "reports",
        about=(
          #|Read structured step summaries and compiler/test annotations for a workflow run.
          #|Example: moonhub ci reports 42
        ),
        positionals=[number],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "attempt",
            about="Optional historical attempt ID within this run.",
          ),
        ],
      ),
      @argparse.Command(
        "rerun",
        about=(
          #|Rerun the saved workflow snapshot.
          #|Example: moonhub ci rerun 42 --failed
        ),
        positionals=[number],
        options=[repo_option()],
        flags=[
          @argparse.FlagArg(
            "failed",
            about="Rerun failed jobs and dependents, reusing successful prerequisites.",
          ),
        ],
      ),
      @argparse.Command(
        "cancel",
        about=(
          #|Cancel a workflow run.
          #|Example: moonhub ci cancel 42
        ),
        positionals=[number],
        options=[repo_option()],
      ),
    ],
  )
}

///|
async fn read_dispatch_inputs(path : String) -> @dispatch.DispatchInputs {
  let text = read_text_input(
    path,
    @dispatch.MaxBytes.to_int64(),
    "--inputs-file",
    ignore_bom=true,
  )
  let value = @json.parse(text, preserve_number_repr=true) catch {
    (_ : @json.ParseError) =>
      raise Invalid("inputs file must contain valid UTF-8 JSON")
  }
  @dispatch.DispatchInputs::decode(value) catch {
    @dispatch.InvalidDispatch(message) => raise Invalid(message)
  }
}

///|
async fn run_ci(
  action : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Int32 {
  let id = option(options, "number").map(decimal).unwrap_or("")
  if action == "watch" {
    return run_watch(
      "\{base}/runs/\{id}",
      options,
      server,
      token,
      allow_http~,
      merge_request=false,
    )
  }
  let (path, body) : (String, Json?) = match action {
    "list" => ("\{base}/runs?view=compact&page=\{page_number(options)}", None)
    "view" => ("\{base}/runs/\{id}", None)
    "logs" =>
      (
        "\{base}/runs/\{id}/logs/\{decimal(required(options, "attempt"))}?after=\{escape(required(options, "after"))}",
        None,
      )
    "acceptance" => {
      let query = match option(options, "attempt") {
        Some(attempt) => "?attempt=\{decimal(attempt)}"
        None => ""
      }
      ("\{base}/runs/\{id}/acceptance-reports\{query}", None)
    }
    "reports" => {
      let query = match option(options, "attempt") {
        Some(attempt) => "?attempt=\{decimal(attempt)}"
        None => ""
      }
      ("\{base}/runs/\{id}/reports\{query}", None)
    }
    "run" => {
      let request : @dispatch.CreateRunRequest = {
        branch: required(options, "branch"),
        workflow: required(options, "workflow"),
        inputs: if option(options, "inputs-file") is Some(path) {
          Some(read_dispatch_inputs(path))
        } else {
          None
        },
        jobs: option(options, "jobs").map(value => {
          @dispatch.SelectedJobs::decode(
            ToJson::to_json(
              value.split(",").map(id => id.trim().to_owned()).collect(),
            ),
          ) catch {
            @dispatch.InvalidDispatch(message) => raise Invalid(message)
          }
        }),
        runner_group: option(options, "runner-group"),
      }
      ("\{base}/runs", Some(ToJson::to_json(request)))
    }
    "rerun" =>
      (
        "\{base}/runs/\{id}/rerun",
        Some(
          ToJson::to_json(@v1.RerunRun::{
            failed_only: Some(options.flags.get("failed").unwrap_or(false)),
          }),
        ),
      )
    "cancel" =>
      (
        "\{base}/runs/\{id}/cancel",
        Some(ToJson::to_json(@v1.EmptyRequest::{ })),
      )
    _ => raise Invalid("unsupported command")
  }
  let result = request(server, token, path, body, allow_http~)
  let json = options.flags.get("json").unwrap_or(false)
  match action {
    "list" => {
      let page : @v1.PageResponse[@v1.CompactRun] = decode_response(result)
      if !json {
        for run in page.items {
          render_run(run.identity, run.state)
        }
      }
    }
    "view" => {
      let detail : @v1.RunDetail = decode_response(result)
      if !json {
        render_run(detail.run.identity, detail.run.state)
      }
      println(result.stringify())
      return 0
    }
    "logs" => {
      let page : @v1.LogPage = decode_response(result)
      if !json {
        for chunk in page.chunks {
          println(terminal_text(chunk.text, multiline=true))
        }
      }
    }
    "acceptance" => {
      let reports : @v1.RunAcceptanceReports = decode_response(result)
      if !json {
        if reports.reports.is_empty() {
          println("No acceptance reports for run #\{reports.run_number.0}.")
        } else {
          for item in reports.reports {
            println(
              "\{item.suite}\t\{item.summary_status}\t\{item.profile}\t\{item.job_name}\tattempt=\{item.attempt_id.0}",
            )
            for check in item.checks {
              println("  \{check.status}\t\{check.kind}\t\{check.id}")
            }
          }
        }
      }
    }
    "reports" => {
      let reports : @v1.RunReportsResponse = decode_response(result)
      if !json {
        if reports.jobs.is_empty() {
          println("No run reports for run #\{reports.run_number.0}.")
        } else {
          for job in reports.jobs {
            println(
              "\{job.job_name}\t\{job.job_status}\tattempt=\{job.attempt_id.0}",
            )
            for step in job.steps {
              for ann in step.annotations {
                let loc = if ann.file.is_empty() {
                  step.step_id
                } else {
                  "\{ann.file}:\{ann.start_line}"
                }
                println(
                  "  [\{ann.level}] \{loc}: \{terminal_text(ann.message)}",
                )
              }
            }
          }
        }
      }
    }
    _ => {
      let run : @v1.RunResponse = decode_response(result)
      if !json {
        render_run(run.identity, run.state)
      }
    }
  }
  if json {
    println(result.stringify())
  }
  0
}

///|
fn render_run(identity : @v1.RunIdentity, state : @v1.RunState) -> Unit {
  let status = match state {
    Queued => "queued"
    Running => "running"
    Completed(_) => "completed"
  }
  println("\{identity.number.0}\t\{status}\t\{terminal_text(identity.name)}")
}
