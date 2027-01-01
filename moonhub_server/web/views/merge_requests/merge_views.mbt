///|
fn render_review_composer(
  base : String,
  csrf : String,
  mr : @collaboration.MergeRequest,
  user : @domain.CurrentUser,
  revision : @collaboration.MergeRevision?,
  selected : ReviewRange?,
  contributor : Bool,
  allow_self_approval : Bool,
  busy : Bool,
  tab : String,
  submitted : String?,
  state_action~ : @moonback.Html? = None,
  recovered~ : Map[String, String] = Map([]),
  error~ : String? = None,
  pending_comments~ : Array[@collaboration.PendingMergeComment] = [],
) -> @moonback.Html {
  let formal = tab == "changes" ||
    (submitted is Some(_) && recovered.contains("decision"))
  // Never pair a recovered review decision with newly read coordinates.
  let recovering = formal && submitted is Some(_)
  let observed = if recovering {
    Some(ReviewRange::of_form(recovered))
  } else {
    selected
  }
  let generation = if recovering {
    recovered.get("check_generation").unwrap_or("")
  } else {
    mr.check_generation.to_string()
  }
  let stale = formal &&
    (
      !current_range(revision, mr) ||
      observed != selected ||
      generation != mr.check_generation.to_string()
    )
  Html(b => {
    if contributor && (observed is Some(_) || !formal) {
      if formal {
        let pending_count = pending_comments.length()
        let open_label = if pending_count > 0 {
          "Finish review (\{pending_count.to_string()})"
        } else {
          "Review"
        }
        if !stale || submitted is Some(_) {
          b <+
            "<button type=\"button\" class=\"review-fallback\" data-review-open>\{open_label}</button>"
        }
        b <+
          "<dialog id=\"mr-review-form\" class=\"review-dialog\" aria-labelledby=\"review-dialog-title\" data-pending-review-count=\"\{pending_count.to_string()}\""
        if stale {
          b <+ " data-review-stale"
        }
        if submitted is Some(_) {
          b <+ " data-review-reopen"
        }
        b <+
          "><header><h2 id=\"review-dialog-title\">Review changes</h2><button type=\"button\" class=\"secondary-button\" data-review-close aria-label=\"Close review\">×</button></header>"
      } else {
        b <+ "<section class=\"review-composer\" id=\"mr-review-form\""
        if stale && submitted is None {
          b <+ " hidden data-review-stale"
        }
        let initial = user.display_name
          .iter()
          .next()
          .map(ch => ch.to_string().to_upper())
          .unwrap_or("?")
        b <+
          "><h2><span class=\"avatar\" aria-hidden=\"true\">\{initial}</span>Add a comment</h2>"
      }
      if error is Some(message) {
        b <+ "\{@web_ui.form_error(message)}"
      }
      if formal {
        b <+
          "<p class=\"muted\">Reviews apply to the full pull request. Pending inline comments are published together with your review, or you can post single comments immediately.</p>"
        if !pending_comments.is_empty() {
          let count = pending_comments.length()
          let noun = if count == 1 { "comment" } else { "comments" }
          b <+
            "<div class=\"pending-review-summary\"><strong>\{count.to_string()} pending inline \{noun} will be published with this review</strong><ul>"
          for item in pending_comments {
            b <+
              "<li data-pending-summary-id=\"\{item.id.to_string()}\">\{render_pending_comment_location(base, mr.target, item)}</li>"
          }
          b <+ "</ul></div>"
        }
      }
      if stale {
        b <+
          "<p class=\"settings-notice\" role=\"alert\">This comparison is no longer current. Your text is preserved. Open the current changes to start a new review.</p>"
      }
      b <+
        "<form class=\"form-stack mr-form mr-review-form\" method=\"post\" action=\"\{base}/\{if formal { "review" } else { "comment" }}?tab=\{tab}\{observed.map(r => r.query()).unwrap_or("")}\""
      if !formal {
        b <+ " id=\"pr-comment-form\""
      }
      if submitted is Some(_) {
        b <+ " data-recovered-review-draft"
      }
      b <+ "><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\">"
      if formal {
        b <+
          "\{observed.map(r => r.fields()).unwrap_or(Html(_ => ()))}<input type=\"hidden\" name=\"check_generation\" value=\"\{generation}\">"
      }
      b <+ "<label class=\"field\">"
      if formal {
        b <+ "<span>Comment</span>"
      }
      b <+ "<textarea aria-label=\"Comment\" name=\"body\""
      if !formal {
        b <+ " placeholder=\"Add your comment here…\" required"
      }
      b <+
        " rows=\"\{if formal { "6" } else { "5" }}\" maxlength=\"20000\">\{submitted.unwrap_or("")}</textarea></label>"
      if !formal {
        b <+ "</form><div class=\"comment-actions\">"
        if !stale && state_action is Some(action) {
          b <+ "\{action}"
        }
        b <+ "<button type=\"submit\" form=\"pr-comment-form\""
      } else {
        b <+
          "<div class=\"mr-review-actions\"><label class=\"field\"><span>Review</span><select aria-label=\"Review\" name=\"decision\" required>"
        let decisions = [("comment", "Comment")]
        if mr.status == "open" && !mr.draft && !busy {
          if user.id != mr.author_id || allow_self_approval {
            decisions.push(("approved", "Approve"))
          }
          if user.id != mr.author_id {
            decisions.push(("changes_requested", "Request changes"))
          }
          if user.id != mr.author_id || allow_self_approval {
            decisions.push(("withdrawn", "Withdraw review"))
          }
        }
        let decision = recovered.get("decision").unwrap_or("comment")
        for (value, label) in decisions {
          b <+ "<option value=\"\{value}\""
          if decision == value {
            b <+ " selected"
          }
          b <+ ">\{label}</option>"
        }
        if !decisions.iter().any(item => item.0 == decision) {
          b <+
            "<option value=\"\{decision}\" selected disabled>\{decision} (unavailable)</option>"
        }
        b <+ "</select></label>"
        b <+
          "<button type=\"button\" class=\"secondary-button\" data-review-close>Cancel</button><button type=\"submit\""
      }
      if stale {
        b <+ " disabled"
      }
      if formal {
        b <+ ">Submit review</button></div></form></dialog>"
      } else {
        b <+ ">Comment</button></div></section>"
      }
    }
    if (formal || stale || !contributor || observed is None) &&
      state_action is Some(action) {
      b <+ "<div class=\"comment-actions\">\{action}</div>"
    }
  })
}

///|
fn render_revoked_review_recovery(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  body : String,
) -> @moonback.Html {
  @web_ui.layout(
    "Review permission changed",
    assets,
    Html(b => {
      b <+
        "<section class=\"review-recovery\" aria-label=\"Unsent review\"><h1>Review permission changed</h1>"
      b <+
        "\{@web_ui.form_error("Your repository access changed, so this review could not be submitted.")}"
      b <+
        "<p class=\"muted\">Your review is preserved below so you can copy it. You no longer have access to this repository.</p><pre>\{body}</pre><p><a class=\"button-link secondary-button\" href=\"/\">Back to repositories</a></p></section>"
    }),
    current_user=Some(user),
  )
}

///|
fn merge_action(
  base : String,
  csrf : String,
  action : String,
  label : String,
  mr : @collaboration.MergeRequest,
  range~ : ReviewRange? = None,
  query~ : String = "",
) -> @moonback.Html {
  Html(b => {
    b <+
      "<form method=\"post\" action=\"\{base}/\{action}\{query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\">\{range.map(r => r.fields()).unwrap_or(Html(_ => ()))}<input type=\"hidden\" name=\"check_generation\" value=\"\{mr.check_generation.to_string()}\"><input type=\"hidden\" name=\"edit_version\" value=\"\{mr.edit_version.to_string()}\"><button type=\"submit\""
    if action == "close" || action == "reopen" {
      b <+ " class=\"secondary-button\""
    }
    b <+ ">"
    if action == "close" {
      b <+
        "<span class=\"ui-icon\" data-icon=\"pr-close\" aria-hidden=\"true\"></span>"
    }
    b <+ "\{label}</button></form>"
  })
}

