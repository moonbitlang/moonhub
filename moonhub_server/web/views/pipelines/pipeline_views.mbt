///|
priv struct PipelineJobPage {
  job : @runtime.JobRun
  display : @runtime.JobDisplay
  report : @protocol.JobReport
  logs : @v1.LogPage?
  reason : @runtime.QueueReason?
}

///|
fn queue_reason_text(reason : @runtime.QueueReason) -> String {
  match reason {
    @runtime.WaitingConcurrency =>
      "Waiting for the previous run in this concurrency group to finish."
    @runtime.WaitingMatrixCapacity =>
      "Waiting for an available matrix parallel slot."
    @runtime.ContainerIsolationUnavailable =>
      "Waiting for an authorized isolated Linux CI container provider."
    @runtime.WaitingApproval => "Waiting for deployment environment approval."
    @runtime.WaitingDependencies => "Waiting for dependency jobs to succeed."
    @runtime.RequesterUnavailable =>
      "The requester no longer has permission to run this job, or the repository is not ready."
    @runtime.NoAuthorizedProvider =>
      "No provider is authorized for this repository."
    @runtime.RunnerGroupUnavailable =>
      "The requested runner group is unknown, has no providers, or is not authorized for this repository."
    @runtime.NoMatchingLabels =>
      "No authorized provider matches all required job labels."
    @runtime.EnvironmentUnavailable =>
      "No authorized provider offers this job's saved execution image. Restore a matching environment before running this snapshot."
    @runtime.ProvidersPaused => "All matching providers are paused."
    @runtime.ProvidersBusy =>
      "All matching providers are busy with another job."
    @runtime.NoRecentProviderContact =>
      "No idle matching provider has contacted the server in the last minute."
    @runtime.AwaitingClaim =>
      "Waiting for an available provider to claim this job."
  }
}

///|
fn pipeline_html(value : String) -> String {
  let out = StringBuilder()
  for ch in value {
    match ch {
      '&' => out.write_string("&amp;")
      '<' => out.write_string("&lt;")
      '>' => out.write_string("&gt;")
      '"' => out.write_string("&quot;")
      '\'' => out.write_string("&#39;")
      _ => out.write_char(ch)
    }
  }
  out.to_string()
}

///|
fn pipeline_run_state(state : @runtime.RunState) -> String {
  match state {
    Queued => "queued"
    Running => "running"
    Completed(_) => "completed"
  }
}

///|
fn pipeline_conclusion(value : @runtime.Conclusion?) -> String {
  value.map(c => c.to_string()).unwrap_or("")
}

///|
fn pipeline_result(state : @runtime.RunState) -> String {
  match state {
    Completed(c) => c.to_string()
    _ => pipeline_run_state(state)
  }
}

///|
fn pipeline_result_badge(state : @runtime.RunState) -> @moonback.Html {
  let result = pipeline_result(state)
  let (label, tone) = match state {
    Queued => ("Queued", @web_ui.Pending)
    Running => ("Running", @web_ui.Pending)
    Completed(Success) => ("Passed", @web_ui.Passed)
    Completed(Failure) => ("Failed", @web_ui.Failed)
    Completed(TimedOut) => ("Timed out", @web_ui.Failed)
    Completed(Lost) => ("Runner lost", @web_ui.Failed)
    Completed(Cancelled) => ("Cancelled", @web_ui.Neutral)
  }
  @web_ui.status_badge(result, label, tone)
}

