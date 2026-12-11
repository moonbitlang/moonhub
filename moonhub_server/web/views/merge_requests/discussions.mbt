///|
priv enum DiscussionPresentation {
  Standard
  Inline
}

///|
fn render_discussion_comment(
  repo : @domain.RepoId,
  base : String,
  csrf : String,
  user : @domain.CurrentUser,
  item : @collaboration.MergeActivity,
  discussion : Int64,
  contributor : Bool,
  manager : Bool,
  conversation : String?,
  latest : Int64,
  presentation~ : DiscussionPresentation = Standard,
) -> @moonback.Html {
  let inline = presentation is Inline
  let view_query = conversation.map(query => "?\{query}").unwrap_or("")
  let permalink = conversation.map(query => query + "&").unwrap_or("")
  let actions = @moonback.Html(b => {
    if inline {
      b <+
        "<a href=\"\{base}?\{permalink}discussion=\{discussion.to_string()}&amp;comment=\{item.id.to_string()}#comment-\{item.id.to_string()}\">Link to comment</a>"
    }
    if contributor &&
      (manager || item.actor_id == Some(user.id)) &&
      (item.kind == "comment" || item.kind == "comment_deleted") {
      let action = if item.kind == "comment_deleted" {
        "restore-comment"
      } else {
        "delete-comment"
      }
      b <+
        "<form class=\"\{if inline { "inline-form" } else { "" }}\" method=\"post\" action=\"\{base}/\{action}\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"comment\" value=\"\{item.id.to_string()}\"><input type=\"hidden\" name=\"discussion\" value=\"\{discussion.to_string()}\"><input type=\"hidden\" name=\"version\" value=\"\{item.version.to_string()}\"><button class=\"secondary-button\" type=\"submit\">\{if item.kind == "comment_deleted" { "Restore comment" } else { "Delete comment" }}</button></form>"
    }
  })
  Html(b => {
    b <+
      "<div class=\"discussion-comment\{if inline { " inline-comment" } else { "" }}\" id=\"comment-\{item.id.to_string()}\"><div class=\"mr-event-heading\">"
    if inline {
      b <+
        "<span class=\"avatar\" aria-hidden=\"true\">\{item.actor.iter().next().map(ch => ch.to_string().to_upper()).unwrap_or("?")}</span>"
    }
    b <+
      "<strong>\{item.actor}</strong>\{@web_ui.timestamp(item.created_at, relative=inline || conversation is Some(_))}"
    if inline {
      b <+
        "<details class=\"row-menu inline-comment-menu\" data-dismissable><summary aria-label=\"Comment actions\" title=\"Comment actions\">⋯</summary><div class=\"row-menu-panel\">\{actions}</div></details>"
    } else {
      b <+
        "<a href=\"\{base}?\{permalink}discussion=\{discussion.to_string()}&amp;comment=\{item.id.to_string()}#comment-\{item.id.to_string()}\">#\{item.id.to_string()}</a>"
    }
    b <+ "</div>"
    if item.kind == "comment_deleted" {
      b <+ "<p class=\"muted\">Comment deleted.</p>"
    } else {
      if item.kind != "comment" && is_review_event(item.kind) {
        b <+
          "<p class=\"muted\">\{merge_event_label(item.kind)}\{if conversation is Some(_) && item.version != latest { " · Outdated" } else { "" }}</p>"
      }
      if !item.body.trim().is_empty() {
        b <+
          "<div class=\"mr-comment markdown-body\">\{@web_ui.markdown(item.body, repo=Some(repo))}</div>"
      }
    }
    if !inline {
      b <+ "\{actions}"
    }
    b <+ "</div>"
  })
}

