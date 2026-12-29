///|
#derive(Eq)
priv struct ReviewRange {
  base_sha : String
  head_sha : String
  target : String
  target_sha : String?
}

///|
// Navigation pins an integration tip only for an explicitly selected or
// archived comparison. The resolved revision always has a concrete tip.
fn ReviewRange::of_revision(
  r : @collaboration.MergeRevision,
  exact~ : Bool = true,
) -> ReviewRange {
  {
    base_sha: r.base_sha,
    head_sha: r.source_sha,
    target: r.target_branch,
    target_sha: if exact {
      Some(r.target_sha)
    } else {
      None
    },
  }
}

///|
fn ReviewRange::of_form(form : Map[String, String]) -> ReviewRange {
  {
    base_sha: form.get("base_sha").unwrap_or(""),
    head_sha: form.get("head_sha").unwrap_or(""),
    target: form.get("target").unwrap_or(""),
    target_sha: form.get("target_sha"),
  }
}

///|
fn ReviewRange::query(self : ReviewRange) -> String {
  "&base_sha=" +
  @web_context.url_escape_path(self.base_sha) +
  "&head_sha=" +
  @web_context.url_escape_path(self.head_sha) +
  "&target=" +
  @web_context.url_escape_path(self.target) +
  self.target_sha
  .map(sha => "&target_sha=" + @web_context.url_escape_path(sha))
  .unwrap_or("")
}

///|
fn ReviewRange::fields(self : ReviewRange) -> @moonback.Html {
  Html(b => {
    b <+
      "<input type=\"hidden\" name=\"base_sha\" value=\"\{self.base_sha}\"><input type=\"hidden\" name=\"head_sha\" value=\"\{self.head_sha}\"><input type=\"hidden\" name=\"target\" value=\"\{self.target}\">"
    if self.target_sha is Some(sha) {
      b <+ "<input type=\"hidden\" name=\"target_sha\" value=\"\{sha}\">"
    }
  })
}

///|
async fn ReviewRange::resolve(
  self : ReviewRange,
  git_dir : String,
  pool : @database.Database,
  mr : @collaboration.MergeRequest,
) -> @collaboration.MergeRevision {
  guard @gitops.valid_commit_sha(self.base_sha) &&
    @gitops.valid_commit_sha(self.head_sha) &&
    !self.target.is_empty() &&
    (
      self.target_sha is None ||
      (self.target_sha is Some(sha) && @gitops.valid_commit_sha(sha))
    ) else {
    raise @domain.BadRequest(
      message="Choose a target and two full commit SHAs.",
    )
  }
  @collaboration.merge_range(
    pool,
    git_dir,
    mr,
    self.base_sha,
    self.head_sha,
    self.target,
    target_sha?=self.target_sha,
  )
}

///|
async fn requested_revision(
  git_dir : String,
  pool : @database.Database,
  mr : @collaboration.MergeRequest,
  query : @moonback.QueryParams,
) -> (@collaboration.MergeRevision, ReviewRange)? {
  let explicit = ["head_sha", "base_sha", "target", "target_sha"].any(key => {
    query.has(key)
  })
  if query.get("activity") is Some(activity) {
    guard !explicit && !query.has("version") else {
      raise @domain.BadRequest(message="Conflicting comparison coordinates.")
    }
    let revision = @collaboration.comparison_for_activity(
      pool,
      mr,
      version=@web_context.positive_resource_number(activity),
    )
    return Some((revision, ReviewRange::of_revision(revision, exact=true)))
  }
  if query.get("version") is Some(version) {
    guard !explicit else {
      raise @domain.BadRequest(message="Conflicting comparison coordinates.")
    }
    let revision = @collaboration.legacy_merge_range(
      pool,
      mr,
      @web_context.positive_resource_number(version),
    )
    return Some((revision, ReviewRange::of_revision(revision, exact=true)))
  }
  if explicit {
    let range : ReviewRange = {
      head_sha: query.get("head_sha").unwrap_or(""),
      base_sha: query.get("base_sha").unwrap_or(""),
      target: query.get("target").unwrap_or(mr.target),
      target_sha: query.get("target_sha"),
    }
    Some((range.resolve(git_dir, pool, mr), range))
  } else if mr.head_sha is Some(_) {
    let revision = @collaboration.current_comparison(mr)
    Some((revision, ReviewRange::of_revision(revision, exact=false)))
  } else {
    None
  }
}

///|
fn preserved_range(query : @moonback.QueryParams) -> String {
  let builder = StringBuilder()
  for key in ["base_sha", "head_sha", "target", "target_sha"] {
    if query.get(key) is Some(value) {
      builder.write_string("&\{key}=" + @web_context.url_escape_path(value))
    }
  }
  builder.to_string()
}

///|
fn form_review_range(
  form : Map[String, String],
) -> @collaboration.ObservedReviewRange raise {
  {
    head_sha: form.get("head_sha").unwrap_or(""),
    target: form.get("target").unwrap_or(""),
    merge_base_sha: form.get("base_sha").unwrap_or(""),
    check_generation: @web_context.positive_resource_number(
      form.get("check_generation").unwrap_or(""),
    ),
  }
}

///|
fn require_check_authorization(
  mr : @collaboration.MergeRequest,
  form : Map[String, String],
) -> Unit raise {
  let observed = form_review_range(form)
  guard @gitops.valid_commit_sha(observed.head_sha) &&
    !observed.target.is_empty() else {
    raise @domain.BadRequest(message="Choose a head SHA and target branch.")
  }
  guard Some(observed.head_sha) == mr.head_sha &&
    observed.target == mr.target &&
    observed.check_generation == mr.check_generation &&
    (!form.contains("base_sha") || form.get("base_sha") == mr.merge_base_sha) &&
    (!form.contains("target_sha") || form.get("target_sha") == mr.target_sha) else {
    raise @domain.StaleVersion(
      message="The reviewed code or target has changed. Review the current comparison before submitting.",
    )
  }
}

///|
fn short_sha(value : String) -> String {
  if value.length() > 12 {
    value[:12].to_owned()
  } else {
    value
  }
}

///|
fn ReviewRange::matches_review(
  self : ReviewRange,
  mr : @collaboration.MergeRequest,
) -> Bool {
  Some(self.base_sha) == mr.merge_base_sha &&
  Some(self.head_sha) == mr.head_sha &&
  self.target == mr.target
}

///|
fn current_range(
  revision : @collaboration.MergeRevision?,
  mr : @collaboration.MergeRequest,
) -> Bool {
  match revision {
    None => mr.head_sha is None
    Some(r) =>
      ReviewRange::of_revision(r).matches_review(mr) &&
      Some(r.target_sha) == mr.target_sha
  }
}