///|
fn render_pipeline_list(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  runs : Array[@runtime.Run],
  manager : Bool,
  push_enabled : Bool,
  csrf : String,
  events : Array[@runtime.TriggerEvent],
  tab : String,
  variables~ : Array[@runtime.RepositoryVariable],
  page : Int64,
  status : String,
  branch : String,
  workflow : String,
  saved : Bool,
  workflows~ : Array[@pipeline.WorkflowSummary] = [],
  fork_pr_check_policy~ : String = "disabled",
) -> @moonback.Html {
  let base = @web_ui.repo_link(scope.repo) + "/pipelines"
  @web_ui.layout(
    "Actions",
    assets,
    Html(b => {
      b <+ "<div class=\"page-heading page-heading--actions\"><h1>Actions</h1>"
      if manager && tab == "runs" {
        b <+ "<a class=\"button-link\" href=\"\{base}/new\">Run workflow</a>"
      } else if manager && tab == "variables" {
        b <+
          "<a class=\"button-link\" href=\"\{@web_ui.repo_link(scope.repo)}/settings/variables\">Manage variables</a>"
      }
      b <+ "</div>"
      if tab != "settings" {
        b <+ "<nav class=\"page-tabs\" aria-label=\"Actions views\">"
        for
          (key, label) in [
            ("runs", "Runs"),
            ("events", "Trigger events"),
            ("variables", "Variables"),
          ] {
          b <+ "<a href=\"\{base}?tab=\{key}\""
          if tab == key {
            b <+ " aria-current=\"page\""
          }
          b <+ ">\{label}</a>"
        }
        b <+ "</nav>"
      }
      if tab == "settings" {
        b <+
          "<section class=\"bounded-section\"><h2>Automatic workflows</h2><p class=\"muted\">Choose whether repository owners and administrators can trigger workflows by pushing code.</p>"
        if saved {
          b <+
            "<p class=\"settings-success\" role=\"status\">Actions settings saved.</p>"
        }
        b <+
          "<form class=\"form-stack\" method=\"post\" action=\"\{base}/settings\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><label class=\"checkbox-field\"><input type=\"checkbox\" name=\"push_enabled\" value=\"1\""
        if push_enabled {
          b <+ " checked"
        }
        b <+
          "><span>Run push workflows</span></label><label class=\"field\"><span>Fork pull request checks</span><select name=\"fork_pr_check_policy\">"
        for
          (value, label) in [
            ("disabled", "Disabled (do not run checks for fork PRs)"),
            (
              "approval_required", "Require manager approval (untrusted, no secrets or write tokens)",
            ),
            (
              "untrusted", "Run automatically under untrusted policy (no secrets or write tokens)",
            ),
          ] {
          b <+ "<option value=\"\{value}\""
          if value == fork_pr_check_policy {
            b <+ " selected"
          }
          b <+ ">\{label}</option>"
        }
        b <+
          "</select></label><p class=\"muted\">Fork PR checks always run under untrusted isolation without target repository secrets, OIDC tokens, or write-capable job tokens. Provider access and matching job labels still apply.</p><div><button type=\"submit\">Save settings</button></div></form></section>"
      } else if tab == "events" {
        b <+
          "<p class=\"page-subtitle\">Automatic workflow triggers and their outcomes. Automatic push runs require push workflows to be enabled and a push by a repository owner or team administrator.</p><ul class=\"event-list\">"
        for event in events {
          b <+
            "<li><div class=\"record-title\"><code>\{event.reference}</code><span class=\"muted\">\{event.state}</span></div><p><a class=\"path\" href=\"\{@web_ui.repo_link(scope.repo)}/commit/\{event.commit_sha}\">\{event.commit_sha[:12].to_owned()}</a>"
          if event.reference.strip_prefix("refs/heads/") is Some(branch) {
            b <+
              " · <a href=\"\{base}?tab=runs&amp;branch=\{@web_context.url_escape_path(branch.to_owned())}\">View branch runs</a>"
          }
          b <+ "</p>"
          b <+ "\{@web_ui.timestamp(event.created_at, relative=true)}"
          for run in event.runs {
            b <+
              "<p><a href=\"\{base}/\{run.number.to_string()}\">#\{run.number.to_string()} · \{run.workflow_name}</a> \{pipeline_result_badge(run.state)}</p>"
          }
          if event.runs.is_empty() && event.state == "processed" {
            if !event.error.is_empty() {
              b <+ "<p class=\"muted\">\{event.error}</p>"
            } else {
              b <+
                "<p class=\"muted\">No workflow run was created for this event.</p>"
            }
          } else if !event.error.is_empty() {
            b <+
              "<details class=\"event-diagnostic\"><summary>Workflow trigger diagnostics</summary><p>\{event.error}</p></details>"
          }
          b <+ "</li>"
        }
        if events.is_empty() {
          b <+ "<li class=\"empty-state\"><h2>No trigger events yet</h2></li>"
        }
        b <+ "</ul>"
      } else if tab == "variables" {
        b <+ "\{render_repository_variable_list(variables, None)}"
      } else {
        b <+
          "<form class=\"list-filters\" method=\"get\"><input type=\"hidden\" name=\"tab\" value=\"runs\"><label class=\"field\"><span>Status</span><select name=\"status\">"
        for
          (key, label) in [
            ("", "All statuses"),
            ("running", "Running"),
            ("queued", "Queued"),
            ("success", "Passed"),
            ("failure", "Failed"),
            ("cancelled", "Cancelled"),
            ("timed_out", "Timed out"),
            ("lost", "Runner lost"),
          ] {
          b <+ "<option value=\"\{key}\""
          if key == status {
            b <+ " selected"
          }
          b <+ ">\{label}</option>"
        }
        b <+
          "</select></label><label class=\"field\"><span>Branch</span><input name=\"branch\" value=\"\{branch}\" placeholder=\"All branches\"></label><label class=\"field\"><span>Workflow file</span><input name=\"workflow\" value=\"\{workflow}\" placeholder=\"All workflows\"></label><button class=\"secondary-button\" type=\"submit\">Filter</button><a href=\"\{base}\">Reset</a></form><ul class=\"run-list\">"
        for i, run in runs {
          if i >= 50 {
            break
          }
          b <+
            "<li><div class=\"run-identity\">\{pipeline_result_badge(run.state)}<div><a class=\"record-title\" href=\"\{base}/\{run.number.to_string()}\">#\{run.number.to_string()} · \{run.workflow_name}</a><p class=\"record-meta\"><span>\{run.source_branch}</span><a class=\"path\" href=\"\{@web_ui.repo_link(scope.repo)}/commit/\{run.commit_sha}\">\{run.commit_sha[:12].to_owned()}</a></p></div></div>\{@web_ui.timestamp(run.created_at, relative=true)}</li>"
        }
        if runs.is_empty() {
          if status.is_empty() && branch.is_empty() && workflow.is_empty() {
            b <+
              "<li class=\"empty-state\"><h2>No pipeline runs yet</h2><p>Run a workflow or push code as a repository owner or team administrator to an enabled workflow to get started. <a href=\"\{base}?tab=events\">View trigger events</a></p></li>"
          } else {
            b <+
              "<li class=\"empty-state\"><h2>No matching runs</h2><p>Change your filters or reset them to see all runs.</p></li>"
          }
        }
        b <+
          "</ul><nav class=\"pagination\" aria-label=\"Pipeline pagination\">"
        let filters = "tab=runs&status=" +
          @web_context.url_escape_path(status) +
          "&branch=" +
          @web_context.url_escape_path(branch) +
          "&workflow=" +
          @web_context.url_escape_path(workflow)
        if page > 1L {
          b <+
            "<a href=\"\{base}?\{filters}&amp;page=\{(page - 1L).to_string()}\">Newer runs</a>"
        }
        if runs.length() > 50 {
          b <+
            "<a href=\"\{base}?\{filters}&amp;page=\{(page + 1L).to_string()}\">Older runs</a>"
        }
        b <+ "</nav>"
      }
    }),
    head_end=@web_assets.repository_assets_head(assets),
    current_user=Some(user),
    sidebar_content=if tab == "runs" {
      Some(
        Html(b => {
          let current_paths : Map[String, Bool] = Map([])
          b <+
            "<nav class=\"nav-group workflow-navigation\" aria-label=\"Workflows\"><p class=\"nav-group-label\">Workflows</p>"
          b <+
            "<a class=\"nav-item\" href=\"\{base}?tab=runs&amp;status=\{@web_context.url_escape_path(status)}&amp;branch=\{@web_context.url_escape_path(branch)}\""
          if workflow.is_empty() {
            b <+ " aria-current=\"page\""
          }
          b <+ ">All workflows</a>"
          for item in workflows {
            current_paths[item.path] = true
            b <+
              "<a class=\"nav-item\" href=\"\{base}?tab=runs&amp;workflow=\{@web_context.url_escape_path(item.path)}&amp;status=\{@web_context.url_escape_path(status)}&amp;branch=\{@web_context.url_escape_path(branch)}\""
            if workflow == item.path {
              b <+ " aria-current=\"page\""
            }
            b <+ ">\{item.name}</a>"
          }
          if workflows.is_empty() {
            b <+ "<p class=\"muted\">No workflows on the default branch.</p>"
          }
          b <+ "</nav>"
          let historical : Array[(String, String)] = []
          let seen_historical : Map[String, Bool] = Map([])
          for i, run in runs {
            if i >= 50 {
              break
            }
            if !current_paths.contains(run.workflow_path) &&
              !seen_historical.contains(run.workflow_path) {
              seen_historical[run.workflow_path] = true
              historical.push((run.workflow_path, run.workflow_name))
            }
          }
          if !historical.is_empty() {
            b <+
              "<nav class=\"nav-group workflow-navigation\" aria-label=\"Workflows in this view\"><p class=\"nav-group-label\">Historical workflows</p>"
            for entry in historical {
              let (wf_path, wf_name) = entry
              b <+
                "<a class=\"nav-item\" href=\"\{base}?tab=runs&amp;workflow=\{@web_context.url_escape_path(wf_path)}&amp;status=\{@web_context.url_escape_path(status)}&amp;branch=\{@web_context.url_escape_path(branch)}\""
              if workflow == wf_path {
                b <+ " aria-current=\"page\""
              }
              b <+ ">\{wf_name}</a>"
            }
            b <+ "</nav>"
          }
        }),
      )
    } else {
      None
    },
    navigation=@web_ui.RepositoryNavigation(
      scope.repo,
      match tab {
        "settings" => "action-settings"
        "events" => "pipeline-events"
        "variables" => "pipeline-variables"
        _ => "pipeline-runs"
      },
      manager,
    ),
  )
}