///|
fn render_merge_discussion(
  repo : @domain.RepoId,
  base : String,
  csrf : String,
  user : @domain.CurrentUser,
  discussion : @collaboration.MergeDiscussion,
  contributor : Bool,
  manager : Bool,
  selected : Bool,
  page : Int64,
  reply_body~ : String? = None,
  conversation~ : String? = None,
  latest~ : Int64 = 0L,
  presentation~ : DiscussionPresentation = Standard,
) -> @moonback.Html {
  let inline = presentation is Inline
  let view_query = if inline {
    "?tab=changes&version=\{discussion.version}&commit=\{discussion.anchor.map(a => a.commit_sha).unwrap_or("")}"
  } else {
    conversation.map(query => "?\{query}").unwrap_or("")
  }
  let permalink = conversation.map(query => query + "&").unwrap_or("")
  let card = conversation is Some(_) && discussion.anchor is None
  let id = discussion.id
  let preview = if discussion.root.kind == "comment_deleted" {
    "Comment deleted."
  } else {
    let text = StringBuilder()
    for ch in discussion.root.body.trim().iter().take(120) {
      text.write_char(
        if ch == '\n' || ch == '\r' || ch == '\t' {
          ' '
        } else {
          ch
        },
      )
    }
    text.to_string() +
    (if discussion.root.body.length() > 120 { "…" } else { "" })
  }
  Html(b => {
    if card {
      b <+
        "<article class=\"mr-discussion mr-feedback-card\" id=\"discussion-\{id.to_string()}\">"
    } else {
      b <+
        "<details class=\"mr-discussion\{if inline { " inline-thread" } else { "" }}\" id=\"discussion-\{id.to_string()}\""
      if discussion.anchor is Some(anchor) {
        b <+
          " data-discussion-anchor data-anchor=\"\{Json(anchor).stringify()}\""
      }
      if !discussion.resolved || selected {
        b <+ " open"
      }
      b <+
        "><summary><span class=\"discussion-author\">\{discussion.root.actor} · v\{discussion.version.to_string()}</span>"
      if inline {
        b <+ "<span class=\"inline-thread-toggle\">Hide thread</span>"
      }
      b <+
        "<span class=\"discussion-state\" data-resolved=\"\{discussion.resolved.to_string()}\">\{if discussion.resolved { "Resolved" } else { "Unresolved" }}</span><span class=\"muted\">\{discussion.reply_count.to_string()} \{if discussion.reply_count == 1L { "reply" } else { "replies" }}</span><span class=\"discussion-preview\">#\{id.to_string()} · \{preview}</span></summary><div class=\"discussion-content\">"
    }
    if discussion.anchor is Some(anchor) {
      let path = if anchor.side == "old" {
        anchor.old_path
      } else {
        anchor.new_path
      }
      b <+
        "<p class=\"discussion-anchor\"><a href=\"\{base}?tab=changes&amp;version=\{discussion.version.to_string()}&amp;commit=\{anchor.commit_sha}&amp;discussion=\{id.to_string()}&amp;code=\{id.to_string()}&amp;mode=line&amp;ignore_comments=false&amp;ignore_tests=false#diff-code\">\{path} · \{anchor.side} L\{anchor.start_line.to_string()}–\{anchor.end_line.to_string()}</a> · \{if anchor.commit_sha.is_empty() { "All changes" } else { "Commit " + anchor.commit_sha[:12].to_owned() }}</p><pre class=\"anchor-context\">\{anchor.context}</pre>"
    }
    if !discussion.state_actor.is_empty() {
      b <+
        "<p class=\"muted\">\{if discussion.resolved { "Resolved" } else { "Reopened" }} by \{discussion.state_actor} · \{@web_ui.timestamp(discussion.state_changed_at)}</p>"
    }
    b <+
      "\{render_discussion_comment(repo, base, csrf, user, discussion.root, id, contributor, manager, conversation, latest, presentation~)}"
    if !selected && discussion.reply_count > 3L {
      b <+
        "<a href=\"\{base}?\{permalink}discussion=\{id.to_string()}#discussion-\{id.to_string()}\">View all \{discussion.reply_count.to_string()} replies</a><p class=\"muted\">Showing the latest 3 replies.</p>"
    }
    if selected && page > 1L {
      b <+ "<p class=\"muted\">Replies, page \{page.to_string()}</p>"
    }
    b <+ "<ol class=\"discussion-replies\">"
    for reply in discussion.replies {
      b <+
        "<li>\{render_discussion_comment(repo, base, csrf, user, reply, id, contributor, manager, conversation, latest, presentation~)}</li>"
    }
    b <+ "</ol>"
    if selected && discussion.reply_count > page * 50L {
      b <+
        "<button type=\"button\" class=\"secondary-button\" data-replies-more data-discussion=\"\{id.to_string()}\" data-after=\"\{discussion.replies.last().map(reply => reply.id.to_string()).unwrap_or("0")}\">Load more replies</button>"
    }
    b <+ "<div class=\"mr-actions discussion-controls\">"
    if discussion.can_resolve {
      let action = if discussion.resolved {
        "reopen-discussion"
      } else {
        "resolve-discussion"
      }
      b <+
        "<form method=\"post\" action=\"\{base}/\{action}\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"discussion\" value=\"\{id.to_string()}\"><input type=\"hidden\" name=\"state_version\" value=\"\{discussion.state_version.to_string()}\"><button class=\"secondary-button\" type=\"submit\">\{if discussion.resolved { "Reopen discussion" } else { "Resolve discussion" }}</button></form>"
    }
    if conversation is None || inline {
      b <+ "</div>"
    }
    if contributor {
      b <+ "<details class=\"discussion-reply\""
      if reply_body is Some(_) {
        b <+ " open"
      }
      b <+
        "><summary>\{if inline { "Write a reply…" } else { "Reply" }}</summary><form class=\"form-stack mr-form\" method=\"post\" action=\"\{base}/reply\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"discussion\" value=\"\{id.to_string()}\"><input type=\"hidden\" name=\"version\" value=\"\{discussion.version.to_string()}\"><label class=\"field\"><span>Reply to discussion #\{id.to_string()}</span><textarea name=\"body\" rows=\"3\" maxlength=\"20000\" required>\{reply_body.unwrap_or("")}</textarea></label>"
      if discussion.resolved {
        b <+
          "<p class=\"muted\">Replying keeps this discussion resolved. Use Reopen discussion to mark it unresolved.</p>"
      }
      if inline {
        b <+
          "<div class=\"inline-editor-actions\"><button type=\"button\" class=\"secondary-button\" data-reply-cancel hidden>Cancel</button><button type=\"submit\">Send reply</button></div>"
      } else {
        b <+ "<button type=\"submit\">Send reply</button>"
      }
      b <+ "</form></details>"
    }
    if conversation is Some(_) && !inline {
      b <+ "</div>"
    }
    if card {
      b <+ "</article>"
    } else {
      b <+ "</div></details>"
    }
  })
}
