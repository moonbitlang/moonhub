///|
pub fn merge_status(mr : @collaboration.MergeRequest) -> String {
  if mr.status == "merged" {
    "Merged"
  } else if mr.status == "closed" {
    "Closed"
  } else if mr.job_status == "pending" || mr.job_status == "running" {
    "Merging"
  } else if mr.draft {
    "Draft"
  } else {
    "Open"
  }
}

///|
pub fn committer_credit(committer : String?) -> @moonback.Html {
  Html(b => {
    if committer is Some(name) {
      b <+ "<span class=\"muted\"> · Committed by \{name}</span>"
    }
  })
}

///|
pub fn merge_credit(merged_by : @domain.UserSummary?) -> @moonback.Html {
  Html(b => {
    if merged_by is Some(actor) {
      b <+
        " · <span data-merged-by=\"\{actor.id.to_string()}\">Merged by \{actor.display_name} (@\{actor.name_key})</span>"
    }
  })
}