///|
fn run_status_label(value : String) -> String {
  match value {
    "success" => "Success"
    "failure" => "Failure"
    "timed_out" => "Timed out"
    "lost" => "Runner lost"
    "leased" | "running" => "In progress"
    "cancelled" => "Cancelled"
    "pending" => "Pending"
    "waiting" => "Waiting"
    "queued" => "Queued"
    "skipped" => "Skipped"
    "completed" => "Completed"
    _ => value
  }
}

///|
fn render_pipeline_form(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  csrf : String,
  choices : @pipeline.DispatchChoices,
  workflow : String,
  values : Map[String, String],
  error : String?,
) -> @moonback.Html {
  let base = @web_ui.repo_link(scope.repo) + "/pipelines"
  let available = choices.workflows.filter(choice => choice.reason.is_empty())
  let selected = if available.any(choice => choice.path == workflow) {
    workflow
  } else {
    available.get(0).map(choice => choice.path).unwrap_or("")
  }
  let selected_choice = available
    .iter()
    .find_first(choice => choice.path == selected)
  @web_ui.layout(
    "Run workflow",
    assets,
    Html(b => {
      b <+
        "<a class=\"back-link\" href=\"\{base}\">Back to Actions</a><div class=\"page-heading\"><div><h1>Run workflow</h1><p class=\"page-subtitle\">Select a branch, then a workflow available on that revision.</p></div></div>"
      if error is Some(message) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{message}</p>"
      }
      b <+
        "<section class=\"bounded-section\"><form class=\"form-stack\" method=\"get\" action=\"\{base}/new\" data-auto-submit><label class=\"field\"><span>Branch</span><select aria-label=\"Branch\" name=\"branch\" required>"
      for branch in choices.branches {
        b <+ "<option value=\"\{branch}\""
        if choices.branch == branch {
          b <+ " selected"
        }
        b <+ ">\{branch}</option>"
      }
      if !choices.branch.is_empty() &&
        !choices.branches.contains(choices.branch) {
        b <+
          "<option selected value=\"\{choices.branch}\">\{choices.branch} — unavailable</option>"
      }
      b <+ "</select></label>"
      if !available.is_empty() {
        b <+
          "<label class=\"field\"><span>Workflow</span><select aria-label=\"Workflow\" name=\"workflow\" required>"
        for choice in available {
          b <+ "<option value=\"\{choice.path}\""
          if choice.path == selected {
            b <+ " selected"
          }
          b <+ ">\{choice.name} · \{choice.path}</option>"
        }
        b <+ "</select></label>"
      }
      b <+
        "<button class=\"secondary-button no-js-submit\" type=\"submit\">Load workflows and inputs</button></form>"
      if choices.commit.is_empty() {
        b <+
          "<div class=\"empty-state\"><h2>\{if choices.branch.is_empty() { "No branches with commits" } else { "Selected branch is unavailable" }}</h2><p>\{if choices.branch.is_empty() { "Push a commit before running a workflow." } else { "Choose another branch to reload available workflows." }}</p></div>"
      } else {
        b <+
          "<p class=\"record-meta\">Revision <a class=\"path\" href=\"\{@web_ui.repo_link(scope.repo)}/commit/\{choices.commit}\">\{choices.commit[:12].to_owned()}</a>. The branch is checked again when the run is created.</p>"
        if available.is_empty() {
          b <+
            "<div class=\"empty-state\"><h2>No manually runnable workflows</h2><p>Add workflow_dispatch to a valid workflow, or select another branch.</p></div>"
        } else {
          b <+
            "<form class=\"form-stack\" method=\"post\" action=\"\{base}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"branch\" value=\"\{choices.branch}\"><input type=\"hidden\" name=\"workflow\" value=\"\{selected}\">"
          if selected_choice is Some(choice) {
            b <+ "<label class=\"field\"><span>Job</span><select name=\"job\">"
            if choice.dispatch {
              b <+ "<option value=\"\">All workflow jobs</option>"
            }
            for id in choice.jobs {
              b <+ "<option value=\"\{id}\""
              if values.get("__job") == Some(id) {
                b <+ " selected"
              }
              b <+ ">\{id}</option>"
            }
            b <+
              "</select><span class=\"muted\">Selected jobs include their dependencies. The original workflow and source commit are saved unchanged.</span></label>"
            for input in choice.inputs {
              let name = input.name
              let default_value = match input.default {
                Some(String(text)) => text
                Some(value) => value.stringify()
                None =>
                  match input.kind {
                    "boolean" => "false"
                    "number" => if input.required { "" } else { "0" }
                    "choice" => input.options.get(0).unwrap_or("")
                    _ => ""
                  }
              }
              let value = values.get(name).unwrap_or(default_value)
              b <+ "<label class=\"field\"><span>\{name}"
              if input.required {
                b <+ " (required)"
              }
              b <+ "</span>"
              if input.kind == "boolean" ||
                input.kind == "choice" ||
                input.kind == "environment" {
                let options = if input.kind == "boolean" {
                  ["false", "true"]
                } else if input.kind == "environment" {
                  choices.environments
                } else {
                  input.options
                }
                b <+ "<select name=\"input:\{name}\""
                if input.required {
                  b <+ " required"
                }
                b <+ ">"
                let selected = if input.kind == "environment" {
                  options
                  .iter()
                  .find_first(option => option.to_lower() == value.to_lower())
                  .unwrap_or(value)
                } else {
                  value
                }
                if input.kind == "environment" &&
                  (!input.required || selected.is_empty()) {
                  b <+ "<option value=\"\""
                  if selected.is_empty() {
                    b <+ " selected"
                  }
                  let label = if input.required {
                    "Choose an environment"
                  } else {
                    "No environment"
                  }
                  b <+ ">\{label}</option>"
                }
                if !options.contains(selected) &&
                  (input.kind != "environment" || !selected.is_empty()) {
                  b <+
                    "<option value=\"\{value}\" selected>\{value} (invalid)</option>"
                }
                for option in options {
                  b <+ "<option value=\"\{option}\""
                  if option == selected {
                    b <+ " selected"
                  }
                  b <+ ">\{option}</option>"
                }
                b <+ "</select>"
              } else {
                b <+ "<input name=\"input:\{name}\" value=\"\{value}\""
                if input.kind == "number" {
                  let parsed = @json.parse(value.trim()) catch {
                    _ => Json::null()
                  }
                  if value.is_empty() ||
                    (
                      parsed is Number(number, ..) &&
                      !number.is_nan() &&
                      !number.is_inf()
                    ) {
                    b <+ " type=\"number\" step=\"any\""
                  } else {
                    b <+
                      " type=\"text\" inputmode=\"decimal\" aria-invalid=\"true\""
                  }
                }
                if input.required {
                  b <+ " required"
                }
                b <+ ">"
              }
              if !input.description.is_empty() {
                b <+ "<span class=\"muted\">\{input.description}</span>"
              }
              b <+ "</label>"
            }
          }
          b <+
            "<div class=\"form-actions\"><button type=\"submit\">Run workflow</button><a href=\"\{base}\">Cancel</a></div></form>"
        }
        if choices.workflows.any(choice => !choice.reason.is_empty()) {
          b <+
            "<details class=\"secondary-details\"><summary>Unavailable workflows</summary><ul>"
          for choice in choices.workflows {
            if !choice.reason.is_empty() {
              b <+ "<li><code>\{choice.path}</code><p>\{choice.reason}</p></li>"
            }
          }
          b <+ "</ul></details>"
        }
      }
      b <+ "</section>"
    }),
    head_end=@web_assets.repository_assets_head(assets),
    current_user=Some(user),
    navigation=@web_ui.RepositoryNavigation(scope.repo, "pipelines", true),
  )
}