///|
fn render_merge_list(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  rows : Array[@collaboration.MergeRequest],
  metadata : Map[Int64, @collaboration.MergeListMeta],
  counts : @collaboration.MergeStatusCounts,
  query : String,
  mine : String,
  sort : String,
  status : String,
  page : Int64,
  contributor : Bool,
  manager : Bool,
  _clone : String?,
  author_filter~ : String = "",
  reviewer_filter~ : String = "",
  assignee_filter~ : String = "",
  target_filter~ : String = "",
  filter_options~ : @collaboration.MergeFilterOptions,
) -> @moonback.Html {
  let base = "\{@web_ui.repo_link(scope.repo)}/merge-requests"
  let filters = "&q=\{@web_context.url_escape_path(query)}&mine=\{mine}" +
    (if !author_filter.is_empty() {
      "&author=\{@web_context.url_escape_path(author_filter)}"
    } else {
      ""
    }) +
    (if !reviewer_filter.is_empty() {
      "&reviewer=\{@web_context.url_escape_path(reviewer_filter)}"
    } else {
      ""
    }) +
    (if !assignee_filter.is_empty() {
      "&assignee=\{@web_context.url_escape_path(assignee_filter)}"
    } else {
      ""
    }) +
    (if !target_filter.is_empty() {
      "&target=\{@web_context.url_escape_path(target_filter)}"
    } else {
      ""
    }) +
    (if sort == "updated" { "&sort=updated" } else { "" })
  @web_ui.layout(
    "Pull requests",
    assets,
    Html(b => {
      b <+ "<div class=\"mr-page-heading\"><h1>Pull requests</h1>"
      if contributor {
        b <+
          "<a class=\"button-link\" href=\"\{base}/new\">New pull request</a>"
      }
      b <+ "</div><nav class=\"page-tabs\" aria-label=\"Pull request status\">"
      for
        (value, count) in [
          ("open", counts.open_count),
          ("merged", counts.merged_count),
          ("closed", counts.closed_count),
        ] {
        b <+ "<a href=\"\{base}?status=\{value}\{filters}\""
        if value == status {
          b <+ " aria-current=\"page\""
        }
        b <+
          ">\{value} <span class=\"pr-tab-count\">\{count.to_string()}</span></a>"
      }
      b <+
        "</nav><form class=\"list-filters\" method=\"get\"><input type=\"hidden\" name=\"status\" value=\"\{status}\"><label class=\"field\"><span>Search</span><input type=\"search\" placeholder=\"Title, number, or branch\" name=\"q\" value=\"\{query}\" maxlength=\"200\"></label><label class=\"field\"><span>View</span><select name=\"mine\">"
      for
        (key, label) in [
          ("all", "All pull requests"),
          ("author", "Authored by me"),
          ("reviews", "Needs my review"),
          ("assigned", "Assigned to me"),
        ] {
        b <+ "<option value=\"\{key}\""
        if key == mine {
          b <+ " selected"
        }
        b <+ ">\{label}</option>"
      }
      b <+
        "</select></label><label class=\"field\"><span>Author</span><select name=\"author\"><option value=\"\">Any author</option>"
      if !author_filter.is_empty() &&
        !filter_options.authors
        .iter()
        .any(u => u.name_key.to_lower() == author_filter.to_lower()) {
        b <+
          "<option value=\"\{author_filter}\" selected>@\{author_filter}</option>"
      }
      for option in filter_options.authors {
        b <+ "<option value=\"\{option.name_key}\""
        if option.name_key.to_lower() == author_filter.to_lower() &&
          !author_filter.is_empty() {
          b <+ " selected"
        }
        b <+ ">\{option.display_name} (@\{option.name_key})</option>"
      }
      b <+
        "</select></label><label class=\"field\"><span>Reviewer</span><select name=\"reviewer\"><option value=\"\">Any reviewer</option>"
      if !reviewer_filter.is_empty() &&
        !filter_options.reviewers
        .iter()
        .any(u => u.name_key.to_lower() == reviewer_filter.to_lower()) {
        b <+
          "<option value=\"\{reviewer_filter}\" selected>@\{reviewer_filter}</option>"
      }
      for option in filter_options.reviewers {
        b <+ "<option value=\"\{option.name_key}\""
        if option.name_key.to_lower() == reviewer_filter.to_lower() &&
          !reviewer_filter.is_empty() {
          b <+ " selected"
        }
        b <+ ">\{option.display_name} (@\{option.name_key})</option>"
      }
      b <+
        "</select></label><label class=\"field\"><span>Assignee</span><select name=\"assignee\"><option value=\"\">Any assignee</option>"
      if !assignee_filter.is_empty() &&
        !filter_options.assignees
        .iter()
        .any(u => u.name_key.to_lower() == assignee_filter.to_lower()) {
        b <+
          "<option value=\"\{assignee_filter}\" selected>@\{assignee_filter}</option>"
      }
      for option in filter_options.assignees {
        b <+ "<option value=\"\{option.name_key}\""
        if option.name_key.to_lower() == assignee_filter.to_lower() &&
          !assignee_filter.is_empty() {
          b <+ " selected"
        }
        b <+ ">\{option.display_name} (@\{option.name_key})</option>"
      }
      b <+
        "</select></label><label class=\"field\"><span>Base branch</span><select name=\"target\"><option value=\"\">Any base branch</option>"
      if !target_filter.is_empty() &&
        !filter_options.targets.contains(target_filter) {
        b <+
          "<option value=\"\{target_filter}\" selected>\{target_filter}</option>"
      }
      for branch in filter_options.targets {
        b <+ "<option value=\"\{branch}\""
        if branch == target_filter {
          b <+ " selected"
        }
        b <+ ">\{branch}</option>"
      }
      b <+
        "</select></label><label class=\"field\"><span>Sort</span><select name=\"sort\">"
      for
        (key, label) in [("newest", "Newest"), ("updated", "Recently updated")] {
        b <+ "<option value=\"\{key}\""
        if key == sort {
          b <+ " selected"
        }
        b <+ ">\{label}</option>"
      }
      b <+
        "</select></label><button class=\"secondary-button\" type=\"submit\">Filter</button><a href=\"\{base}?status=\{status}\">Reset</a></form><ul class=\"mr-list compact-records\">"
      for i, mr in rows {
        if i < 50 {
          let meta = metadata.get(mr.id)
          let source_label = if mr.source_repository_id is Some(_) {
            "\{mr.source_repository_owner}/\{mr.source_repository_name}:\{mr.source}"
          } else {
            mr.source
          }
          b <+
            "<li><div class=\"mr-list-title\"><a href=\"\{base}/\{mr.number.to_string()}\"><span class=\"ui-icon\" data-icon=\"git-pull-request\" aria-hidden=\"true\"></span>\{mr.title}</a>\{@web_ui.merge_status(mr).badge()}</div><p class=\"muted\">!\{mr.number.to_string()} by \{mr.author} <span class=\"path\">\{source_label}</span> into <span class=\"path\">\{mr.target}</span>\{if mr.assignee.is_empty() { "" } else { " · Assigned to " + mr.assignee }}\{@web_ui.merge_credit(mr.merged_by)}</p>"
          if meta is Some(meta) {
            b <+
              "<div class=\"record-meta\"><span>\{meta.approvals.to_string()} approvals</span><span>\{meta.requested.to_string()} review requests pending</span>"
            if !meta.checks.is_empty() {
              let (label, tone) = match meta.checks {
                "success" => ("CI passed", @web_ui.Passed)
                "failure" => ("CI failed", @web_ui.Failed)
                "pending" => ("CI pending", @web_ui.Pending)
                _ => ("CI unavailable", @web_ui.Neutral)
              }
              b <+ "\{@web_ui.status_badge(meta.checks, label, tone)}"
            }
            b <+ "\{@web_ui.timestamp(meta.updated, relative=true)}</div>"
          }
          b <+ "</li>"
        }
      }
      if rows.is_empty() {
        b <+
          "<li class=\"muted\">No matching pull requests. Change your filters or create a new request.</li>"
      }
      b <+ "</ul><nav class=\"mr-actions\" aria-label=\"Pagination\">"
      if page > 1L {
        b <+
          "<a href=\"\{base}?status=\{status}\{filters}&amp;page=\{(page - 1L).to_string()}\">Previous</a>"
      }
      if rows.length() > 50 {
        b <+
          "<a href=\"\{base}?status=\{status}\{filters}&amp;page=\{(page + 1L).to_string()}\">Next</a>"
      }
      b <+ "</nav>"
    }),
    head_end=@web_assets.repository_assets_head(assets),
    current_user=Some(user),
    navigation=@web_ui.RepositoryNavigation(
      scope.repo,
      if mine == "author" {
        "pull-author"
      } else if mine == "reviews" {
        "pull-reviews"
      } else {
        "merge-requests"
      },
      manager,
    ),
  )
}

///|
priv struct BranchPreview {
  target : String
  source : String
  commit_count : Int64
  commits : Array[@gitops.RevisionCommitInfo]
  files_count : Int32?
  diff_totals : (Int64, Int64)?
  patch : String
  truncated : Bool
  error : String?
}

