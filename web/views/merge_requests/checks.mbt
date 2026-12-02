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
fn checks_rollup(
  check_states : Array[String],
  optional_failures~ : Bool = false,
) -> String {
  if check_states.is_empty() {
    return "No checks recorded"
  }
  let counts : Map[String, Int32] = Map([])
  for state in check_states {
    counts[state] = counts.get(state).unwrap_or(0) + 1
  }
  let states = []
  for
    state in [
      "failure", "error", "timed_out", "lost", "missing", "ambiguous", "action_required",
      "running", "queued", "pending", "waiting", "awaiting_approval", "skipped",
      "cancelled", "neutral", "success",
    ] {
    if counts.get(state) is Some(count) {
      if optional_failures && state == "failure" {
        states.push(
          "\{count} optional \{if count == 1 { "failure" } else { "failures" }}",
        )
      } else {
        states.push("\{count} \{check_state_label(state).to_lower()}")
      }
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
fn ordered_merge_checks(
  checks : Array[@collaboration.MergeCheckDetail],
) -> Array[@collaboration.MergeCheckDetail] {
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
  sorted_checks
}

///|
fn check_state_tone(state : String) -> String {
  match state {
    "success" => "passed"
    "awaiting_approval" | "pending" | "waiting" | "queued" | "running" =>
      "pending"
    "failure"
    | "error"
    | "timed_out"
    | "lost"
    | "missing"
    | "ambiguous"
    | "action_required" => "failed"
    _ => "neutral"
  }
}

///|
fn render_check_state(state : String) -> @moonback.Html {
  let tone = check_state_tone(state)
  let icon = match tone {
    "passed" => "check"
    "pending" => "history"
    "failed" => "x"
    _ => "circle-dot"
  }
  Html(b => {
    b <+
      "<span class=\"mr-state mr-check-state\" data-state=\"\{state}\" data-tone=\"\{tone}\"><span class=\"ui-icon\" data-icon=\"\{icon}\" aria-hidden=\"true\"></span>\{check_state_label(state)}</span>"
  })
}

///|
fn render_check_results(
  results : Array[@collaboration.MergeCheckResult],
  run_url : String?,
) -> @moonback.Html {
  Html(b => {
    if !results.is_empty() {
      b <+ "<ul class=\"mr-check-results\">"
      for result in results {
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
        b <+ "</span>\{render_check_state(result.state)}</li>"
      }
      b <+ "</ul>"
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
  let repo_url = @web_ui.repo_link(repo)
  Html(b => {
    b <+
      "<section class=\"mr-checks\" aria-labelledby=\"mr-checks-title\"><div class=\"mr-checks-heading\"><h2 id=\"mr-checks-title\">Checks</h2><a href=\"\{base}\{query}\">Refresh checks</a></div>"
    if revision is Some(revision) {
      b <+
        "<p class=\"muted mr-shas\"><span>Source for v\{version.to_string()} <a class=\"path\" href=\"\{repo_url}/commit/\{revision.source_sha}\">\{revision.source_sha[:12].to_owned()}</a></span></p>"
    }
    b <+
      "<p class=\"muted\">\{checks_rollup(checks.map(check => check.state))}</p>"
    b <+ "\{render_check_approval(base, csrf, version, checks, can_run, query)}"
    for check in ordered_merge_checks(checks) {
      b <+
        "<article class=\"mr-check-workflow\"><header><div class=\"mr-checks-heading\"><h3>\{check.name}</h3>\{render_check_state(check.state)}</div>"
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
      b <+ "\{render_check_results(check.results, run_url)}"
      b <+ "</article>"
    }
    b <+ "</section>"
  })
}

///|
priv struct MergeCheckRow {
  label : String
  state : String
  requirement : String
  url : String?
}

///|
fn merge_check_rows(
  repo : @domain.RepoId,
  checks : Array[@collaboration.MergeCheckDetail],
) -> Array[MergeCheckRow] {
  let repo_url = @web_ui.repo_link(repo)
  let rows = []
  for check in checks {
    let run_url = check.run_number.map(number => {
      "\{repo_url}/pipelines/\{number}"
    })
    // Whole-workflow rules are independent results. An optional workflow only
    // needs a row of its own when its children cannot describe the run status.
    if check.whole_required ||
      check.recorded_required ||
      check.results.is_empty() ||
      (
        check.state != "success" &&
        !check.results.iter().any(result => result.state == check.state)
      ) {
      rows.push({
        label: check.name,
        state: check.state,
        requirement: if check.whole_required {
          "Required"
        } else if check.recorded_required {
          "Recorded as required"
        } else {
          ""
        },
        url: run_url,
      })
    }
    for result in check.results {
      let url = if run_url is Some(url) && result.job_id is Some(job) {
        Some("\{url}?job=\{job}#job-\{job}")
      } else {
        None
      }
      rows.push({
        label: "\{check.name} / \{result.name}",
        state: result.state,
        requirement: if result.required {
          "Required"
        } else {
          ""
        },
        url,
      })
    }
  }
  rows.sort_by((a, b) => a.label.compare(b.label))
  rows
}

///|
fn render_merge_check_groups(rows : Array[MergeCheckRow]) -> @moonback.Html {
  let groups : Map[String, Array[MergeCheckRow]] = Map([])
  for row in rows {
    groups.get_or_init(check_state_tone(row.state), () => []).push(row)
  }
  Html(b => {
    for tone in ["failed", "pending", "neutral", "passed"] {
      if groups.get(tone) is Some(group) {
        let count = group.length()
        let noun = if count == 1 { "check" } else { "checks" }
        let title = match tone {
          "failed" => "\{count} failed \{noun}"
          "pending" => "\{count} \{noun} waiting or running"
          "neutral" => "\{count} other \{noun}"
          _ => "\{count} passed \{noun}"
        }
        b <+
          "<details class=\"mr-merge-check-group\" open><summary><span class=\"ui-icon\" data-icon=\"chevron-right\" aria-hidden=\"true\"></span>\{title}</summary><ul>"
        for row in group {
          b <+ "<li><span class=\"mr-check-result-name\">"
          if row.url is Some(url) {
            b <+ "<a href=\"\{url}\">\{row.label}</a>"
          } else {
            b <+ "<span>\{row.label}</span>"
          }
          if !row.requirement.is_empty() {
            b <+ "<span class=\"muted\">\{row.requirement}</span>"
          }
          b <+ "</span>\{render_check_state(row.state)}</li>"
        }
        b <+ "</ul></details>"
      }
    }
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
  let busy = mr.job_status == "pending" || mr.job_status == "running"
  let failed = !mr.job_error.is_empty()
  let (title, tone, icon) = if historical {
    ("Saved comparison for v\{version}", "neutral", "history")
  } else if mr.status == "merged" {
    ("Pull request merged", "merged", "git-pull-request")
  } else if busy {
    (
      if mr.job_status == "pending" {
        "Merge queued"
      } else {
        "Merge running"
      },
      "attention",
      "history",
    )
  } else if mr.status == "closed" {
    ("Pull request closed", "neutral", "git-pull-request")
  } else if mr.draft {
    ("Draft pull request", "neutral", "git-pull-request")
  } else if !blocker.is_empty() {
    ("Merge blocked", "attention", "triangle-alert")
  } else if failed {
    ("Merge failed", "blocked", "triangle-alert")
  } else {
    ("Ready to merge", "success", "git-pull-request")
  }
  let (branch_title, branch_detail, branch_tone, branch_icon) = match revision {
    Some(value) if historical || !comparison_stale =>
      if value.block_reason.has_prefix("branches have conflicts") {
        ("Branch conflicts", value.block_reason, "blocked", "triangle-alert")
      } else if !value.block_reason.is_empty() {
        (
          "Comparison blocked",
          value.block_reason,
          "attention",
          "triangle-alert",
        )
      } else if !value.merge_tree.is_empty() {
        ("No conflicts", "", "success", "circle-check")
      } else {
        ("Comparison unavailable", "", "neutral", "git-branch")
      }
    _ => ("Comparison unavailable", "", "neutral", "git-branch")
  }
  let required_states = []
  for check in checks {
    if check.whole_required {
      required_states.push(check.state)
    }
    for result in check.results {
      if result.required {
        required_states.push(result.state)
      }
    }
  }
  let blockers = required_states.filter(state => state != "success")
  let (checks_title, checks_tone, checks_icon) = if blockers
    .iter()
    .any(state => {
      !["awaiting_approval", "pending", "queued", "running", "waiting"].contains(
        state,
      )
    }) {
    ("Required checks need attention", "blocked", "triangle-alert")
  } else if !blockers.is_empty() {
    ("Waiting for required checks", "attention", "history")
  } else if !required_states.is_empty() {
    ("Required checks passed", "success", "circle-check")
  } else {
    ("Checks", "neutral", "circle-dot")
  }
  let check_rows = merge_check_rows(repo, checks)
  let rollup = checks_rollup(
    check_rows.map(row => row.state),
    optional_failures=!historical &&
      mr.status == "open" &&
      !mr.draft &&
      blockers.is_empty(),
  )
  Html(b => {
    b <+
      "<section class=\"mr-merge-panel\" aria-labelledby=\"mr-merge-heading\"><h2 class=\"sr-only\" id=\"mr-merge-heading\">Merge status</h2><ul class=\"mr-merge-summary\">"
    if !historical {
      let (review_title, review_tone, review_icon) = if requested_changes > 0L {
        ("Changes requested", "blocked", "triangle-alert")
      } else if approved < required {
        ("Review required", "attention", "users")
      } else if required > 0L {
        ("Required review complete", "success", "circle-check")
      } else {
        ("Reviews", "neutral", "users")
      }
      b <+
        "<li><span class=\"mr-merge-indicator\" data-tone=\"\{review_tone}\" aria-hidden=\"true\"><span class=\"ui-icon\" data-icon=\"\{review_icon}\"></span></span><div><h3>\{review_title}</h3><p>\{approved.to_string()} \{if approved == 1L { "approval" } else { "approvals" }} · \{required.to_string()} required</p></div></li>"
    }
    b <+
      "<li><span class=\"mr-merge-indicator\" data-tone=\"\{checks_tone}\" aria-hidden=\"true\"><span class=\"ui-icon\" data-icon=\"\{checks_icon}\"></span></span><div><div class=\"mr-merge-checks-heading\"><h3>\{checks_title}</h3><a href=\"\{base}\{checks_query}\">View checks</a></div>"
    if check_rows.is_empty() {
      b <+ "<p>\{rollup}</p>"
    } else {
      b <+
        "<details class=\"mr-merge-checks\" open><summary aria-label=\"Check results, \{rollup}\"><span class=\"ui-icon\" data-icon=\"chevron-right\" aria-hidden=\"true\"></span>\{rollup}</summary>\{render_merge_check_groups(check_rows)}</details>"
    }
    b <+
      "\{render_check_approval(base, csrf, version, checks, can_run_checks, "")}</div></li><li><span class=\"mr-merge-indicator\" data-tone=\"\{branch_tone}\" aria-hidden=\"true\"><span class=\"ui-icon\" data-icon=\"\{branch_icon}\"></span></span><div><h3>\{branch_title}</h3>"
    if !branch_detail.is_empty() {
      b <+ "<p>\{branch_detail}</p>"
    }
    b <+ "</div></li></ul>"
    b <+
      "<footer class=\"mr-merge-decision\"><span class=\"mr-merge-indicator\" data-tone=\"\{tone}\" aria-hidden=\"true\"><span class=\"ui-icon\" data-icon=\"\{icon}\"></span></span><div class=\"mr-merge-decision-text\"><h3>\{title}</h3>"
    if historical {
      b <+ "<a href=\"\{base}\">View the latest merge status</a>"
    } else if mr.status == "merged" {
      b <+
        "<p>Merged as <a class=\"path\" href=\"\{@web_ui.repo_link(repo)}/commit/\{mr.merged_sha}\">\{mr.merged_sha}</a></p>"
    } else if mr.status == "open" && !busy && !mr.draft {
      if !blocker.is_empty() {
        b <+ "<p id=\"mr-merge-blocker\" role=\"status\">\{blocker}</p>"
      }
      if failed {
        b <+
          "<p class=\"mr-merge-error\" role=\"alert\">\{@domain.public_merge_job_error(mr.job_error)}</p>"
      }
      if !can_merge && blocker.is_empty() {
        b <+ "<p>A team owner or administrator can merge this request.</p>"
      }
    }
    b <+ "</div>"
    if !historical && mr.status == "open" && !busy {
      if mr.draft && editable {
        b <+
          "<div class=\"mr-merge-action\">\{merge_action(base, csrf, "ready", "Ready for review", version, edit_version=mr.edit_version)}</div>"
      } else if !mr.draft && can_merge {
        b <+ "<div class=\"mr-merge-action\">"
        if blocker.is_empty() {
          b <+
            "\{merge_action(base, csrf, "merge", "Merge pull request", version, edit_version=mr.edit_version)}"
        } else {
          b <+
            "<button type=\"button\" disabled aria-describedby=\"mr-merge-blocker\">Merge pull request</button>"
        }
        b <+ "</div>"
      }
    }
    b <+ "</footer></section>"
  })
}