///|
fn pipeline_duration(
  start : Int64?,
  finish : Int64?,
  now : Int64,
  completed : Bool,
) -> String {
  if completed && finish is None {
    return "—"
  }
  guard start is Some(start) else { return "—" }
  let elapsed = (finish.unwrap_or(now) - start) / 1000L
  let seconds = if elapsed < 0L { 0L } else { elapsed }
  if seconds >= 3600L {
    "\{seconds / 3600L}h \{seconds % 3600L / 60L}m \{seconds % 60L}s"
  } else if seconds >= 60L {
    "\{seconds / 60L}m \{seconds % 60L}s"
  } else {
    "\{seconds}s"
  }
}

///|
fn render_pipeline_reports(
  report : @protocol.JobReport,
  repo : @domain.RepoId,
  steps : Array[@runtime.StepDisplay],
) -> @moonback.Html {
  Html(b => {
    if report.truncated {
      b <+
        "<p class=\"settings-notice\">Some report content was omitted because the job report limit was reached.</p>"
    }
    if !report.entries.is_empty() {
      b <+
        "<section class=\"job-reports\" aria-label=\"Job reports\"><h3>Step summary</h3>"
      for entry in report.entries {
        let name = steps
          .iter()
          .find_first(step => step.step_id == entry.step_id)
          .map(step => step.name)
          .unwrap_or(entry.step_id)
        if !entry.summary.is_empty() {
          b <+
            "<section data-summary-step=\"\{entry.step_id}\"><h4>\{name}</h4><div class=\"markdown-body\">\{@web_ui.markdown(entry.summary,repo=Some(repo))}</div></section>"
        }
      }
      if report.entries.any(entry => !entry.annotations.is_empty()) {
        b <+ "<h3>Annotations</h3><ul class=\"job-annotations\">"
        for entry in report.entries {
          let name = steps
            .iter()
            .find_first(step => step.step_id == entry.step_id)
            .map(step => step.name)
            .unwrap_or(entry.step_id)
          for annotation in entry.annotations {
            b <+
              "<li data-annotation-severity=\"\{annotation.severity}\"><strong>\{annotation.severity}</strong> · <span>\{name}</span>"
            if !annotation.title.is_empty() {
              b <+ "<h4>\{annotation.title}</h4>"
            }
            if !annotation.file.is_empty() {
              b <+ "<p><code>\{annotation.file}</code>"
            } else {
              b <+ "<p>"
            }
            if annotation.line > 0 {
              b <+ " · line \{annotation.line.to_string()}"
            }
            if annotation.end_line > annotation.line {
              b <+ "–\{annotation.end_line.to_string()}"
            }
            if annotation.column > 0 {
              b <+ " · column \{annotation.column.to_string()}"
            }
            if annotation.end_column > 0 &&
              annotation.end_column != annotation.column {
              b <+ "–\{annotation.end_column.to_string()}"
            }
            b <+ "</p><pre>\{annotation.message}</pre></li>"
          }
        }
        b <+ "</ul>"
      }
      b <+ "</section>"
    }
  })
}