///|
fn render_branch_preview(
  repo_link : String,
  preview : BranchPreview,
) -> @moonback.Html {
  Html(b => {
    b <+
      "<section class=\"mr-preview-panel\" aria-label=\"Branch changes preview\"><div class=\"mr-preview-header\"><h2>Preview changes</h2>"
    if preview.error is None {
      b <+
        "<div class=\"mr-preview-summary\"><span class=\"muted\">\{preview.commit_count.to_string()} \{if preview.commit_count == 1L { "commit" } else { "commits" }}</span>"
      if preview.files_count is Some(files) {
        b <+
          " · <span class=\"muted\">\{files.to_string()} \{if files == 1 { "file" } else { "files" }} changed</span>"
      }
      if preview.diff_totals is Some((added, removed)) {
        b <+
          " <span class=\"workspace-stats\" aria-label=\"\{added.to_string()} lines added, \{removed.to_string()} lines removed\"><span class=\"additions\">+\{added.to_string()}</span> <span class=\"deletions\">−\{removed.to_string()}</span></span>"
      }
      b <+ "</div>"
    }
    b <+ "</div>"
    if preview.error is Some(message) {
      b <+ "<p class=\"muted\">\{message}</p>"
    } else if preview.commit_count == 0L && preview.patch.is_empty() {
      b <+
        "<p class=\"muted\">There are no commits or file changes between <code>\{preview.target}</code> and <code>\{preview.source}</code>.</p>"
    } else {
      if !preview.commits.is_empty() {
        b <+ "<h3>Commits</h3><ul class=\"mr-preview-commits compact-records\">"
        for i, commit in preview.commits {
          if i < 50 {
            b <+
              "<li><a href=\"\{repo_link}/commits/\{commit.hash}\"><code>\{short_sha(commit.hash)}</code></a> <span>\{commit_subject_preview(commit.subject)}</span> <span class=\"muted\">\{commit.author}</span></li>"
          }
        }
        b <+ "</ul>"
        if preview.commit_count > 50L {
          b <+
            "<p class=\"muted\">Showing first 50 of \{preview.commit_count.to_string()} commits.</p>"
        }
      }
      b <+ "<h3>Files changed</h3>"
      if preview.truncated {
        b <+
          "<p class=\"settings-notice\" role=\"status\">Diff preview is truncated because the comparison exceeds 512 KiB. Full changes will be available after creating the pull request.</p>"
      }
      if preview.patch.is_empty() {
        b <+ "<p class=\"muted\">No file changes between these branches.</p>"
      } else {
        b <+
          "<moonhub-commit-diff><pre data-patch>\{preview.patch}</pre></moonhub-commit-diff>"
      }
    }
    b <+ "</section>"
  })
}

///|
fn render_merge_new(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  branches : Array[String],
  default_branch : String,
  csrf : String,
  form : Map[String, String],
  error : String?,
  manager~ : Bool = false,
  preview~ : BranchPreview? = None,
) -> @moonback.Html {
  let default_branch = if branches.contains(default_branch) {
    default_branch
  } else if branches.contains("main") {
    "main"
  } else if branches.contains("master") {
    "master"
  } else {
    branches.get(0).unwrap_or("")
  }
  let base = "\{@web_ui.repo_link(scope.repo)}/merge-requests"
  @web_ui.layout(
    "New pull request",
    assets,
    Html(b => {
      b <+
        "<a href=\"\{base}\">\{scope.repo.path()} / Pull requests</a><h1>New pull request</h1>"
      if error is Some(error) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{error}</p>"
      }
      if branches.length() < 2 {
        b <+
          "<p class=\"muted\">This repository needs two branches with commits.</p>"
      } else {
        b <+
          "<form class=\"form-stack mr-form repository-form\" method=\"post\" action=\"\{base}\" data-branch-comparison data-preview-url=\"\{base}/preview\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><div class=\"mr-branch-fields\">"
        for field in ["target", "source"] {
          let selected = form
            .get(field)
            .unwrap_or(
              if field == "target" {
                default_branch
              } else {
                branches
                .filter(branch => branch != default_branch)
                .get(0)
                .unwrap_or(branches[0])
              },
            )
          b <+
            "<label class=\"field\"><span>\{if field == "source" { "Compare branch" } else { "Base branch" }}</span><select aria-label=\"\{if field == "source" { "Compare branch" } else { "Base branch" }}\" name=\"\{field}\" required>"
          for branch in branches {
            b <+ "<option value=\"\{branch}\""
            if branch == selected {
              b <+ " selected"
            }
            b <+ ">\{branch}</option>"
          }
          b <+ "</select></label>"
          if field == "target" {
            b <+
              "<span class=\"branch-direction\" aria-label=\"receives changes from\">←</span>"
          }
        }
        b <+
          "</div><p class=\"settings-notice\" data-branch-warning hidden role=\"status\">Source and target must be different branches.</p><label class=\"field\"><span>Title</span><input name=\"title\" maxlength=\"200\" required value=\"\{form.get("title").unwrap_or("")}\"></label><label class=\"field\"><span>Description</span><textarea aria-label=\"Description\" name=\"description\" rows=\"7\" maxlength=\"20000\">\{form.get("description").unwrap_or("")}</textarea></label><label class=\"field\"><span>Related issue number (optional)</span><input type=\"number\" min=\"1\" name=\"issue\" value=\"\{form.get("issue").unwrap_or("")}\"></label><label class=\"field\"><span>Creation mode</span><select name=\"draft\"><option value=\"\">Ready for review</option><option value=\"on\""
        if form.get("draft") == Some("on") {
          b <+ " selected"
        }
        b <+
          ">Draft pull request</option></select></label><div class=\"mr-actions\"><button type=\"submit\">Create pull request</button><a href=\"\{base}\">Cancel</a></div></form>"
        b <+
          "<div id=\"mr-branch-preview\" class=\"mr-branch-preview\" aria-live=\"polite\">"
        if preview is Some(preview) {
          b <+
            "\{render_branch_preview(@web_ui.repo_link(scope.repo), preview)}"
        }
        b <+ "</div>"
      }
    }),
    head_end=@web_assets.repository_assets_head(assets),
    current_user=Some(user),
    navigation=@web_ui.RepositoryNavigation(
      scope.repo,
      "merge-requests",
      manager,
    ),
  )
}

///|
fn render_merge_target_field(
  branches : Array[String],
  source : String,
  target : String,
) -> @moonback.Html {
  Html(b => {
    b <+
      "<label class=\"field\"><span>Target branch</span><select name=\"target\" required aria-describedby=\"mr-target-notice\">"
    if !branches.contains(target) && !target.is_empty() {
      b <+
        "<option value=\"\{target}\" selected>\{target} (unavailable)</option>"
    }
    for branch in branches {
      if branch != source {
        b <+ "<option value=\"\{branch}\""
        if branch == target {
          b <+ " selected"
        }
        b <+ ">\{branch}</option>"
      }
    }
    b <+
      "</select></label><p class=\"muted\" id=\"mr-target-notice\">Changing the target dismisses approvals and runs checks under the new target branch rules.</p>"
  })
}

///|
fn render_merge_branch(
  repo : String,
  branch : String,
  available_refs : Array[String],
) -> @moonback.Html {
  let reference = "refs/heads/" + branch
  let copy_label = "Copy branch " + branch
  Html(b => {
    b <+ "<span class=\"mr-branch-reference\">"
    if @domain.valid_repo_path(reference) && available_refs.contains(reference) {
      let rev = @web_context.url_escape_path(reference)
      b <+ "<a href=\"\{repo}?rev=\{rev}\"><code>\{branch}</code></a>"
    } else {
      b <+ "<code>\{branch}</code>"
    }
    b <+
      " <button type=\"button\" class=\"icon-button\" data-copy-branch=\"\{branch}\" aria-label=\"\{copy_label}\" title=\"\{copy_label}\" hidden><span class=\"ui-icon\" data-icon=\"copy\" aria-hidden=\"true\"></span></button><span class=\"muted\" role=\"status\"></span></span>"
  })
}

