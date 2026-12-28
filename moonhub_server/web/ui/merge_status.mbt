///|
pub struct MergeStatus {
  state : String
  label : String
  tone : StatusTone
}

///|
pub fn merge_status(mr : @collaboration.MergeRequest) -> MergeStatus {
  if mr.status == "merged" {
    { state: "merged", label: "Merged", tone: Accent, }
  } else if mr.status == "closed" {
    { state: "closed", label: "Closed", tone: Neutral, }
  } else if mr.status != "open" {
    { state: mr.status, label: "Unknown", tone: Neutral, }
  } else if mr.job_status == "pending" || mr.job_status == "running" {
    { state: "merging", label: "Merging", tone: Pending, }
  } else if mr.draft {
    { state: "draft", label: "Draft", tone: Neutral, }
  } else {
    { state: "open", label: "Open", tone: Passed, }
  }
}

///|
pub fn MergeStatus::badge(self : MergeStatus) -> @moonback.Html {
  status_badge(self.state, self.label, self.tone)
}

///|
pub fn thread_status_badge(state : String) -> @moonback.Html {
  match state {
    "open" => status_badge(state, "Open", Passed)
    "closed" => status_badge(state, "Closed", Neutral)
    "merged" => status_badge(state, "Merged", Accent)
    _ => status_badge(state, "Unknown", Neutral)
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
