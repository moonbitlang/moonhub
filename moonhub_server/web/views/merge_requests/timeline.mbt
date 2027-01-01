///|
fn is_review_event(kind : String) -> Bool {
  kind == "approved" || kind == "changes_requested" || kind == "withdrawn"
}

///|
fn merge_event_label(kind : String) -> String {
  match kind {
    "approved" => "Approved"
    "changes_requested" => "Requested changes"
    "withdrawn" => "Withdrew review"
    "updated" => "Updated branches"
    "source_push" => "Pushed to the source branch"
    "force_push" => "Force-pushed the source branch"
    "source_deleted" => "Deleted the source branch"
    "source_restored" => "Restored the source branch"
    "retargeted" => "Changed target branch"
    "ready" => "Marked ready for review"
    "draft" => "Converted to draft"
    "close" => "Closed the pull request"
    "reopen" => "Reopened the pull request"
    "merged" => "Merged the pull request"
    "merge_queued" => "Queued the merge"
    "merge_failed" => "Merge failed"
    "merge_dequeued" => "Removed from the merge queue"
    "checks_approved" => "Approved checks"
    _ => kind.replace_all(old="_", new=" ")
  }
}

///|
fn render_merge_timeline(
  repo : @domain.RepoId,
  base : String,
  csrf : String,
  user : @domain.CurrentUser,
  mr : @collaboration.MergeRequest,
  timeline : Array[
    (@collaboration.MergeActivity, @collaboration.MergeDiscussion?),
  ],
  ranges : Map[Int64, ReviewRange],
  before : Int64?,
  range_query : String,
  filter : String,
  selected : Int64?,
  reply_page : Int64,
  contributor : Bool,
  manager : Bool,
  reply_body : String?,
  editing_comment~ : Int64? = None,
  edit_comment_body~ : String? = None,
  edit_comment_error~ : String? = None,
) -> @moonback.Html {
  let query = "tab=discussion" + range_query
  let timeline_url = "\{base}?\{query}"
  let filtered_url = "\{timeline_url}&filter=\{filter}"
  Html(b => {
    if !timeline.is_empty() || filter != "all" || before is Some(_) {
      b <+
        "<nav class=\"mr-actions pr-timeline-nav\" aria-label=\"Conversation filters and pagination\">"
      for
        (value, label) in [
          ("all", "All activity"),
          ("unresolved", "Unresolved threads"),
          ("resolved", "Resolved threads"),
        ] {
        b <+ "<a href=\"\{timeline_url}&amp;filter=\{value}\""
        if selected is None && filter == value {
          b <+ " aria-current=\"page\""
        }
        b <+ ">\{label}</a>"
      }
      if timeline.length() > 50 {
        let (first, _) = timeline[49]
        b <+
          "<a href=\"\{filtered_url}&amp;before=\{(first.id).to_string()}\">Earlier activity</a>"
      }
      if before is Some(_) || selected is Some(_) {
        b <+ "<a href=\"\{filtered_url}\">Latest activity</a>"
      }
      b <+ "</nav>"
    }
    if timeline.is_empty() && filter != "all" {
      b <+ "<p class=\"muted\">No threads match this filter.</p>"
    }
    b <+
      "<ol class=\"pr-conversation-timeline\" aria-label=\"Conversation timeline\">"
    let length = if timeline.length() > 50 { 50 } else { timeline.length() }
    for index = length - 1; index >= 0; index = index - 1 {
      let (item, thread) = timeline[index]
      b <+ "<li data-activity-id=\"\{(item.id).to_string()}\">"
      let stale_review = is_review_event(item.kind) &&
        !ranges
        .get(item.version)
        .map(r => r.matches_review(mr))
        .unwrap_or(false)
      if thread is Some(thread) &&
        (
          !is_review_event(item.kind) ||
          !item.body.trim().is_empty() ||
          thread.reply_count > 0L ||
          selected == Some(thread.id)
        ) {
        let expanded = selected == Some(thread.id)
        let outdated = if thread.anchor is Some(original) {
          ![thread.display_anchor, Some(original)].any(value => {
            value is Some(anchor) &&
            Some(anchor.base_sha) == mr.merge_base_sha &&
            Some(anchor.head_sha) == mr.head_sha
          })
        } else {
          stale_review
        }
        b <+
          "\{render_merge_discussion(repo, base, csrf, user, thread, contributor, manager, expanded, reply_page, author_id=mr.author_id, conversation=Some(query), outdated~, reply_body=if expanded { reply_body } else { None }, editing_comment~, edit_comment_body~, edit_comment_error~)}"
        if expanded &&
          (reply_page > 1L || thread.reply_count > reply_page * 50L) {
          let url = "\{timeline_url}&discussion=\{(thread.id).to_string()}"
          b <+
            "<nav class=\"mr-actions pr-timeline-nav\" aria-label=\"Reply pagination\">"
          if reply_page > 1L {
            b <+
              "<a href=\"\{url}&amp;discussion_page=\{(reply_page - 1L).to_string()}#discussion-\{(thread.id).to_string()}\">Previous replies</a>"
          }
          if thread.reply_count > reply_page * 50L {
            b <+
              "<a href=\"\{url}&amp;discussion_page=\{(reply_page + 1L).to_string()}#discussion-\{(thread.id).to_string()}\">Next replies</a>"
          }
          b <+ "</nav>"
        }
      } else {
        b <+
          "<div class=\"pr-timeline-event\"><strong>\{item.actor}</strong> <span>\{merge_event_label(item.kind)}</span> \{@web_ui.timestamp(item.created_at, relative=true)}"
        if item.before_sha is Some(_) || item.after_sha is Some(_) {
          if item.before_sha is Some(old) {
            b <+ " <code title=\"\{old}\">\{short_sha(old)}</code>"
          }
          if item.before_sha is Some(_) && item.after_sha is Some(_) {
            b <+ " →"
          }
          if item.after_sha is Some(next) {
            b <+ " <code title=\"\{next}\">\{short_sha(next)}</code>"
          }
          b <+ "</div></li>"
          continue
        }
        if ranges.get(item.version) is Some(range) {
          b <+
            " <a href=\"\{base}?tab=changes\{range.query()}\">\{short_sha(range.head_sha)}</a>"
        } else if item.version > 0L {
          b <+ " <span class=\"muted\">Original comparison unavailable</span>"
        }
        if stale_review {
          b <+ " <span class=\"muted\">Outdated</span>"
        }
        b <+ "</div>"
        if item.kind == "merge_failed" {
          b <+
            "<p class=\"muted\">\{@domain.public_merge_job_error(item.body)}</p>"
        } else if item.kind == "merge_dequeued" {
          ()
        } else if item.kind == "merged" && !item.body.is_empty() {
          b <+
            "<a class=\"path\" href=\"\{@web_ui.repo_link(repo)}/commit/\{item.body}\">\{item.body}</a>"
        } else if !item.body.trim().is_empty() {
          b <+
            "<div class=\"markdown-body\">\{@web_ui.markdown(item.body, repo=Some(repo))}</div>"
        }
      }
      b <+ "</li>"
    }
    b <+ "</ol>"
  })
}