///|
fn render_merge_detail(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  mr : @collaboration.MergeRequest,
  revision : @collaboration.MergeRevision?,
  range : ReviewRange?,
  tab : String,
  timeline : Array[
    (@collaboration.MergeActivity, @collaboration.MergeDiscussion?),
  ],
  before : Int64?,
  feedback_count : Int64,
  commit_count : Int64?,
  files_count : Int32?,
  discussions : Array[@collaboration.MergeDiscussion],
  discussion_filter : String,
  selected_discussion : Int64?,
  discussion_page : Int64,
  commits : Array[@gitops.RevisionCommitInfo],
  commit_page : Int64,
  comparison : @gitops.RevisionComparison?,
  patch : String,
  diff_error : String,
  structured_view : @moonback.Html?,
  blocker : String,
  approved : Int64,
  requested_changes : Int64,
  required : Int64,
  comparison_notice : String,
  allow_self_approval : Bool,
  contributor : Bool,
  manager : Bool,
  csrf : String,
  _clone : String?,
  checks : Array[@collaboration.MergeCheckDetail],
  reviewers : Array[@collaboration.Reviewer],
  candidates : Array[@collaboration.IssueAssignee],
  assignee_candidates~ : Array[@collaboration.IssueAssignee] = [],
  subscription : @collaboration.ThreadSubscription,
  notification_csrf : String,
  team_candidates~ : Array[@collaboration.ReviewTeamCandidate] = [],
  last_review~ : String? = None,
  timeline_ranges~ : Map[Int64, ReviewRange] = Map([]),
  queue_policy~ : @collaboration.MergeQueuePolicy? = None,
  queue_items~ : Array[@collaboration.MergeQueueItem] = [],
  stack~ : @collaboration.MergeStack = @collaboration.MergeStack::empty(""),
  inline_form~ : Map[String, String] = Map([]),
  diff_toolbar~ : @moonback.Html? = None,
  ci_annotations~ : Array[@collaboration.MergeCheckAnnotation] = [],
  acceptance_reports~ : Array[@collaboration.MergeAcceptanceReport] = [],
  deployments~ : Array[@collaboration.MergeDeploymentLink] = [],
  branches~ : Array[String] = [],
  available_refs~ : Array[String] = [],
  action_error~ : String? = None,
  review_body~ : String? = None,
  reply_body~ : String? = None,
  edit_mode~ : String = "",
  edit_values~ : Map[String, String] = Map([]),
  header_conflict~ : Bool = false,
  diff_totals~ : (Int64, Int64)? = None,
  can_delete_source_branch~ : Bool = false,
  editing_comment~ : Int64? = None,
  edit_comment_body~ : String? = None,
  changes_query~ : String = "",
  pending_comments~ : Array[@collaboration.PendingMergeComment] = [],
  external_statuses~ : Array[@collaboration.MergeExternalStatusDetail] = [],
) -> @moonback.Html {
  let repo = @web_ui.repo_link(scope.repo)
  let base = "\{repo}/merge-requests/\{mr.number}"
  let current = current_range(revision, mr)
  let selected_commit : @gitops.RevisionCommitInfo? = comparison.bind(value => {
    value.commit
  })
  let commit_query = selected_commit
    .map(commit => "&commit=" + commit.hash)
    .unwrap_or("")
  let target = revision.map(value => value.target_branch).unwrap_or(mr.target)
  let range_query = range.map(r => r.query()).unwrap_or("")
  let view_query = "tab=\{tab}" + range_query + commit_query
  let inline_view_query = if tab == "changes" {
    view_query + changes_query
  } else {
    view_query
  }
  let view_url = "\{base}?\{view_query}"
  let busy = mr.job_status == "pending" || mr.job_status == "running"
  let editable = contributor &&
    (user.id == mr.author_id || manager) &&
    mr.status != "merged" &&
    !busy
  let can_withdraw = mr.job_status == "pending" &&
    contributor &&
    (user.id == mr.author_id || manager) &&
    queue_items.any(item => item.number.0 == mr.number)
  let state_action = if editable || can_withdraw {
    let action = if mr.status == "open" { "close" } else { "reopen" }
    let label = if action == "close" {
      "Close pull request"
    } else {
      "Reopen pull request"
    }
    Some(
      merge_action(
        base,
        csrf,
        action,
        label,
        mr,
        range=if action == "reopen" { range } else { None },
      ),
    )
  } else {
    None
  }
  @web_ui.layout(
    "!\{mr.number} \{mr.title}",
    assets,
    Html(b => {
      b <+
        "<div class=\"mr-page-heading pr-page-heading\"><h1 class=\"mr-title\">\{mr.title} <span class=\"muted\">!\{mr.number.to_string()}</span></h1>"
      if editable && edit_mode != "header" {
        b <+
          "<a class=\"mr-title-edit\" href=\"\{view_url}&amp;edit=header\" aria-label=\"Edit title\" title=\"Edit title\"><span class=\"ui-icon\" data-icon=\"pencil\" aria-hidden=\"true\"></span></a>"
      }
      b <+
        "</div><div class=\"mr-branch-row\">\{@web_ui.merge_status(mr).badge()}<p class=\"mr-branch-summary\">"
      match (mr.status, target == mr.target) {
        ("merged", true) => b <+ "Merged"
        ("merged" | "closed", _) => b <+ "\{mr.author} proposed merging"
        _ => b <+ "\{mr.author} wants to merge"
      }
      if mr.source_repository_id is Some(_) {
        b <+
          " <code class=\"path\">\{mr.source_repository_owner}/\{mr.source_repository_name}:\{mr.source}</code> into \{render_merge_branch(repo, target, available_refs)}"
      } else {
        b <+
          " \{render_merge_branch(repo, mr.source, available_refs)} into \{render_merge_branch(repo, target, available_refs)}"
      }
      match (mr.status, target == mr.target) {
        ("merged", true) => b <+ " · Opened by \{mr.author}"
        ("merged", false) =>
          b <+
            " · Merged into \{render_merge_branch(repo, mr.target, available_refs)}"
        ("closed", _) => b <+ " · Closed without merging"
        _ => ()
      }
      b <+ "\{@web_ui.merge_credit(mr.merged_by)}</p></div>"
      if stack.is_stacked() {
        b <+ "\{render_merge_stack_map(repo, stack)}"
      }
      if editable && edit_mode == "header" {
        if header_conflict {
          b <+ "<div class=\"form-stack mr-form mr-header-editor\">"
        } else {
          b <+
            "<form class=\"form-stack mr-form mr-header-editor\" data-no-draft method=\"post\" action=\"\{base}/edit-header?\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"edit_version\" value=\"\{mr.edit_version.to_string()}\">"
        }
        b <+
          "<label class=\"field\"><span>Title</span><input name=\"title\" required maxlength=\"200\" value=\"\{edit_values.get("title").unwrap_or(mr.title)}\"></label>"
        if action_error is Some(message) {
          b <+ "\{@web_ui.form_error(message)}"
        }
        if mr.status == "open" && current {
          if !header_conflict && revision is Some(r) {
            b <+
              "\{ReviewRange::of_revision(r).fields(target_field="original_target")}<input type=\"hidden\" name=\"check_generation\" value=\"\{mr.check_generation.to_string()}\">"
          }
          b <+
            "\{render_merge_target_field(branches, mr.source, edit_values.get("target").unwrap_or(mr.target))}"
        }
        if header_conflict {
          b <+ "<a href=\"\{base}?edit=header\">Refresh pull request</a></div>"
        } else {
          b <+
            "<div class=\"mr-actions\"><button type=\"submit\">Save</button><a href=\"\{view_url}\">Cancel</a></div></form>"
        }
      }
      b <+ "<nav class=\"mr-tabs\" aria-label=\"Pull request views\">"
      for value in ["discussion", "commits", "checks", "changes"] {
        b <+
          "<a href=\"\{base}?tab=\{value}\{range_query}\{if value == "changes" { commit_query } else { "" }}\""
        if value == tab {
          b <+ " aria-current=\"page\""
        }
        let (label, count) = match value {
          "discussion" => ("Conversation", Some(feedback_count))
          "commits" => ("Commits", commit_count)
          "checks" => ("Checks", None)
          _ => ("Files changed", files_count.map(value => value.to_int64()))
        }
        b <+ ">\{label}"
        if count is Some(count) {
          b <+ " <span class=\"pr-tab-count\">\{count.to_string()}</span>"
        }
        b <+ "</a>"
      }
      if diff_totals is Some((added, removed)) {
        b <+
          "<span class=\"workspace-stats pr-diff-totals\" aria-label=\"\{added.to_string()} lines added, \{removed.to_string()} lines removed\"><span class=\"additions\">+\{added.to_string()}</span> <span class=\"deletions\">−\{removed.to_string()}</span></span>"
      }
      b <+ "</nav>"
      if range is Some(r) {
        if !current {
          b <+
            "<p class=\"settings-notice\" role=\"status\">Viewing a saved comparison. <a href=\"\{base}?tab=\{tab}\">View current pull request</a></p>"
        }
        if tab != "discussion" || !current {
          let start = comparison.map(c => c.base_sha).unwrap_or(r.base_sha)
          let end = comparison.map(c => c.head_sha).unwrap_or(r.head_sha)
          b <+
            "<p class=\"mr-range-summary muted\">Comparing <code title=\"\{start}\">\{short_sha(start)}</code> to <code title=\"\{end}\">\{short_sha(end)}</code> · \{r.target}</p>"
        }
        if tab == "changes" {
          b <+
            "<div class=\"mr-actions mr-range-actions\"><a href=\"\{base}?tab=changes\">All changes</a>"
          if last_review is Some(previous) && current {
            b <+
              "<a href=\"\{base}?tab=changes\{ReviewRange::{ ..r,base_sha:previous }.query()}\">Changes since your last review</a>"
          }
          b <+
            "<details><summary>Compare commits</summary><form class=\"mr-actions\" method=\"get\"><input type=\"hidden\" name=\"tab\" value=\"changes\"><input type=\"hidden\" name=\"target\" value=\"\{r.target}\"><label class=\"field\">Start SHA<input name=\"base_sha\" required value=\"\{r.base_sha}\" spellcheck=\"false\"></label><label class=\"field\">End SHA<input name=\"head_sha\" required value=\"\{r.head_sha}\" spellcheck=\"false\"></label><button>Compare</button></form></details></div>"
        }
      }
      if !comparison_notice.is_empty() {
        b <+
          "<p class=\"settings-notice\" role=\"status\">\{comparison_notice}</p>"
      }
      if action_error is Some(message) &&
        (review_body is None || !contributor) &&
        (edit_mode.is_empty() || !editable) &&
        editing_comment is None {
        b <+ "\{@web_ui.form_error(message)}"
      }
      b <+
        "<div class=\"mr-workspace\" data-view=\"\{tab}\" data-draft-actor=\"\{user.id.to_string()}\" data-draft-range=\"\{range_query}\"><div class=\"mr-main\">"
      if !contributor && review_body is Some(body) {
        b <+
          "<section class=\"review-recovery\" aria-label=\"Unsent review\"><h2>Unsent review</h2><p class=\"muted\">Your review is preserved below. You no longer have permission to submit it.</p><pre>\{body}</pre></section>"
      }
      if tab == "changes" {
        b <+
          "\{render_review_composer(base, csrf, mr, user, revision, range, contributor, allow_self_approval, busy, tab, review_body, recovered=edit_values, error=if review_body is Some(_) { action_error } else { None }, pending_comments~)}"
      }
      if tab == "discussion" {
        b <+
          "<article class=\"discussion-description mr-opening-card\" id=\"pr-body\"><header class=\"mr-event-heading issue-message-heading\"><strong>\{mr.author}</strong>\{@web_ui.timestamp(mr.created_at, relative=true)}"
        if editable && edit_mode != "body" {
          b <+
            "<details class=\"row-menu mr-body-menu\" data-dismissable><summary class=\"icon-button\" aria-label=\"Opening comment actions\"><span class=\"ui-icon\" data-icon=\"ellipsis\" aria-hidden=\"true\"></span></summary><div class=\"row-menu-panel\"><a href=\"\{view_url}&amp;edit=body#pr-body\">Edit</a></div></details>"
        }
        b <+ "</header>"
        if editable && edit_mode == "body" {
          if action_error is Some(message) {
            b <+ "\{@web_ui.form_error(message)}"
          }
          b <+
            "<form class=\"form-stack mr-form\" data-no-draft method=\"post\" action=\"\{base}/edit-body?\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"edit_version\" value=\"\{mr.edit_version.to_string()}\"><label class=\"field\"><span>Description</span><textarea aria-label=\"Description\" name=\"description\" rows=\"5\" maxlength=\"20000\">\{edit_values.get("description").unwrap_or(mr.description)}</textarea></label><div class=\"mr-actions\"><button type=\"submit\">Save changes</button><a href=\"\{view_url}#pr-body\">Cancel</a></div></form>"
        } else {
          b <+ "<div class=\"markdown-body\">"
          if mr.description.trim().is_empty() {
            b <+ "<p class=\"muted\">No description provided.</p>"
          } else {
            b <+ "\{@web_ui.markdown(mr.description, repo=Some(scope.repo))}"
          }
          b <+ "</div>"
        }
        b <+ "</article>"
        b <+
          "\{render_merge_timeline(scope.repo, base, csrf, user, mr, timeline, timeline_ranges, before, range_query, discussion_filter, selected_discussion, discussion_page, contributor, manager, reply_body, editing_comment~, edit_comment_body~, edit_comment_error=if editing_comment is Some(_) { action_error } else { None })}"
      } else if tab == "changes" || tab == "commits" {
        if tab == "changes" {
          b <+
            "<form class=\"mr-comparison-form\" method=\"get\" data-auto-submit><input type=\"hidden\" name=\"tab\" value=\"changes\">\{range.map(r => r.fields()).unwrap_or(Html(_ => ()))}<input type=\"hidden\" name=\"commit_page\" value=\"\{commit_page.to_string()}\"><label class=\"sr-only\" for=\"mr-commit\">Changes</label><select id=\"mr-commit\" name=\"commit\"><option value=\"\">All changes</option>"
          if selected_commit is Some(selected) &&
            !commits
            .iter()
            .take(100)
            .any(commit => commit.hash == selected.hash) {
            b <+
              "<option value=\"\{selected.hash}\" selected>\{selected.hash[:12].to_owned()} · \{commit_subject_preview(selected.subject)}</option>"
          }
          for i, commit in commits {
            if i < 100 {
              b <+ "<option value=\"\{commit.hash}\""
              if selected_commit is Some(selected) &&
                selected.hash == commit.hash {
                b <+ " selected"
              }
              b <+
                ">\{commit.hash[:12].to_owned()} · \{commit_subject_preview(commit.subject)}</option>"
            }
          }
          b <+
            "</select><button class=\"secondary-button no-js-submit\" type=\"submit\">View</button></form>"
        } else {
          b <+
            "\{render_revision_commits(base, @web_ui.repo_link(scope.repo), range_query, commits, commit_page)}"
        }
        if commit_page > 1L || commits.length() > 100 {
          b <+ "<nav class=\"mr-actions\" aria-label=\"Commit pagination\">"
          if commit_page > 1L {
            b <+
              "<a href=\"\{base}?tab=\{tab}\{range_query}&amp;commit_page=\{(commit_page - 1L).to_string()}\{commit_query}\">Older commits</a>"
          }
          if commits.length() > 100 {
            b <+
              "<a href=\"\{base}?tab=\{tab}\{range_query}&amp;commit_page=\{(commit_page + 1L).to_string()}\{commit_query}\">Newer commits</a>"
          }
          b <+ "</nav>"
        }
        if tab == "changes" {
          if contributor && !pending_comments.is_empty() {
            b <+
              "\{render_pending_review_panel(scope.repo, base, mr.target, csrf, pending_comments, inline_view_query)}"
          }
          if !ci_annotations.is_empty() {
            b <+ "\{render_ci_diagnostics_banner(repo, ci_annotations)}"
          }
          if !diff_error.is_empty() {
            if edit_mode == "inline" {
              b <+
                "\{render_inline_composer(user, base, csrf, range, selected_commit.map(c => c.hash).unwrap_or(""), inline_form, action_error)}"
            }
            b <+ "<p class=\"flash-error\" role=\"alert\">\{diff_error}</p>"
          } else if structured_view is Some(view) {
            if contributor && comparison is Some(comparison) {
              b <+
                "\{render_inline_composer(user, base, csrf, range, comparison.commit.map(c => c.hash).unwrap_or(""), inline_form, if edit_mode == "inline" { action_error } else { None })}"
            }
            if diff_toolbar is Some(toolbar) {
              b <+ "\{toolbar}"
            }
            b <+ "\{view}"
          } else if patch.is_empty() {
            if edit_mode == "inline" {
              b <+
                "\{render_inline_composer(user, base, csrf, range, selected_commit.map(c => c.hash).unwrap_or(""), inline_form, action_error)}"
            }
            b <+ "<p class=\"muted\">No file changes in this comparison.</p>"
          } else {
            if comparison is Some(comparison) {
              b <+
                "<section class=\"inline-review\" aria-label=\"Code discussions\">"
              if contributor {
                b <+
                  "\{render_inline_composer(user, base, csrf, range, comparison.commit.map(c => c.hash).unwrap_or(""), inline_form, if edit_mode == "inline" { action_error } else { None })}"
              }
              b <+ "</section>"
            }
            b <+
              "<moonhub-commit-diff id=\"diff-code\" data-inline-review><pre data-patch>\{patch}</pre>"
            for i, discussion in discussions {
              if i < 50 {
                if discussion.anchor is Some(anchor) {
                  if anchor.base_sha ==
                    comparison.map(c => c.base_sha).unwrap_or("") &&
                    anchor.head_sha ==
                    comparison.map(c => c.head_sha).unwrap_or("") &&
                    anchor.commit_sha ==
                    selected_commit.map(c => c.hash).unwrap_or("") {
                    let preview = StringBuilder()
                    for ch in discussion.root.body.iter().take(180) {
                      preview.write_char(ch)
                    }
                    b <+
                      "<a hidden data-inline-thread data-discussion=\"\{discussion.id.to_string()}\" data-preview=\"\{if discussion.root.kind == "comment_deleted" { "Comment deleted." } else { preview.to_string() }}\" data-old-path=\"\{anchor.old_path}\" data-new-path=\"\{anchor.new_path}\" data-side=\"\{anchor.side}\" data-start=\"\{anchor.start_line.to_string()}\" data-end=\"\{anchor.end_line.to_string()}\" href=\"\{base}?discussion=\{discussion.id.to_string()}#discussion-\{discussion.id.to_string()}\">#\{discussion.id.to_string()} · \{if discussion.resolved { "Resolved" } else { "Unresolved" }}</a>"
                  }
                }
              }
            }
            b <+ "</moonhub-commit-diff>"
          }
          b <+ "<div class=\"inline-discussions\">"
          for i, discussion in discussions {
            if i < 50 {
              let selected = selected_discussion == Some(discussion.id)
              b <+
                "\{render_merge_discussion(scope.repo, base, csrf, user, discussion, contributor, manager, selected, discussion_page, author_id=mr.author_id, presentation=Inline, conversation=Some(inline_view_query), reply_body=if selected { reply_body } else { None }, editing_comment~, edit_comment_body~, edit_comment_error=if editing_comment is Some(_) { action_error } else { None })}"
            }
          }
          if selected_discussion is Some(id) {
            if discussion_page > 1L {
              b <+
                "<a href=\"\{base}?\{inline_view_query}&amp;discussion=\{id.to_string()}&amp;discussion_page=\{(discussion_page - 1L).to_string()}#discussion-\{id.to_string()}\">Earlier replies</a>"
            }
            if discussions[0].reply_count > discussion_page * 50L {
              b <+
                "<a href=\"\{base}?\{inline_view_query}&amp;discussion=\{id.to_string()}&amp;discussion_page=\{(discussion_page + 1L).to_string()}#discussion-\{id.to_string()}\">Later replies</a>"
            }
          } else {
            if discussion_page > 1L {
              b <+
                "<a href=\"\{base}?\{inline_view_query}&amp;discussion_page=\{(discussion_page - 1L).to_string()}\">Newer code discussions</a>"
            }
            if discussions.length() > 50 {
              b <+
                "<a href=\"\{base}?\{inline_view_query}&amp;discussion_page=\{(discussion_page + 1L).to_string()}\">Older code discussions</a>"
            }
          }
          b <+ "</div>"
        }
      }
      let can_run_checks = manager &&
        contributor &&
        mr.status == "open" &&
        !mr.draft &&
        !busy &&
        comparison_notice.is_empty() &&
        current
      if tab == "discussion" || tab == "checks" {
        b <+
          "\{render_merge_box(scope.repo, base, csrf, mr, revision, range, blocker, !comparison_notice.is_empty(), approved, requested_changes, required, checks, manager && contributor, editable, can_run_checks, queue_policy is Some(_), queue_items, contributor && (manager || mr.author_id == user.id), stack~, acceptance_reports~, deployments~, external_statuses~, can_delete_source_branch~)}"
      }
      if tab == "discussion" {
        b <+
          "<div class=\"mr-conversation-actions\">\{render_review_composer(base, csrf, mr, user, revision, range, contributor, allow_self_approval, busy, tab, review_body, state_action~, recovered=edit_values, error=if review_body is Some(_) { action_error } else { None })}"
        if user.id == mr.author_id &&
          mr.status == "open" &&
          !allow_self_approval &&
          current {
          b <+
            "<p class=\"permission-hint mr-review-permission\">You authored this pull request and cannot approve it yourself.</p>"
        }
        b <+ "</div>"
      }
      b <+ "</div>"
      if tab == "discussion" {
        b <+
          "<aside class=\"mr-sidebar\" aria-label=\"Pull request details\"><section class=\"mr-reviewers mr-sidebar-section\" aria-labelledby=\"mr-reviewers-heading\"><h2 id=\"mr-reviewers-heading\">Reviewers</h2>"
        if editable &&
          mr.status == "open" &&
          !mr.draft &&
          current &&
          !candidates.is_empty() {
          b <+
            "<form class=\"mr-actions reviewer-request-form\" method=\"post\" action=\"\{base}/request-review\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><label class=\"field\"><span>Request a reviewer</span><select aria-label=\"Request a reviewer\" name=\"reviewer\" required><option value=\"\">Choose a reviewer</option>"
          for candidate in candidates {
            b <+
              "<option value=\"\{candidate.id.to_string()}\">\{candidate.display_name} (@\{candidate.name_key})</option>"
          }
          b <+
            "</select></label><button type=\"submit\">Request review</button></form>"
        }
        if editable &&
          mr.status == "open" &&
          !mr.draft &&
          current &&
          !team_candidates.is_empty() {
          b <+
            "<form class=\"mr-actions reviewer-team-request-form\" method=\"post\" action=\"\{base}/request-review\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><label class=\"field\"><span>Request a team</span><select aria-label=\"Request a team\" name=\"team_slug\" required><option value=\"\">Choose a team</option>"
          for team_candidate in team_candidates {
            let label = if team_candidate.eligible_count == 1L {
              "1 reviewer"
            } else {
              "\{team_candidate.eligible_count} reviewers"
            }
            b <+
              "<option value=\"\{team_candidate.slug}\">@\{scope.repo.owner}/\{team_candidate.slug} (\{team_candidate.display_name}, \{label})</option>"
          }
          b <+
            "</select></label><button type=\"submit\">Request team</button></form>"
        }
        if reviewers.is_empty() {
          b <+ "<p class=\"muted\">No reviewers requested yet.</p>"
        } else {
          b <+ "<ul class=\"mr-list\">"
          for reviewer in reviewers {
            b <+
              "<li><div class=\"mr-actions\"><strong>\{reviewer.display_name}</strong><span class=\"muted\">\{if reviewer.pending { "Review requested" } else { "Review submitted" }}</span>"
            if reviewer.requested_via_team is Some(team_slug) {
              b <+
                "<span class=\"muted\">via @\{scope.repo.owner}/\{team_slug}</span>"
            }
            if editable &&
              mr.status == "open" &&
              !mr.draft &&
              !reviewer.pending &&
              current {
              b <+
                "<form method=\"post\" action=\"\{base}/request-review\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"reviewer\" value=\"\{reviewer.id.to_string()}\"><button class=\"secondary-button\" type=\"submit\">Request review again</button></form>"
            }
            if editable && mr.status == "open" && current {
              b <+
                "<form method=\"post\" action=\"\{base}/remove-reviewer\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"reviewer\" value=\"\{reviewer.id.to_string()}\"><button class=\"secondary-button\" type=\"submit\">Remove</button></form>"
            }
            b <+ "</div></li>"
          }
          b <+ "</ul>"
        }
        if (editable || can_withdraw) &&
          mr.status == "open" &&
          !mr.draft &&
          current {
          b <+
            "<div class=\"mr-actions\">\{merge_action(base, csrf, "draft", "Convert to draft", mr)}</div>"
        }
        b <+
          "</section><section class=\"mr-assignees mr-sidebar-section\" aria-labelledby=\"mr-assignees-heading\"><h2 id=\"mr-assignees-heading\">Assignee</h2>"
        if mr.assignee.is_empty() {
          b <+ "<p class=\"muted\">Unassigned</p>"
        } else {
          b <+ "<p><strong>\{mr.assignee}</strong></p>"
        }
        if editable && mr.status != "merged" && !assignee_candidates.is_empty() {
          let selected_assignee = mr.assignee_id
            .map(id => id.to_string())
            .unwrap_or("0")
          b <+
            "<form class=\"mr-actions\" method=\"post\" action=\"\{base}/assignee\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><label class=\"field\"><span>Assignee</span><select aria-label=\"Assignee\" name=\"assignee\"><option value=\"0\">Unassigned</option>"
          for candidate in assignee_candidates {
            b <+ "<option value=\"\{candidate.id.to_string()}\""
            if selected_assignee == candidate.id.to_string() {
              b <+ " selected"
            }
            b <+ ">\{candidate.display_name} (@\{candidate.name_key})</option>"
          }
          b <+
            "</select></label><button class=\"secondary-button\" type=\"submit\">Update assignee</button></form>"
        }
        b <+
          "</section><section class=\"mr-sidebar-section\" aria-labelledby=\"mr-notifications-heading\"><h2 id=\"mr-notifications-heading\">Notifications</h2>\{@web_ui.render_thread_subscription(subscription, notification_csrf)}</section>"
        if mr.issue_number > 0L {
          b <+
            "<section class=\"mr-sidebar-section\"><h2>Related issue</h2><a href=\"\{@web_ui.repo_link(scope.repo)}/issues/\{mr.issue_number.to_string()}\">#\{mr.issue_number.to_string()}</a></section>"
        }
        b <+ "</aside>"
      }
      b <+ "</div>"
    }),
    head_end=@web_assets.repository_assets_head(
      assets,
      code_view=tab == "changes",
    ),
    header_content=None,
    current_user=Some(user),
    navigation=@web_ui.RepositoryNavigation(scope.repo, "pull-detail", manager),
  )
}

