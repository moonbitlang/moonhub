///|
fn check_state_label(state : String) -> String {
  match state {
    "awaiting_approval" => "Awaiting manager approval"
    "pending" => "Preparing"
    "waiting" => "Waiting"
    "queued" => "Queued"
    "running" => "Running"
    "success" => "Passed"
    "failure" => "Failed"
    "cancelled" => "Cancelled"
    "timed_out" => "Timed out"
    "lost" => "Runner lost"
    "skipped" => "Skipped"
    "neutral" => "Neutral"
    "action_required" => "Action required"
    "missing" => "Missing"
    "ambiguous" => "Ambiguous"
    "error" => "Could not prepare checks"
    _ => "Unavailable"
  }
}

///|
fn checks_rollup(checks : Array[@collaboration.MergeCheckDetail]) -> String {
  if checks.is_empty() {
    return "No checks recorded"
  }
  let counts : Map[String, Int32] = Map([])
  for check in checks {
    counts[check.state] = counts.get(check.state).unwrap_or(0) + 1
  }
  let states = []
  for
    state in [
      "success", "failure", "error", "running", "queued", "pending", "waiting", "awaiting_approval",
      "cancelled", "timed_out", "lost", "skipped", "neutral", "action_required",
    ] {
    if counts.get(state) is Some(count) {
      states.push("\{count} \{check_state_label(state).to_lower()}")
      counts.remove(state)
    }
  }
  let mut unavailable = 0
  for _, count in counts {
    unavailable += count
  }
  if unavailable > 0 {
    states.push("\{unavailable} unavailable")
  }
  states.join(", ")
}

///|
fn render_check_approval(
  base : String,
  csrf : String,
  version : Int64,
  checks : Array[@collaboration.MergeCheckDetail],
  can_run : Bool,
  query : String,
) -> @moonback.Html {
  Html(b => {
    if can_run &&
      checks
      .iter()
      .any(check => ["awaiting_approval", "error"].contains(check.state)) {
      b <+
        "\{merge_action(base, csrf, "approve-checks", "Approve and run checks", version, query~)}"
    }
  })
}

///|
fn render_merge_checks(
  repo : @domain.RepoId,
  base : String,
  number : Int64,
  csrf : String,
  revision : @collaboration.MergeRevision?,
  checks : Array[@collaboration.MergeCheckDetail],
  can_run : Bool,
  rerun_changes : Map[Int64, @runtime.RerunEnvironmentChange],
) -> @moonback.Html {
  let version = revision.map(value => value.version).unwrap_or(0L)
  let query = if version > 0L {
    "?tab=checks&version=\{version}"
  } else {
    "?tab=checks"
  }
  let sorted_checks = checks.copy()
  sorted_checks.sort_by((a, b) => {
    let a_required = a.whole_required ||
      a.recorded_required ||
      a.results.iter().any(result => result.required)
    let b_required = b.whole_required ||
      b.recorded_required ||
      b.results.iter().any(result => result.required)
    if a_required == b_required {
      a.path.compare(b.path)
    } else if a_required {
      -1
    } else {
      1
    }
  })
  let repo_url = @web_ui.repo_link(repo)
  Html(b => {
    b <+
      "<section class=\"mr-checks\" aria-labelledby=\"mr-checks-title\"><div class=\"mr-checks-heading\"><h2 id=\"mr-checks-title\">Checks</h2><a href=\"\{base}\{query}\">Refresh checks</a></div>"
    if revision is Some(revision) {
      b <+
        "<p class=\"muted mr-shas\"><span>Source for v\{version.to_string()} <a class=\"path\" href=\"\{repo_url}/commit/\{revision.source_sha}\">\{revision.source_sha[:12].to_owned()}</a></span></p>"
    }
    b <+ "<p class=\"muted\">\{checks_rollup(checks)}</p>"
    b <+ "\{render_check_approval(base, csrf, version, checks, can_run, query)}"
    for check in sorted_checks {
      b <+
        "<article class=\"mr-check-workflow\"><header><div class=\"mr-checks-heading\"><h3>\{check.name}</h3><span class=\"mr-state\" data-state=\"\{check.state}\">\{check_state_label(check.state)}</span></div>"
      if check.name != check.path {
        b <+ "<p class=\"path muted\">\{check.path}</p>"
      }
      b <+
        "<p class=\"muted\">\{if check.whole_required { "Required for merge" } else if check.recorded_required { "Recorded as required" } else if check.results.iter().any(result => result.required) { "Includes required results" } else { "Optional for merge" }}</p>"
      let run_url = check.run_number.map(number => {
        "\{repo_url}/pipelines/\{number}"
      })
      if check.run_number is Some(run) && run_url is Some(url) {
        b <+
          "<div class=\"mr-actions\"><a href=\"\{url}\">Run #\{run.to_string()} and logs</a>"
        if !check.candidate.is_empty() {
          b <+
            "<span class=\"muted\">Candidate <code>\{check.candidate[:12].to_owned()}</code></span>"
        }
        if can_run && check.completed {
          b <+
            "<form method=\"post\" action=\"\{url}/rerun-for-mr\" aria-label=\"Rerun \{check.path}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"merge_request\" value=\"\{number.to_string()}\"><input type=\"hidden\" name=\"tab\" value=\"checks\"><button class=\"secondary-button\" type=\"submit\">Rerun check</button>"
          if rerun_changes.get(run)
            is Some(@runtime.Changed | @runtime.MayChange) {
            b <+
              "<details><summary>Rerun options</summary><button class=\"secondary-button\" type=\"submit\" name=\"use_saved_runner\" value=\"true\">Rerun with saved runner images</button></details>"
          }
          b <+ "</form>"
          match rerun_changes.get(run) {
            Some(@runtime.MayChange) =>
              b <+
                "<p class=\"muted\">The runner environment may change on rerun.</p>"
            Some(@runtime.SavedUnavailable) =>
              b <+
                "<p class=\"muted\">A saved runner image is unavailable. Reruns use the current runner configuration.</p>"
            _ => ()
          }
        }
        b <+ "</div>"
      }
      if !check.error.is_empty() {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{check.error}</p>"
      }
      b <+ "</header>"
      if !check.results.is_empty() {
        b <+ "<ul class=\"mr-check-results\">"
        for result in check.results {
          b <+
            "<li><span class=\"mr-check-result-name\"><span class=\"muted\">\{if result.kind == "job" { "Job" } else { "Check" }}</span>"
          if run_url is Some(url) && result.job_id is Some(job) {
            b <+
              "<a href=\"\{url}?job=\{job.to_string()}#job-\{job.to_string()}\">\{result.name}</a>"
          } else {
            b <+ "<span>\{result.name}</span>"
          }
          if result.required {
            b <+ "<span class=\"muted\">Required</span>"
          }
          b <+
            "</span><span class=\"mr-state\" data-state=\"\{result.state}\">\{check_state_label(result.state)}</span></li>"
        }
        b <+ "</ul>"
      }
      b <+ "</article>"
    }
    b <+ "</section>"
  })
}

