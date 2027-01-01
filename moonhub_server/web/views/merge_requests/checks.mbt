///|
// Map insertion order determines the rollup order.
let check_state_display : Map[String, (String, @web_ui.StatusTone)] = {
  "failure": ("Failed", Failed),
  "error": ("Could not prepare checks", Failed),
  "timed_out": ("Timed out", Failed),
  "lost": ("Runner lost", Failed),
  "missing": ("Missing", Failed),
  "ambiguous": ("Ambiguous", Failed),
  "action_required": ("Action required", Failed),
  "running": ("Running", Pending),
  "queued": ("Queued", Pending),
  "pending": ("Preparing", Pending),
  "waiting": ("Waiting", Pending),
  "awaiting_approval": ("Awaiting manager approval", Pending),
  "skipped": ("Skipped", Neutral),
  "cancelled": ("Cancelled", Neutral),
  "neutral": ("Neutral", Neutral),
  "deferred": ("Runs in merge queue", Neutral),
  "success": ("Passed", Passed),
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
  for state, display in check_state_display {
    if counts.get(state) is Some(count) {
      if optional_failures && state == "failure" {
        states.push(
          "\{count} optional \{if count == 1 { "failure" } else { "failures" }}",
        )
      } else {
        states.push("\{count} \{display.0.to_lower()}")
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
  mr : @collaboration.MergeRequest,
  range : ReviewRange?,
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
        "\{merge_action(base, csrf, "approve-checks", "Approve and run checks", mr, range~, query~)}"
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
fn render_merge_checks(
  repo : @domain.RepoId,
  base : String,
  csrf : String,
  mr : @collaboration.MergeRequest,
  range : ReviewRange?,
  checks : Array[@collaboration.MergeCheckDetail],
  can_run : Bool,
  acceptance_reports~ : Array[@collaboration.MergeAcceptanceReport] = [],
  deployments~ : Array[@collaboration.MergeDeploymentLink] = [],
  external_statuses~ : Array[@collaboration.MergeExternalStatusDetail] = [],
) -> @moonback.Html {
  let query = "?tab=checks\{range.map(r=>r.query()).unwrap_or("")}#pr-checks"
  Html(b => {
    b <+
      "<section class=\"mr-checks\" id=\"pr-checks\" aria-label=\"Checks\"><div class=\"mr-checks-heading\"><a href=\"\{base}\{query}\">Refresh checks</a>\{render_check_approval(base, csrf, mr, range, checks, can_run, query)}</div>"
    let rows = merge_check_rows(repo, checks, external_statuses~)
    let rollup = checks_rollup(
      rows.map(row => row.state),
      optional_failures=rows
        .filter(row => row.state == "failure")
        .all(row => row.requirement == "Optional"),
    )
    if rows.is_empty() {
      b <+ "<p>\{rollup}</p>"
    } else {
      b <+
        "<details class=\"mr-merge-checks\" open><summary aria-label=\"Check results, \{rollup}\"><span class=\"ui-icon\" data-icon=\"chevron-right\" aria-hidden=\"true\"></span>\{rollup}</summary>\{render_merge_check_groups(rows)}</details>"
    }
    for check in ordered_merge_checks(checks) {
      b <+
        "<div class=\"mr-check-workflow\"><p><strong>\{check.name}</strong> <span class=\"muted\">\{if check.whole_required { "Required for merge" } else if check.recorded_required { "Recorded as required" } else if check.results.iter().any(result => result.required) { "Includes required results" } else { "Optional for merge" }}</span></p><p class=\"path muted\">\{check.path}</p>"
      if !check.candidate.is_empty() {
        b <+
          "<p class=\"muted\">Checked commit <code title=\"\{check.candidate}\">\{short_sha(check.candidate)}</code></p>"
      }
      if !check.error.is_empty() {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{check.error}</p>"
      }
      b <+ "</div>"
    }
    if !external_statuses.is_empty() {
      b <+ "\{render_external_statuses(external_statuses)}"
    }
    if !deployments.is_empty() {
      b <+ "\{render_deployment_links(repo, deployments)}"
    }
    if !acceptance_reports.is_empty() {
      b <+ "\{render_acceptance_reports(repo, acceptance_reports)}"
    }
    b <+ "</section>"
  })
}

///|
fn render_deployment_links(
  repo : @domain.RepoId,
  deployments : Array[@collaboration.MergeDeploymentLink],
) -> @moonback.Html {
  let repo_url = @web_ui.repo_link(repo)
  Html(b => {
    b <+
      "<section class=\"mr-deployments\" aria-label=\"Deployments\"><h4>Deployments</h4><ul>"
    for item in deployments {
      let (label, tone, icon) : (String, @web_ui.StatusTone, String) = match
        item.state {
        "approved" => ("Approved", Passed, "check")
        "rejected" => ("Rejected", Failed, "x")
        "cancelled" => ("Cancelled", Neutral, "x")
        _ => ("Pending", Pending, "history")
      }
      let badge = @web_ui.status_badge(
        item.state,
        label,
        tone,
        extra_class="mr-deployment-state",
        icon~,
      )
      b <+
        "<li><strong>\{item.environment}</strong> \{badge} · <a href=\"\{item.url}\" target=\"_blank\" rel=\"noopener noreferrer\">Open deployment</a> · <span class=\"muted\"><a href=\"\{repo_url}/pipelines/\{item.run_number.to_string()}\">#\{item.run_number.to_string()}</a> (\{item.job_key}) · candidate <code title=\"\{item.candidate_sha}\">\{short_sha(item.candidate_sha)}</code></span></li>"
    }
    b <+ "</ul></section>"
  })
}

///|
fn render_acceptance_reports(
  repo : @domain.RepoId,
  reports : Array[@collaboration.MergeAcceptanceReport],
) -> @moonback.Html {
  let repo_url = @web_ui.repo_link(repo)
  Html(b => {
    b <+
      "<section class=\"mr-acceptance-reports\" aria-label=\"Acceptance reports\"><h4>Acceptance reports</h4>"
    for entry in reports {
      let item = entry.item
      let (label, tone, icon) : (String, @web_ui.StatusTone, String) = match
        item.summary_status {
        "pass" => ("Pass", Passed, "check")
        "fail" => ("Fail", Failed, "x")
        _ => ("Incomplete", Pending, "history")
      }
      let badge = @web_ui.status_badge(
        item.summary_status,
        label,
        tone,
        extra_class="mr-acceptance-state",
        icon~,
      )
      b <+
        "<div class=\"mr-acceptance-suite\"><p><strong>\{item.suite}</strong> \{badge} <span class=\"muted\">\{item.profile}</span></p><p class=\"muted\"><a href=\"\{repo_url}/pipelines/\{entry.run_number.to_string()}\">\{entry.workflow} #\{entry.run_number.to_string()}</a> · \{item.job_name} · candidate <code title=\"\{item.candidate_sha}\">\{short_sha(item.candidate_sha)}</code>"
      if item.reused_from_attempt_id is Some(reused) {
        b <+ " · reused from attempt #\{reused.0.to_string()}"
      }
      b <+ "</p><ul>"
      for check in item.checks {
        let (c_label, c_tone, c_icon) : (String, @web_ui.StatusTone, String) = match
          check.status {
          "pass" => ("Pass", Passed, "check")
          "fail" => ("Fail", Failed, "x")
          _ => ("Unavailable", Pending, "history")
        }
        let c_badge = @web_ui.status_badge(
          check.status,
          c_label,
          c_tone,
          icon=c_icon,
        )
        b <+ "<li><code>\{check.id}</code> \{c_badge} "
        match check.kind {
          "metric" => {
            let unit = check.unit.unwrap_or("")
            let val = check.value.map(v => v.to_string()).unwrap_or("")
            let target = check.target.map(v => v.to_string()).unwrap_or("")
            let op = check.op.unwrap_or("")
            if check.basis == Some("delta") {
              let measured = check.measured
                .map(v => v.to_string())
                .unwrap_or("")
              let base_val = check.baseline
                .map(v => v.to_string())
                .unwrap_or("")
              b <+
                "<span class=\"muted\">value=\{val} baseline=\{base_val} delta=\{measured} (\{op} \{target} \{unit})</span>"
            } else {
              b <+
                "<span class=\"muted\">\{val} \{unit} (\{op} \{target})</span>"
            }
          }
          "assertion" => {
            let actual = check.actual.map(v => v.to_string()).unwrap_or("")
            let expected = check.expected.map(v => v.to_string()).unwrap_or("")
            b <+
              "<span class=\"muted\">actual=\{actual} expected=\{expected}</span>"
          }
          _ => {
            let reason = check.reason.unwrap_or("")
            b <+ "<span class=\"muted\">\{reason}</span>"
          }
        }
        for ev in check.evidence {
          if ev.available && ev.download_path is Some(path) {
            b <+ " · <a href=\"\{path}\">\{ev.label}</a>"
          } else {
            b <+
              " · <span class=\"muted\">\{ev.label} (evidence unavailable)</span>"
          }
        }
        b <+ "</li>"
      }
      b <+ "</ul></div>"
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

///|
fn external_status_display_state(state : String) -> String {
  match state {
    "error" => "failure"
    other => other
  }
}

///|
fn render_external_statuses(
  statuses : Array[@collaboration.MergeExternalStatusDetail],
) -> @moonback.Html {
  Html(b => {
    b <+
      "<section class=\"mr-external-statuses\" aria-label=\"External commit statuses\"><h4>External statuses</h4><ul>"
    for item in statuses {
      let source_label = "\{item.app_name} (\{item.app_slug})"
      let display_state = external_status_display_state(item.state)
      let (state_label, tone) = check_state_display
        .get(display_state)
        .unwrap_or(("Waiting", Pending))
      let badge = @web_ui.status_badge(
        display_state,
        state_label,
        tone,
        extra_class="mr-external-status-state",
      )
      b <+ "<li><strong>\{item.context}</strong> \{badge} "
      if item.required {
        if item.state == "waiting" {
          b <+
            "<span class=\"muted\">Required · waiting for source \{source_label}</span>"
        } else {
          b <+ "<span class=\"muted\">Required · source \{source_label}</span>"
        }
      } else {
        b <+ "<span class=\"muted\">Optional · source \{source_label}</span>"
      }
      if !item.candidate_sha.is_empty() {
        b <+
          " · <span class=\"muted\">candidate <code title=\"\{item.candidate_sha}\">\{short_sha(item.candidate_sha)}</code></span>"
      }
      if !item.description.is_empty() {
        b <+ " · <span>\{item.description}</span>"
      }
      if !item.target_url.is_empty() {
        b <+
          " · <a href=\"\{item.target_url}\" target=\"_blank\" rel=\"noopener noreferrer\">Details</a>"
      }
      if !item.other_sources.is_empty() && item.state == "waiting" {
        let others = item.other_sources.join(", ")
        b <+
          " · <span class=\"muted\">Received from non-matching source: \{others}</span>"
      }
      b <+ "</li>"
    }
    b <+ "</ul></section>"
  })
}

///|
fn merge_check_rows(
  repo : @domain.RepoId,
  checks : Array[@collaboration.MergeCheckDetail],
  external_statuses~ : Array[@collaboration.MergeExternalStatusDetail] = [],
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
          "Optional"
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
          "Optional"
        },
        url,
      })
    }
  }
  for item in external_statuses {
    let source_label = "\{item.app_name} (\{item.app_slug})"
    let label = if item.required && item.state == "waiting" {
      if item.other_sources.is_empty() {
        "\{item.context} (waiting for \{source_label})"
      } else {
        let others = item.other_sources.join(", ")
        "\{item.context} (waiting for \{source_label}; received from \{others})"
      }
    } else {
      "\{item.context} (\{source_label})"
    }
    rows.push({
      label,
      state: external_status_display_state(item.state),
      requirement: if item.required {
        "Required"
      } else {
        "Optional"
      },
      url: if !item.target_url.is_empty() {
        Some(item.target_url)
      } else {
        None
      },
    })
  }
  rows.sort_by((a, b) => a.label.compare(b.label))
  rows
}

///|
fn render_merge_check_groups(rows : Array[MergeCheckRow]) -> @moonback.Html {
  let groups : Map[@web_ui.StatusTone, Array[(MergeCheckRow, String)]] = Map([])
  for row in rows {
    let (label, tone) = check_state_display
      .get(row.state)
      .unwrap_or(("Unavailable", Neutral))
    groups.get_or_init(tone, () => []).push((row, label))
  }
  Html(b => {
    for tone in [@web_ui.Failed, Pending, Neutral, Passed] {
      if groups.get(tone) is Some(group) {
        let count = group.length()
        let noun = if count == 1 { "check" } else { "checks" }
        let (title, icon) = match tone {
          Failed => ("\{count} failed \{noun}", "x")
          Pending => ("\{count} \{noun} waiting or running", "history")
          Passed => ("\{count} passed \{noun}", "check")
          Neutral | Accent => ("\{count} other \{noun}", "circle-dot")
        }
        b <+
          "<details class=\"mr-merge-check-group\" open><summary><span class=\"ui-icon\" data-icon=\"chevron-right\" aria-hidden=\"true\"></span>\{title}</summary><ul>"
        for (row, state_label) in group {
          b <+ "<li><span class=\"mr-check-result-name\">"
          if row.url is Some(url) {
            b <+ "<a href=\"\{url}\">\{row.label}</a>"
          } else {
            b <+ "<span>\{row.label}</span>"
          }
          if !row.requirement.is_empty() {
            b <+ "<span class=\"muted\">\{row.requirement}</span>"
          }
          let badge = @web_ui.status_badge(
            row.state,
            state_label,
            tone,
            extra_class="mr-check-state",
            icon~,
          )
          b <+ "</span>\{badge}</li>"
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
  range : ReviewRange?,
  blocker : String,
  comparison_stale : Bool,
  approved : Int64,
  requested_changes : Int64,
  required : Int64,
  checks : Array[@collaboration.MergeCheckDetail],
  can_merge : Bool,
  editable : Bool,
  can_run_checks : Bool,
  queue_enabled : Bool,
  queue_items : Array[@collaboration.MergeQueueItem],
  can_dequeue : Bool,
  stack~ : @collaboration.MergeStack = @collaboration.MergeStack::empty(""),
  acceptance_reports~ : Array[@collaboration.MergeAcceptanceReport] = [],
  deployments~ : Array[@collaboration.MergeDeploymentLink] = [],
  external_statuses~ : Array[@collaboration.MergeExternalStatusDetail] = [],
  can_delete_source_branch~ : Bool = false,
) -> @moonback.Html {
  let queue_url = @web_ui.repo_link(repo) +
    "/merge-queue?branch=" +
    @web_context.url_escape_path(mr.target)
  let entry = queue_items.iter().find_first(item => item.number.0 == mr.number)
  let historical = !current_range(revision, mr)
  let checks_query = "?tab=checks\{range.map(r=>r.query()).unwrap_or("")}#pr-checks"
  let busy = mr.job_status == "pending" || mr.job_status == "running"
  let failed = !mr.job_error.is_empty()
  let (title, tone, icon) = if historical {
    ("Saved comparison", "neutral", "history")
  } else if mr.status == "merged" {
    ("Pull request merged", "merged", "git-pull-request")
  } else if busy {
    (
      if entry is Some(_) {
        "In merge queue"
      } else if mr.job_status == "pending" {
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
  for status in external_statuses {
    if status.required {
      required_states.push(external_status_display_state(status.state))
    }
  }
  let blockers = required_states.filter(state => {
    state != "success" && !(queue_enabled && state == "deferred")
  })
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
  } else if queue_enabled && required_states.contains("deferred") {
    ("Required checks run in the merge queue", "neutral", "history")
  } else if !required_states.is_empty() {
    ("Required checks passed", "success", "circle-check")
  } else {
    ("Checks", "neutral", "circle-dot")
  }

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
    b <+
      "\{render_merge_checks(repo, base, csrf, mr, range, checks, can_run_checks, acceptance_reports~, deployments~, external_statuses~)}"
    b <+
      "</div></li><li><span class=\"mr-merge-indicator\" data-tone=\"\{branch_tone}\" aria-hidden=\"true\"><span class=\"ui-icon\" data-icon=\"\{branch_icon}\"></span></span><div><h3>\{branch_title}</h3>"
    if !branch_detail.is_empty() {
      b <+ "<p>\{branch_detail}</p>"
    }
    b <+ "</div></li>"
    if !historical && stack.is_stacked() {
      let total = stack.items.length()
      let stack_tone = if stack.has_cycle || stack.has_fork || stack.truncated {
        "attention"
      } else {
        "neutral"
      }
      let pos = if stack.current_index >= 0 {
        stack.current_index + 1
      } else {
        1
      }
      b <+
        "<li><span class=\"mr-merge-indicator\" data-tone=\"\{stack_tone}\" aria-hidden=\"true\"><span class=\"ui-icon\" data-icon=\"git-branch\"></span></span><div><h3>Stacked pull request (\{pos.to_string()}/\{total.to_string()})</h3>"
      if stack.has_cycle {
        b <+
          "<p>Circular branch dependency detected; automatic retargeting is disabled.</p>"
      } else if stack.has_fork {
        b <+
          "<p>Branch fork detected in this stack; automatic retargeting is disabled.</p>"
      } else if stack.truncated {
        b <+
          "<p>Stack exceeds \{@collaboration.max_stack_depth.to_string()} pull requests; automatic retargeting is disabled.</p>"
      } else if stack.current_index > 0 {
        let parent = stack.items[stack.current_index - 1]
        b <+
          "<p>Stacked on <a href=\"\{@web_ui.repo_link(repo)}/merge-requests/\{parent.number.to_string()}\">!\{parent.number.to_string()}</a>. Merging !\{parent.number.to_string()} automatically retargets this pull request to <code>\{parent.target}</code>.</p>"
      } else {
        b <+
          "<p>Base of a \{total.to_string()}-PR stack onto <code>\{stack.base_branch}</code>. Merging automatically retargets the next pull request.</p>"
      }
      b <+ "</div></li>"
    }
    b <+ "</ul>"
    b <+
      "<footer class=\"mr-merge-decision\"><span class=\"mr-merge-indicator\" data-tone=\"\{tone}\" aria-hidden=\"true\"><span class=\"ui-icon\" data-icon=\"\{icon}\"></span></span><div class=\"mr-merge-decision-text\"><h3>\{title}</h3>"
    if historical {
      b <+ "<a href=\"\{base}\">View the latest merge status</a>"
    } else if mr.status == "merged" {
      b <+
        "<p>Merged as <a class=\"path\" href=\"\{@web_ui.repo_link(repo)}/commit/\{mr.merged_sha}\">\{mr.merged_sha}</a></p>"
    } else if entry is Some(item) {
      b <+ "<p><a href=\"\{queue_url}\">View merge queue</a></p>"
      for number in item.run_numbers {
        b <+
          "<p><a href=\"\{@web_ui.repo_link(repo)}/pipelines/\{number.to_string()}\">Merge group run #\{number.to_string()}</a></p>"
      }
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
    if !historical &&
      mr.status == "merged" &&
      can_delete_source_branch &&
      mr.head_sha is Some(head_sha) {
      b <+
        "<form class=\"mr-merge-action\" method=\"post\" action=\"\{base}/delete-source-branch\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"head_sha\" value=\"\{head_sha}\"><button class=\"secondary-button\" type=\"submit\">Delete source branch</button></form>"
    }
    if !historical && can_dequeue && entry is Some(item) {
      b <+
        "<form class=\"mr-merge-action\" method=\"post\" action=\"\{base}/dequeue\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"queue_entry\" value=\"\{item.id.to_string()}\"><button type=\"submit\">Remove from queue</button></form>"
    }
    if !historical && mr.status == "open" && !busy {
      if mr.draft && editable && range is Some(_) {
        b <+
          "<div class=\"mr-merge-action\">\{merge_action(base, csrf, "ready", "Ready for review", mr, range~)}</div>"
      } else if !mr.draft && can_merge {
        b <+ "<div class=\"mr-merge-action\">"
        let label = if queue_enabled {
          "Add to merge queue"
        } else {
          "Merge pull request"
        }
        if blocker.is_empty() {
          b <+ "\{merge_action(base, csrf, "merge", label, mr, range~)}"
          if queue_enabled && !queue_items.is_empty() {
            b <+
              "\{merge_action(base, csrf, "jump-queue", "Add to front of queue", mr, range~)}"
          }
        } else {
          b <+
            "<button type=\"button\" disabled aria-describedby=\"mr-merge-blocker\">\{label}</button>"
        }
        b <+ "</div>"
      }
    }
    b <+ "</footer></section>"
  })
}