///|
fn render_pipeline_detail(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  run : @runtime.Run,
  presentation : @runtime.RunDisplay,
  jobs : Array[PipelineJobPage],
  manager : Bool,
  csrf : String,
  merge : @runtime.MergeCheckContext?,
  deployments~ : Array[@runtime.JobDeployment] = [],
  attempts~ : Array[@runtime.Run] = [],
  environments~ : Map[String, @environment.Definition] = Map([]),
  selected~ : String = "",
  selected_step~ : String = "",
  rerun_error~ : String? = None,
  rerun_change~ : @runtime.RerunEnvironmentChange? = None,
  deployment_error~ : String? = None,
) -> @moonback.Html {
  let repo_base = @web_ui.repo_link(scope.repo)
  let base = repo_base + "/pipelines/" + run.number.to_string()
  let selected = if jobs.any(page => page.display.id == selected) {
    selected
  } else {
    ""
  }
  let result = pipeline_result(run.state)
  @web_ui.layout(
    presentation.title,
    assets,
    Html(b => {
      b <+
        $|<section class="actions-run" data-pipeline-run data-deployment-signature="\{ToJson::to_json(deployments).stringify()}" data-run-url="\{base}" data-run-phase="\{pipeline_run_state(run.state)}" data-now-ms="\{presentation.now_ms.to_string()}">
      b <+
        $|<a class="run-workflow-link" href="\{repo_base}/pipelines?workflow=\{@web_context.url_escape_path(run.workflow_path)}"><span aria-hidden="true">←</span> \{run.workflow_name}</a><header class="run-heading"><h1><span class="run-status" data-run-state data-state="\{result}" aria-label="\{run_status_label(result)}">\{run_status_label(result)}</span><span>\{presentation.title}</span><span class="run-number">#\{presentation.workflow_number.map(n => n.to_string()).unwrap_or("—")}</span></h1><div class="run-actions">
      if attempts.length() > 1 {
        b <+
          $|<details class="run-menu" data-dismissable><summary>Attempt \{run.run_attempt.to_string()}</summary><div class="run-menu-panel">
        for attempt in attempts {
          b <+
            $|<a href="\{repo_base}/pipelines/\{attempt.number.to_string()}">Attempt \{attempt.run_attempt.to_string()}</a>
        }
        b <+ "</div></details>"
      }
      if manager {
        b <+
          $|<form data-run-cancel method="post" action="\{base}/cancel"
        if run.state is Completed(_) {
          b <+ " hidden"
        }
        b <+
          $|><input type="hidden" name="csrf_token" value="\{csrf}"><button class="secondary-button" type="submit">Cancel workflow</button></form>
        if !run.context
          .map(context => context.event_name == "merge_group")
          .unwrap_or(false) {
          b <+
            $|<form data-run-rerun method="post" action="\{base}/rerun"
          if !(run.state is Completed(_)) {
            b <+ " hidden"
          }
          b <+
            $|><input type="hidden" name="csrf_token" value="\{csrf}"><button class="secondary-button" type="submit">Re-run all jobs</button>
          if merge is None ||
            !attempts.any(attempt => attempt.run_attempt > run.run_attempt) {
            b <+
              $|<button class="secondary-button" type="submit" name="failed_only" value="true">Re-run failed jobs</button>
          }
          if rerun_change is Some(Changed | MayChange) {
            b <+
              $|<details class="run-menu" data-dismissable><summary aria-label="Re-run options"><span class="ui-icon" data-icon="ellipsis" aria-hidden="true"></span></summary><div class="run-menu-panel"><button class="secondary-button" type="submit" name="use_saved_runner" value="true">Re-run with saved runner images</button></div></details>
          }
          b <+ "</form>"
        }
      }
      b <+
        $|</div></header><p class="settings-notice" data-update-error role="status" hidden></p>
      if deployment_error is Some(message) {
        b <+ "\{@web_ui.form_error(message)}"
      }
      if rerun_error is Some(message) {
        b <+ "\{@web_ui.form_error(message)}"
        if merge is Some(merge) {
          b <+
            $|<p><a href="\{repo_base}/merge-requests/\{merge.number.to_string()}">View current pull request</a></p>
        }
      }
      b <+
        $|<div class="pipeline-workspace"><details class="run-navigation" open><summary>Run navigation</summary><nav class="job-navigation" aria-label="Workflow run"><a href="\{base}" data-run-summary-link
      if selected.is_empty() {
        b <+ " aria-current=\"page\""
      }
      b <+
        $|><span class="ui-icon" data-icon="list" aria-hidden="true"></span>Summary</a><a href="\{base}#all-jobs" data-run-summary-link><span class="ui-icon" data-icon="terminal" aria-hidden="true"></span>All jobs</a><a href="\{repo_base}/blob/\{run.commit_sha}/\{@web_context.url_escape_path(run.workflow_path)}"><span class="ui-icon" data-icon="file" aria-hidden="true"></span>Workflow file</a><h2>Jobs</h2>
      for page in jobs {
        let display = pipeline_result_from_job(page.job)
        b <+
          $|<a href="\{base}?job=\{page.display.id}" data-job-select="\{page.display.id}"
        if page.display.id == selected {
          b <+ " aria-current=\"page\""
        }
        b <+
          $|><span class="run-status" data-nav-job-state data-state="\{display}" aria-label="\{run_status_label(display)}">\{run_status_label(display)}</span><span>\{page.display.name}</span></a>
      }
      b <+
        $|</nav></details><div class="pipeline-content"><section data-run-summary
      if !selected.is_empty() {
        b <+ " hidden"
      }
      b <+
        $|><h2 class="run-panel-title">\{run.workflow_name}</h2><div class="run-summary-card"><p class="run-trigger">\{if presentation.event == "workflow_dispatch" { "Manually triggered" } else { "Triggered via " + presentation.event }} \{@web_ui.timestamp(run.created_at)} by <a href="/\{presentation.actor}">\{presentation.actor}</a></p><div class="run-summary-metadata"><div><span>Status</span><strong data-summary-state>\{run_status_label(result)}</strong></div><div><span>Branch</span><a href="\{repo_base}/tree/\{@web_context.url_escape_path(run.source_branch)}">\{run.source_branch}</a></div><div><span>Commit</span><a class="path" href="\{repo_base}/commit/\{run.commit_sha}">\{run.commit_sha[:7].to_owned()}</a></div><div><span>Duration</span><strong data-duration data-completed="\{presentation.completed.to_string()}" data-start-ms="\{presentation.started_at_ms.map(n => n.to_string()).unwrap_or("")}" data-finish-ms="\{presentation.finished_at_ms.map(n => n.to_string()).unwrap_or("")}">\{pipeline_duration(presentation.started_at_ms,presentation.finished_at_ms,presentation.now_ms,presentation.completed)}</strong></div></div></div>
      if merge is Some(merge) {
        b <+
          $|<p><a href="\{repo_base}/merge-requests/\{merge.number.to_string()}?tab=checks&amp;base_sha=\{merge.merge_base_sha}&amp;head_sha=\{merge.source_sha}&amp;target=\{@web_context.url_escape_path(merge.target_branch)}&amp;target_sha=\{merge.target_sha}#pr-checks">Pull request #\{merge.number.to_string()}</a></p>
      }
      b <+
        $|<section id="all-jobs" class="run-graph" aria-label="Jobs dependency graph"><h3>Jobs</h3><ol>
      for page in jobs {
        let display = pipeline_result_from_job(page.job)
        b <+
          $|<li data-graph-job="\{page.display.id}">
        if !page.display.needs.is_empty() {
          b <+ "<div class=\"run-job-needs\">Needs: "
          for index, need in page.display.needs {
            if index > 0 {
              b <+ ", "
            }
            if jobs.iter().find_first(item => item.display.id == need)
              is Some(parent) {
              b <+
                $|<a href="\{base}?job=\{need}">\{parent.display.name}</a>
            }
          }
          b <+ "</div>"
        }
        b <+
          $|<a class="run-graph-job" href="\{base}?job=\{page.display.id}" data-job-select="\{page.display.id}"><span class="run-status" data-graph-state data-state="\{display}" aria-label="\{run_status_label(display)}">\{run_status_label(display)}</span><strong>\{page.display.name}</strong><span data-duration data-completed="\{page.display.completed.to_string()}" data-start-ms="\{page.display.started_at_ms.map(n => n.to_string()).unwrap_or("")}" data-finish-ms="\{page.display.finished_at_ms.map(n => n.to_string()).unwrap_or("")}">\{pipeline_duration(page.display.started_at_ms,page.display.finished_at_ms,presentation.now_ms,page.display.completed)}</span></a></li>
      }
      b <+ "</ol></section>"
      b <+ "<div data-summary-reports>"
      for page in jobs {
        if !page.report.entries.is_empty() {
          b <+
            $|<h3>\{page.display.name}</h3>\{render_pipeline_reports(page.report,scope.repo,page.display.steps)}
        }
      }
      b <+ "</div></section><div class=\"pipeline-job-panels\">"
      for page in jobs {
        let display = pipeline_result_from_job(page.job)
        b <+
          $|<section id="job-\{page.display.id}" data-pipeline-job="\{page.display.id}" data-report-revision="\{page.report.revision.to_string()}" data-attempt-id="\{page.job.attempt_id.map(id => id.to_string()).unwrap_or("")}"
        if page.display.id != selected {
          b <+ " hidden"
        }
        b <+
          $|><header class="job-heading"><div><h2>\{page.display.name}</h2><p><span class="run-status" data-job-state data-state="\{display}" aria-label="\{run_status_label(display)}">\{run_status_label(display)}</span><span data-job-result>\{run_status_label(display)}</span> · <span data-duration data-completed="\{page.display.completed.to_string()}" data-start-ms="\{page.display.started_at_ms.map(n => n.to_string()).unwrap_or("")}" data-finish-ms="\{page.display.finished_at_ms.map(n => n.to_string()).unwrap_or("")}">\{pipeline_duration(page.display.started_at_ms,page.display.finished_at_ms,presentation.now_ms,page.display.completed)}</span></p></div></header>
        b <+ "<div data-job-deployment>"
        if deployments.iter().find_first(item => item.job_id == page.job.id)
          is Some(item) {
          b <+
            "<p>Deployment environment: <strong>\{item.name}</strong> · \{item.state.to_string()}</p>"
          if !item.url.is_empty() {
            b <+
              "<p><a href=\"\{item.url}\" rel=\"noreferrer\">View deployment</a></p>"
          }
          for review in item.reviews {
            b <+
              "<p class=\"muted\">\{review.decision.to_string()} · \{review.created_at}</p>"
          }
          if item.can_review {
            b <+
              "<form method=\"post\" action=\"\{base}/deployments/\{item.job_id.to_string()}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"environment_id\" value=\"\{item.environment_id.to_string()}\"><input type=\"hidden\" name=\"policy_version\" value=\"\{item.policy_version.to_string()}\"><button type=\"submit\" name=\"decision\" value=\"approved\">Approve deployment</button><button type=\"submit\" name=\"decision\" value=\"rejected\">Reject deployment</button></form>"
          }
        }
        b <+ "</div><p class=\"settings-notice\" data-queue-reason"
        if page.reason is None {
          b <+ " hidden"
        }
        b <+ ">\{page.reason.map(queue_reason_text).unwrap_or("")}</p>"
        b <+ "<p class=\"settings-notice\" data-required-labels"
        if page.reason is None {
          b <+ " hidden"
        }
        b <+ ">Required labels: \{page.display.required_labels.join(", ")}</p>"
        b <+ "<p class=\"settings-notice\" data-scheduling-error"
        if page.job.scheduling_error.is_empty() {
          b <+ " hidden"
        }
        b <+ ">\{pipeline_html(page.job.scheduling_error)}</p>"
        b <+ "<p class=\"settings-notice\" data-allowed-failure"
        if !(page.job.actual_conclusion is Some(Failure) &&
          page.job.conclusion is Some(Success)) {
          b <+ " hidden"
        }
        b <+
          ">This job failed; continue-on-error allows dependent jobs and the run to succeed.</p>"
        if page.job.reused_from is Some(number) {
          b <+
            "<p>Reused result from <a href=\"\{@web_ui.repo_link(scope.repo)}/pipelines/\{number.to_string()}\">run #\{number.to_string()}</a>; logs and artifacts remain with that attempt.</p>"
        }

        let environment = environments.get(page.job.job_key)
        b <+
          $|<section class="pipeline-logs" aria-label="Job logs" data-log-cursor="\{page.logs.map(logs => logs.next_cursor.0.to_string()).unwrap_or("0")}" data-log-complete="\{page.logs.map(logs => logs.complete).unwrap_or(true).to_string()}" data-log-more="\{page.logs.map(logs => logs.has_more).unwrap_or(false).to_string()}"><div class="log-toolbar" hidden><label><span class="sr-only">Search logs</span><input type="search" data-log-search placeholder="Search logs" autocomplete="off"></label><span data-log-matches aria-live="polite"></span><button class="secondary-button" type="button" data-log-previous aria-label="Previous match">↑</button><button class="secondary-button" type="button" data-log-next aria-label="Next match">↓</button><details class="run-menu" data-dismissable><summary aria-label="Log settings" title="Log settings"><span class="ui-icon" data-icon="settings" aria-hidden="true"></span></summary><div class="run-menu-panel"><button type="button" data-log-expand>Expand all steps</button><button type="button" data-log-collapse>Collapse all steps</button><label><input type="checkbox" data-log-wrap checked>Wrap lines</label><label><input type="checkbox" data-log-follow>Follow log</label><button type="button" data-log-copy>Copy expanded logs</button><button type="button" data-log-download>Download job log</button><details data-job-environment-image
        if environment is None {
          b <+ " hidden"
        }
        b <+
          $|><summary>Runner information</summary><p data-job-environment>\{environment.map(value => value.name + " · " + value.architecture).unwrap_or("")}</p><code data-job-environment-reference>\{environment.map(value => value.image).unwrap_or("")}</code></details></div></details></div><p class="log-feedback" data-log-feedback role="status" hidden></p><div data-job-steps>
        let chunks = page.logs.map(logs => logs.chunks).unwrap_or([])
        let unassigned = chunks.filter(chunk => {
          chunk.step.is_empty() ||
          !page.display.steps.any(step => step.step_id == chunk.step)
        })
        b <+
          $|<details class="run-step" data-step-id="" data-unassigned
        if unassigned.is_empty() {
          b <+ " hidden"
        }
        b <+
          $|><summary><span class="step-chevron">›</span><span>Set up job</span></summary><pre aria-label="Set up job log output">\{pipeline_log_preview(unassigned)}</pre></details>
        for step in page.display.steps {
          b <+
            $|<details class="run-step" data-step-id="\{step.step_id}"
          if step.step_id == selected_step ||
            ["running", "failure", "timed_out", "lost"].contains(step.state) {
            b <+ " open"
          }
          b <+
            $|><summary><span class="step-chevron" aria-hidden="true">›</span><span class="run-status" data-step-state data-state="\{step.state}" aria-label="\{run_status_label(step.state)}">\{run_status_label(step.state)}</span><span class="step-name">\{step.name}</span><span class="step-duration" data-duration data-completed="\{step.completed.to_string()}" data-start-ms="\{step.started_at_ms.map(n => n.to_string()).unwrap_or("")}" data-finish-ms="\{step.finished_at_ms.map(n => n.to_string()).unwrap_or("")}">\{pipeline_duration(step.started_at_ms,step.finished_at_ms,presentation.now_ms,step.completed)}</span></summary><pre aria-label="\{step.name} log output">\{pipeline_log_preview(chunks.filter(chunk => chunk.step == step.step_id))}</pre><p class="step-exit" data-step-exit
          if step.state == "failure" {
            b <+
              $|>Process completed with exit code \{step.exit_code.to_string()}.
          } else {
            b <+ " hidden>"
          }
          b <+ "</p></details>"
        }
        b <+
          $|</div><div data-log-source hidden aria-hidden="true">
        for chunk in chunks {
          b <+
            $|<span data-log-chunk="\{chunk.id}" data-log-step="\{chunk.step}" data-log-stream="\{chunk.stream}">\{ToJson::to_json(chunk.text).stringify()}</span>
        }
        b <+
          "</div></section><div data-job-reports>\{render_pipeline_reports(page.report,scope.repo,page.display.steps)}</div></section>"
      }
      b <+ "</div></div></div></section>"
    }),
    head_end=Html(b => {
      b <+ "\{@web_assets.repository_assets_head(assets)}"
      let script = @web_assets.vite_manifest_entry_path(
        assets, "src/pipeline-logs.ts",
      )
      b <+ "<link rel=\"modulepreload\" href=\"\{script}\">"
    }),
    current_user=Some(user),
    body_class="actions-run-page",
    navigation=@web_ui.RepositoryNavigation(
      scope.repo,
      "pipeline-detail",
      manager,
    ),
  )
}