///|
fn render_merge_box(
  repo : @domain.RepoId,
  base : String,
  csrf : String,
  mr : @collaboration.MergeRequest,
  revision : @collaboration.MergeRevision?,
  blocker : String,
  comparison_stale : Bool,
  approved : Int64,
  requested_changes : Int64,
  required : Int64,
  checks : Array[@collaboration.MergeCheckDetail],
  can_merge : Bool,
  editable : Bool,
  can_run_checks : Bool,
) -> @moonback.Html {
  let version = revision.map(value => value.version).unwrap_or(0L)
  let historical = version != mr.version
  let checks_query = if version > 0L {
    "?tab=checks&version=\{version}"
  } else {
    "?tab=checks"
  }
  Html(b => {
    b <+
      "<section class=\"mr-merge-panel\" aria-labelledby=\"mr-merge-heading\"><h2 id=\"mr-merge-heading\">Merge status</h2><dl class=\"mr-merge-summary\">"
    if !historical {
      b <+
        "<div><dt>Reviews</dt><dd>\{approved.to_string()} \{if approved == 1L { "approval" } else { "approvals" }} · \{required.to_string()} required"
      if requested_changes > 0L {
        b <+ " · Changes requested"
      }
      b <+ "</dd></div>"
    }
    b <+
      "<div><dt>Checks</dt><dd><span>\{checks_rollup(checks)}</span> <a href=\"\{base}\{checks_query}\">View checks</a>"
    for check in checks {
      if check.whole_required && check.state != "success" {
        b <+
          "<p class=\"mr-required-result\">\{check_state_label(check.state)} · \{check.path} · Required</p>"
      }
      for result in check.results {
        if result.required && result.state != "success" {
          b <+
            "<p class=\"mr-required-result\">\{check_state_label(result.state)} · \{check.path} · \{result.name} · Required \{result.kind}</p>"
        }
      }
    }
    b <+
      "\{render_check_approval(base, csrf, version, checks, can_run_checks, "")}</dd></div>"
    let branch = if revision is Some(value) && (historical || !comparison_stale) {
      if !value.block_reason.is_empty() {
        value.block_reason
      } else if value.merge_tree.is_empty() {
        "Comparison unavailable"
      } else {
        "No conflicts"
      }
    } else {
      "Comparison unavailable"
    }
    b <+ "<div><dt>Branch status</dt><dd>\{branch}</dd></div></dl>"
    if historical {
      b <+
        "<p class=\"muted\">Saved comparison for v\{version.to_string()}. <a href=\"\{base}\">View the latest merge status</a></p>"
    } else if mr.status == "merged" {
      b <+
        "<p class=\"settings-success\">Merged as <a class=\"path\" href=\"\{@web_ui.repo_link(repo)}/commit/\{mr.merged_sha}\">\{mr.merged_sha}</a></p>"
    } else if mr.job_status == "pending" || mr.job_status == "running" {
      b <+
        "<p role=\"status\">\{if mr.job_status == "pending" { "Merge queued." } else { "Merge running." }}</p>"
    } else if mr.status == "closed" {
      b <+ "<p role=\"status\">This pull request is closed.</p>"
    } else {
      if !mr.job_error.is_empty() {
        b <+
          "<p class=\"flash-error\" role=\"alert\">\{@domain.public_merge_job_error(mr.job_error)}</p>"
      }
      if mr.draft {
        b <+ "<p role=\"status\">Draft pull request</p>"
        if editable {
          b <+
            "\{merge_action(base, csrf, "ready", "Ready for review", version, edit_version=mr.edit_version)}"
        }
      } else if blocker.is_empty() {
        b <+ "<p class=\"settings-success\">Ready to merge.</p>"
        if can_merge {
          b <+
            "\{merge_action(base, csrf, "merge", "Merge pull request", version, edit_version=mr.edit_version)}"
        }
      } else {
        b <+ "<p id=\"mr-merge-blocker\" role=\"status\">\{blocker}</p>"
        if can_merge {
          b <+
            "<button type=\"button\" disabled aria-describedby=\"mr-merge-blocker\">Merge pull request</button>"
        }
      }
      if !can_merge && !mr.draft {
        b <+
          "<p class=\"muted\">A team owner or administrator can merge this request.</p>"
      }
    }
    b <+ "</section>"
  })
}