///|
fn render_merge_stack_map(
  repo : String,
  stack : @collaboration.MergeStack,
) -> @moonback.Html {
  let total = stack.items.length()
  let prev_item = if stack.current_index > 0 {
    Some(stack.items[stack.current_index - 1])
  } else {
    None
  }
  let next_item = if stack.current_index >= 0 &&
    stack.current_index + 1 < total &&
    !stack.has_fork {
    Some(stack.items[stack.current_index + 1])
  } else {
    None
  }
  Html(b => {
    b <+
      "<section class=\"mr-stack-map\" aria-label=\"Pull request stack\"><div class=\"mr-stack-header\"><strong>Stack</strong> <span class=\"muted\">\{total.to_string()} \{if total == 1 { "pull request" } else { "pull requests" }} onto <code>\{stack.base_branch}</code></span>"
    if prev_item is Some(_) || next_item is Some(_) {
      b <+ " <nav class=\"mr-stack-nav\" aria-label=\"Stack navigation\">"
      if prev_item is Some(prev) {
        b <+
          "<a href=\"\{repo}/merge-requests/\{prev.number.to_string()}\">Downstack !\{prev.number.to_string()}</a>"
      }
      if next_item is Some(next) {
        if prev_item is Some(_) {
          b <+ " · "
        }
        b <+
          "<a href=\"\{repo}/merge-requests/\{next.number.to_string()}\">Upstack !\{next.number.to_string()}</a>"
      }
      b <+ "</nav>"
    }
    b <+ "</div>"
    if stack.has_cycle {
      b <+
        "<p class=\"settings-notice\" role=\"status\">Circular branch dependency detected in this stack. Automatic retargeting is disabled.</p>"
    }
    if stack.has_fork {
      b <+
        "<p class=\"settings-notice\" role=\"status\">Branch fork detected in this stack. Automatic retargeting is disabled.</p>"
    }
    if stack.truncated {
      b <+
        "<p class=\"settings-notice\" role=\"status\">Stack exceeds the maximum depth of \{@collaboration.max_stack_depth.to_string()} pull requests. Automatic retargeting is disabled.</p>"
    }
    if !stack.items.is_empty() {
      b <+ "<ol class=\"mr-stack-list\">"
      for i, item in stack.items {
        let pos = i + 1
        b <+ "<li"
        if item.current {
          b <+ " data-stack-current=\"true\""
        }
        b <+
          "><span class=\"muted\">\{pos.to_string()}/\{total.to_string()}</span> <a href=\"\{repo}/merge-requests/\{item.number.to_string()}\""
        if item.current {
          b <+ " aria-current=\"page\""
        }
        b <+
          ">!\{item.number.to_string()} \{item.title}</a> <span class=\"muted\"><code>\{item.source}</code> → <code>\{item.target}</code></span>"
        if item.draft {
          b <+ " <span class=\"status-badge\">Draft</span>"
        }
        if item.in_queue {
          b <+ " <span class=\"status-badge\">In queue</span>"
        }
        if item.requested_changes > 0L {
          b <+ " <span class=\"muted\">Changes requested</span>"
        } else if item.approvals > 0L {
          b <+
            " <span class=\"muted\">\{item.approvals.to_string()} \{if item.approvals == 1L { "approval" } else { "approvals" }}</span>"
        }
        if !item.checks.is_empty() {
          let (label, tone) = match item.checks {
            "success" => ("CI passed", @web_ui.Passed)
            "failure" => ("CI failed", @web_ui.Failed)
            "pending" => ("CI pending", @web_ui.Pending)
            _ => ("CI unavailable", @web_ui.Neutral)
          }
          b <+ " \{@web_ui.status_badge(item.checks, label, tone)}"
        }
        b <+ "</li>"
      }
      b <+ "</ol>"
    }
    b <+ "</section>"
  })
}