///|
// Skip terminal commands before the browser enhances the log with ANSI styles.
fn pipeline_log_preview(chunks : Array[@v1.LogChunk]) -> String {
  let csi = re"(?:\u{1B}\[|\u{9B})[0-?]*(?<intermediates>[ -/]*)(?:[@-~]|(?<csi_tail>$))"
  let terminal_string = re"(?:\u{1B}[PX\]^_]|[\u{90}\u{98}\u{9D}-\u{9F}])[^\u{07}\u{1B}\u{9C}\r\n]*(?:[\u{07}\u{9C}]|\u{1B}\\|(?<string_tail>\u{1B}?$))?"
  let control = re"\u{1B}[ -/]*(?:[0-~]|(?<escape_tail>$))|[\u{00}-\u{08}\u{0B}-\u{1F}\u{7F}-\u{9F}]"
  let escapes = csi | terminal_string | control
  let pending : Map[String, String] = Map([])
  let preview = StringBuilder()
  for chunk in chunks {
    let text = pending.remove_and_get(chunk.stream).unwrap_or("") + chunk.text
    preview.write_view(
      escapes.replace_by(text, matched => {
        // A partial command can resume only in the same output stream.
        if matched.named_group("string_tail") is Some(tail) {
          pending[chunk.stream] = "\u{1B}]" + tail.to_owned()
        } else if matched.named_group("csi_tail") is Some(_) {
          let command = matched.content()
          let intermediates = matched.named_group("intermediates").unwrap()
          pending[chunk.stream] = if command.length() <= 128 {
            command.to_owned()
          } else if intermediates.is_empty() {
            "\u{1B}[?"
          } else {
            "\u{1B}[? "
          }
        } else if matched.named_group("escape_tail") is Some(_) {
          let command = matched.content()
          pending[chunk.stream] = command[:Int32::min(command.length(), 2)].to_owned()
        }
        ""
      }),
    )
  }
  preview.to_string()
}

///|
fn pipeline_result_from_job(job : @runtime.JobRun) -> String {
  let conclusion = pipeline_conclusion(job.conclusion)
  if conclusion.is_empty() {
    job.state.to_string()
  } else {
    conclusion
  }
}
