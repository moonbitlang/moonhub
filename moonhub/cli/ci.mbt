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
          #|List workflow runs.
          #|Example: moonhub ci list
        ),
        options=[repo_option()],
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
            about="Comma-separated job IDs or static matrix keys. Dependencies are included.",
          ),
          @argparse.OptionArg(
            "runner-group",
            about="Limit selected jobs and their dependencies to a granted runner group.",
          ),
          @argparse.OptionArg(
            "inputs-file",
            about="UTF-8 JSON object of up to 25 string, boolean or number inputs.",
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
async fn read_dispatch_inputs(path : String) -> Map[String, Json] {
  let text = read_text_input(path, 65535L, "--inputs-file")
  let value = @json.parse(text) catch {
    (_ : @json.ParseError) =>
      raise Invalid("inputs file must contain valid UTF-8 JSON")
  }
  guard value is Object(inputs) &&
    inputs.length() <= 25 &&
    inputs
    .values()
    .all(value => {
      match value {
        String(_) | True | False | Number(_, ..) => true
        _ => false
      }
    }) else {
    raise Invalid(
      "inputs file must contain an object of at most 25 string, boolean or number values",
    )
  }
  inputs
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
    "list" => ("\{base}/runs", None)
    "view" => ("\{base}/runs/\{id}", None)
    "logs" =>
      (
        "\{base}/runs/\{id}/logs/\{decimal(required(options, "attempt"))}?after=\{escape(required(options, "after"))}",
        None,
      )
    "run" => {
      let fields : Map[String, Json] = {
        "branch": Json(required(options, "branch")),
        "workflow": Json(required(options, "workflow")),
      }
      if option(options, "inputs-file") is Some(path) {
        fields["inputs"] = Json(read_dispatch_inputs(path))
      }
      if option(options, "jobs") is Some(value) {
        fields["jobs"] = ToJson::to_json(
          value.split(",").map(id => id.trim().to_owned()).collect(),
        )
      }
      if option(options, "runner-group") is Some(value) {
        fields["runner_group"] = Json(value)
      }
      ("\{base}/runs", Some(Json(fields)))
    }
    "rerun" =>
      (
        "\{base}/runs/\{id}/rerun",
        Some({ "failed_only": options.flags.get("failed").unwrap_or(false) }),
      )
    "cancel" => ("\{base}/runs/\{id}/cancel", Some({}))
    _ => raise Invalid("unsupported command")
  }
  request_and_render(
    server,
    token,
    path,
    body,
    allow_http~,
    json=options.flags.get("json").unwrap_or(false),
  )
  0
}