///|
fn render_ci_diagnostics_banner(
  repo : String,
  annotations : Array[@collaboration.MergeCheckAnnotation],
) -> @moonback.Html {
  let mut errors = 0
  let mut warnings = 0
  for item in annotations {
    if item.severity == "error" {
      errors += 1
    } else if item.severity == "warning" {
      warnings += 1
    }
  }
  let summary_parts : Array[String] = []
  if errors > 0 {
    summary_parts.push(
      "\{errors.to_string()} \{if errors == 1 { "error" } else { "errors" }}",
    )
  }
  if warnings > 0 {
    summary_parts.push(
      "\{warnings.to_string()} \{if warnings == 1 { "warning" } else { "warnings" }}",
    )
  }
  if summary_parts.is_empty() {
    let total = annotations.length()
    summary_parts.push(
      "\{total.to_string()} \{if total == 1 { "notice" } else { "notices" }}",
    )
  }
  let summary = summary_parts.join(", ")
  Html(b => {
    b <+
      "<section class=\"mr-ci-diagnostics\" aria-label=\"CI diagnostics\"><details open><summary><strong>CI diagnostics</strong> <span class=\"muted\">\{summary}</span></summary><ul>"
    for i, item in annotations {
      if i >= 20 {
        let more = annotations.length() - 20
        b <+
          "<li class=\"muted\">And \{more.to_string()} more diagnostics…</li>"
        break
      }
      let job_url = "\{repo}/pipelines/\{item.run_number.to_string()}?job=\{item.job_id.to_string()}#job-\{item.job_id.to_string()}"
      b <+
        "<li data-ci-severity=\"\{item.severity}\"><span class=\"ci-diag-sev\">\{item.severity}</span> "
      if !item.file.is_empty() {
        b <+ "<code>\{item.file}"
        if item.line > 0 {
          b <+ ":\{item.line.to_string()}"
          if item.column > 0 {
            b <+ ":\{item.column.to_string()}"
          }
        }
        b <+ "</code> "
      }
      b <+ "<a href=\"\{job_url}\">\{item.workflow} / \{item.job_name}</a>"
      if !item.title.is_empty() {
        b <+ " · <span>\{item.title}</span>"
      }
      if !item.message.is_empty() {
        b <+ "<pre>\{item.message}</pre>"
      }
      b <+ "</li>"
    }
    b <+ "</ul></details></section>"
  })
}

///|
fn required_approvals_text(approvals : Int64) -> String {
  let noun = if approvals == 1L { "approval" } else { "approvals" }
  "\{approvals.to_string()} \{noun} required"
}

///|
fn render_branch_rules(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  rules : Array[@collaboration.BranchRule],
  csrf : String,
  error~ : String? = None,
  submitted~ : Map[String, String] = Map([]),
  status_apps~ : Array[@collaboration.StatusApp] = [],
  created_app~ : @collaboration.CreatedStatusApp? = None,
  app_error~ : String? = None,
) -> @moonback.Html {
  let base = "\{@web_ui.repo_link(scope.repo)}/settings/branches"
  @web_ui.layout(
    "Branch protection",
    assets,
    Html(b => {
      b <+ "<h1>Branch protection</h1>"
      if error is Some(message) {
        b <+ "\{@web_ui.form_error(message)}"
      }
      b <+ "<ul class=\"mr-list\">"
      let submitted_branch = submitted.get("branch").unwrap_or("")
      let mut reopened = false
      for rule in rules {
        let branch = rule.branch
        let approvals = required_approvals_text(rule.required_approvals)
        b <+
          "<li class=\"mr-rule mr-branch-rule\"><div class=\"mr-rule-summary\"><strong class=\"path\">\{branch}</strong><p class=\"muted\">Pull requests only · \{approvals} · \{if rule.allow_self_approval { "Author approval allowed" } else { "Author approval disabled" }}</p>"
        if rule.merge_queue is Some(queue) {
          b <+
            "<p><a href=\"\{@web_ui.repo_link(scope.repo)}/merge-queue?branch=\{@web_context.url_escape_path(branch)}\">View merge queue</a> · \{queue.merge_method} · \{queue.build_concurrency.0.to_string()} concurrent builds</p>"
        }
        for check in rule.checks {
          let path = check.selector()
          b <+ "<p class=\"path\">\{path}</p>"
        }
        b <+ "</div><div class=\"mr-rule-actions\">"
        let editing = error is Some(_) &&
          branch == submitted_branch &&
          submitted.get("action") != Some("remove")
        if editing {
          reopened = true
        }
        b <+ "<details class=\"mr-edit\""
        if editing {
          b <+ " open"
        }
        b <+
          "><summary>Edit rule</summary>\{render_branch_rule_form(base, csrf, Some(rule), submitted=if editing { submitted } else { Map([]) })}</details><details class=\"danger-confirmation\"><summary>Remove protection</summary><p>Removing protection allows direct pushes to <code>\{branch}</code>. Confirm removal of this branch rule.</p><form method=\"post\" action=\"\{base}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"branch\" value=\"\{branch}\"><button class=\"danger-button\" type=\"submit\" name=\"action\" value=\"remove\">Remove protection</button></form></details></div></li>"
      }
      if rules.is_empty() {
        b <+ "<li class=\"muted\">No protected branches.</li>"
      }
      let new_rule = if !reopened && submitted.get("action") != Some("remove") {
        submitted
      } else {
        Map([])
      }
      b <+
        "</ul>\{render_branch_rule_form(base, csrf, None, submitted=new_rule)}"
      b <+
        "<section class=\"settings-section\" id=\"external-status-apps\" aria-label=\"External status Apps\"><h2>External status Apps</h2><p class=\"muted\">Register an external status App to publish commit statuses via <code>POST /repos/\{scope.repo.owner}/\{scope.repo.name}/statuses/:sha</code> and require them in branch protection using <code>app::&lt;slug&gt;::&lt;context&gt;</code>.</p>"
      if app_error is Some(message) {
        b <+ "\{@web_ui.form_error(message)}"
      }
      if created_app is Some(created) {
        b <+
          "<div class=\"settings-notice\" role=\"status\"><p>Created external status App <strong>\{created.app.name}</strong> (<code>\{created.app.slug}</code>). Save this token now; it will not be shown again:</p><p><code>\{created.token}</code></p></div>"
      }
      if status_apps.is_empty() {
        b <+ "<p class=\"muted\">No external status Apps registered.</p>"
      } else {
        b <+ "<ul class=\"mr-list\">"
        for app in status_apps {
          b <+
            "<li class=\"mr-rule\"><div><strong>\{app.name}</strong> (<code>\{app.slug}</code>) "
          if app.revoked_at is Some(revoked) {
            b <+ "<span class=\"muted\">Revoked \{revoked}</span>"
          } else {
            b <+
              "<span class=\"muted\">Active · selector <code>app::\{app.slug}::&lt;context&gt;</code></span>"
          }
          b <+ "</div>"
          if app.revoked_at is None {
            b <+
              "<form method=\"post\" action=\"\{base}/apps/\{app.id.to_string()}/revoke\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><button class=\"danger-button\" type=\"submit\">Revoke App</button></form>"
          }
          b <+ "</li>"
        }
        b <+ "</ul>"
      }
      b <+
        "<form class=\"form-stack mr-form\" method=\"post\" action=\"\{base}/apps\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><label class=\"field\"><span>App slug</span><input name=\"slug\" required maxlength=\"64\" spellcheck=\"false\" placeholder=\"ci-bot\"></label><label class=\"field\"><span>App display name</span><input name=\"name\" required maxlength=\"100\" placeholder=\"CI Bot\"></label><button class=\"primary-button\" type=\"submit\">Create status App</button></form></section>"
    }),
    current_user=Some(user),
    navigation=@web_ui.RepositoryNavigation(scope.repo, "settings", true),
  )
}

///|
fn render_branch_rule_form(
  base : String,
  csrf : String,
  rule : @collaboration.BranchRule?,
  submitted~ : Map[String, String] = Map([]),
) -> @moonback.Html {
  let branch = submitted
    .get("branch")
    .unwrap_or(rule.map(rule => rule.branch).unwrap_or(""))
  let approvals = submitted
    .get("approvals")
    .map_or(rule.map(rule => rule.required_approvals).unwrap_or(1L), value => {
      if value == "0" {
        0L
      } else {
        1L
      }
    })
  let checks = submitted
    .get("checks")
    .unwrap_or(
      rule
      .map(rule => rule.checks.map(check => check.selector()).join("\n"))
      .unwrap_or(""),
    )
  let self_approval = if submitted.is_empty() {
    rule.map(rule => rule.allow_self_approval).unwrap_or(false)
  } else {
    submitted.get("allow_self_approval") == Some("on")
  }
  let dismiss_stale = submitted
    .get("dismiss_stale_approvals")
    .map(v => v == "true")
    .unwrap_or(rule.map(r => r.dismiss_stale_approvals).unwrap_or(true))
  let last_push = submitted
    .get("require_last_push_approval")
    .map(v => v == "true")
    .unwrap_or(rule.map(r => r.require_last_push_approval).unwrap_or(false))
  let preserve_rebase = submitted
    .get("preserve_approvals_on_equivalent_rebase")
    .map(v => v == "true")
    .unwrap_or(
      rule.map(r => r.preserve_approvals_on_equivalent_rebase).unwrap_or(false),
    )
  let policy = submitted
    .get("check_policy")
    .unwrap_or(rule.map(r => r.check_policy).unwrap_or("candidate"))
  let saved_queue = rule.bind(rule => rule.merge_queue)
  let queue = saved_queue.unwrap_or(@collaboration.MergeQueuePolicy::default())
  let enabled = if submitted.is_empty() {
    saved_queue is Some(_)
  } else {
    submitted.get("merge_queue") == Some("on")
  }
  let only_passing = if submitted.is_empty() {
    queue.only_passing
  } else {
    submitted.get("queue_only_passing") == Some("on")
  }
  let merge_method = submitted
    .get("queue_merge_method")
    .unwrap_or(queue.merge_method)
  let queue_mode = submitted
    .get("queue_mode")
    .unwrap_or(queue.effective_queue_mode())
  Html(b => {
    b <+
      "<form class=\"form-stack mr-form\" method=\"post\" action=\"\{base}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><label class=\"field\"><span>Branch name</span><input name=\"branch\" value=\"\{branch}\" required maxlength=\"200\" spellcheck=\"false\""
    if rule is Some(_) {
      b <+ " readonly"
    }
    b <+
      "></label><label class=\"field\"><span>Required approvals</span><select name=\"approvals\" aria-label=\"Required approvals\"><option value=\"1\""
    if approvals == 1L {
      b <+ " selected"
    }
    b <+ ">1 approval</option><option value=\"0\""
    if approvals == 0L {
      b <+ " selected"
    }
    b <+
      ">No approval required</option></select></label><label class=\"checkbox-field\"><input type=\"checkbox\" name=\"allow_self_approval\""
    if self_approval {
      b <+ " checked"
    }
    b <+
      "><span>Allow authors to approve their own pull requests</span></label><p class=\"muted\">Author approval counts toward required approvals for this branch. Disabled by default.</p>"
    for
      (key, label, selected) in [
        (
          "dismiss_stale_approvals", "Dismiss approvals when changes differ", dismiss_stale,
        ),
        (
          "require_last_push_approval", "Require approval from someone other than the latest pusher",
          last_push,
        ),
        (
          "preserve_approvals_on_equivalent_rebase", "Preserve approvals on equivalent rebase (patch-id match)",
          preserve_rebase,
        ),
      ] {
      b <+
        "<label class=\"field\"><span>\{label}</span><select name=\"\{key}\"><option value=\"true\""
      if selected {
        b <+ " selected"
      }
      b <+ ">Yes</option><option value=\"false\""
      if !selected {
        b <+ " selected"
      }
      b <+ ">No</option></select></label>"
    }
    b <+
      "<label class=\"field\"><span>Required results (one per line)</span><textarea name=\"checks\" aria-label=\"Required results (one per line)\" rows=\"3\" maxlength=\"4096\" spellcheck=\"false\" placeholder=\".github/workflows/build.yml\">\{checks}</textarea><small>Use a workflow path, append ::job::name or ::check::name, or use app::slug::status for an external status App.</small></label><label class=\"field\"><span>Check policy</span><select name=\"check_policy\">"
    for
      (value, label) in [
        ("candidate", "Test the merge candidate"),
        ("strict", "Require the source branch to be up to date"),
        ("loose", "Allow checks on the source commit"),
      ] {
      b <+ "<option value=\"\{value}\""
      if value == policy {
        b <+ " selected"
      }
      b <+ ">\{label}</option>"
    }
    b <+ "</select></label>"
    b <+
      "<fieldset><legend>Merge queue</legend><label class=\"checkbox-field\"><input type=\"checkbox\" name=\"merge_queue\""
    if enabled {
      b <+ " checked"
    }
    b <+
      "><span>Require merge queue</span></label><label class=\"field\"><span>Queue strategy</span><select name=\"queue_mode\"><option value=\"speculative\""
    if queue_mode == "speculative" {
      b <+ " selected"
    }
    b <+ ">Speculative (per-position CI)</option><option value=\"batched\""
    if queue_mode == "batched" {
      b <+ " selected"
    }
    b <+
      ">Batched (single-CI batch &amp; binary bisect)</option></select></label><label class=\"field\"><span>Merge method</span><select name=\"queue_merge_method\">"
    for
      (value, label) in [
        ("merge", "Merge commit"),
        ("squash", "Squash"),
        ("rebase", "Rebase"),
      ] {
      b <+ "<option value=\"\{value}\""
      if value == merge_method {
        b <+ " selected"
      }
      b <+ ">\{label}</option>"
    }
    b <+ "</select></label>"
    for
      (name, label, saved, maximum) in [
        (
          "queue_build_concurrency",
          "Concurrent builds",
          queue.build_concurrency.0,
          100,
        ),
        (
          "queue_timeout_minutes",
          "Check timeout in minutes",
          queue.timeout_minutes.0,
          1440,
        ),
        (
          "queue_minimum_batch",
          "Minimum pull requests per merge",
          queue.minimum_batch.0,
          100,
        ),
        (
          "queue_maximum_batch",
          "Maximum pull requests per merge",
          queue.maximum_batch.0,
          100,
        ),
        (
          "queue_batch_wait_minutes",
          "Wait for minimum batch in minutes",
          queue.batch_wait_minutes.0,
          1440,
        ),
      ] {
      let value = submitted.get(name).unwrap_or(saved.to_string())
      b <+
        "<label class=\"field\"><span>\{label}</span><input type=\"number\" name=\"\{name}\" min=\"1\" max=\"\{maximum.to_string()}\" value=\"\{value}\"></label>"
    }
    b <+
      "<label class=\"checkbox-field\"><input type=\"checkbox\" name=\"queue_only_passing\""
    if only_passing {
      b <+ " checked"
    }
    b <+
      "><span>Only merge non-failing pull requests</span></label></fieldset><button type=\"submit\">\{if rule is Some(_) { "Save rule" } else { "Protect branch" }}</button></form>"
  })
}

///|
fn render_merge_queue(
  assets : Map[String, String],
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  branch : String,
  items : Array[@collaboration.MergeQueueItem],
) -> @moonback.Html {
  let base = @web_ui.repo_link(repo)
  @web_ui.layout(
    "Merge queue",
    assets,
    Html(b => {
      b <+ "<h1>Merge queue</h1><p class=\"path\">\{branch}</p>"
      if items.is_empty() {
        b <+ "<p class=\"muted\">No pull requests are queued.</p>"
      }
      b <+ "<ol class=\"mr-list\">"
      for item in items {
        let state = match item.state {
          Queued => "Waiting in queue"
          Pending => "Preparing checks"
          _ => "Checking candidate"
        }
        b <+
          "<li class=\"mr-rule\"><a href=\"\{base}/merge-requests/\{item.number.to_string()}\">\{item.title} !\{item.number.to_string()}</a><p>\{state}</p>"
        if !item.candidate_sha.is_empty() {
          b <+
            "<p><a class=\"path\" href=\"\{base}/commit/\{item.candidate_sha}\">\{item.candidate_sha}</a></p>"
        }
        for number in item.run_numbers {
          b <+
            "<p><a href=\"\{base}/pipelines/\{number.to_string()}\">Workflow run #\{number.to_string()}</a></p>"
        }
        b <+ "</li>"
      }
      b <+ "</ol>"
    }),
    current_user=Some(actor),
    navigation=@web_ui.RepositoryNavigation(repo, "pull-detail", false),
  )
}
