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
  outdated : Bool,
  author_id~ : @domain.UserId,
  presentation~ : DiscussionPresentation = Standard,
  editing_comment~ : Int64? = None,
  edit_comment_body~ : String? = None,
  edit_comment_error~ : String? = None,
) -> @moonback.Html {
  let inline = presentation is Inline
  let view_query = conversation.map(query => "?\{query}").unwrap_or("")
  let permalink = conversation.map(query => query + "&").unwrap_or("")
  let is_editing = editing_comment == Some(item.id) &&
    contributor &&
    item.actor_id == Some(user.id) &&
    item.kind == "comment"
  let actions = @moonback.Html(b => {
    b <+
      "<a href=\"\{base}?\{permalink}discussion=\{discussion.to_string()}&amp;comment=\{item.id.to_string()}#comment-\{item.id.to_string()}\">Link to comment</a>"
    if contributor && item.actor_id == Some(user.id) && item.kind == "comment" {
      b <+
        "<a href=\"\{base}?\{permalink}discussion=\{discussion.to_string()}&amp;edit_comment=\{item.id.to_string()}#comment-\{item.id.to_string()}\">Edit comment</a>"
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
    b <+
      "<span class=\"avatar\" aria-hidden=\"true\">\{item.actor.iter().next().map(ch => ch.to_string().to_upper()).unwrap_or("?")}</span>"
    b <+
      "<strong>\{item.actor}</strong>\{@web_ui.timestamp(item.created_at, relative=inline || conversation is Some(_))}"
    if item.actor_id == Some(author_id) {
      b <+ "<span class=\"discussion-badge\">Author</span>"
    }
    b <+
      "<details class=\"row-menu inline-comment-menu\" data-dismissable><summary class=\"icon-button\" aria-label=\"Comment actions\" title=\"Comment actions\"><span class=\"ui-icon\" data-icon=\"ellipsis\" aria-hidden=\"true\"></span></summary><div class=\"row-menu-panel\">\{actions}</div></details>"
    b <+ "</div>"
    if item.kind == "comment_deleted" {
      b <+ "<p class=\"muted\">Comment deleted.</p>"
    } else if is_editing {
      if edit_comment_error is Some(message) {
        b <+ "\{@web_ui.form_error(message)}"
      }
      b <+
        "<form class=\"form-stack mr-form\" data-no-draft method=\"post\" action=\"\{base}/edit-comment\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"comment\" value=\"\{item.id.to_string()}\"><input type=\"hidden\" name=\"discussion\" value=\"\{discussion.to_string()}\"><input type=\"hidden\" name=\"version\" value=\"\{item.version.to_string()}\"><label class=\"field\"><span>Edit comment</span><textarea aria-label=\"Edit comment\" name=\"body\" rows=\"4\" maxlength=\"20000\" required>\{edit_comment_body.unwrap_or(item.body)}</textarea></label><div class=\"mr-actions\"><button type=\"submit\">Save changes</button><a href=\"\{base}?\{permalink}discussion=\{discussion.to_string()}#comment-\{item.id.to_string()}\">Cancel</a></div></form>"
    } else {
      if item.kind != "comment" && is_review_event(item.kind) {
        b <+
          "<p class=\"muted\">\{merge_event_label(item.kind)}\{if conversation is Some(_) && outdated { " · Outdated" } else { "" }}</p>"
      }
      if !item.body.trim().is_empty() {
        b <+
          "<div class=\"mr-comment markdown-body\">\{@web_ui.markdown(item.body, repo=Some(repo))}</div>"
      }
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
  lazy_loaded~ : Bool = false,
  reply_body~ : String? = None,
  conversation~ : String? = None,
  outdated~ : Bool = false,
  author_id~ : @domain.UserId,
  presentation~ : DiscussionPresentation = Standard,
  editing_comment~ : Int64? = None,
  edit_comment_body~ : String? = None,
  edit_comment_error~ : String? = None,
) -> @moonback.Html {
  let inline = presentation is Inline
  let view_query = conversation.map(query => "?\{query}").unwrap_or("")
  let permalink = conversation.map(query => query + "&").unwrap_or("")
  let card = conversation is Some(_) && discussion.anchor is None
  let id = discussion.id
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
      if !discussion.resolved || (selected && !lazy_loaded) {
        b <+ " open"
      }
      b <+ "><summary>"
      if discussion.anchor is Some(anchor) {
        let side = if anchor.side == "old" { "L" } else { "R" }
        if !inline {
          let path = if anchor.side == "old" {
            anchor.old_path
          } else {
            anchor.new_path
          }
          b <+ "<strong>\{path}</strong>"
        }
        if anchor.start_line == anchor.end_line {
          b <+
            "<span>Comment on line \{side}\{anchor.start_line.to_string()}</span>"
        } else {
          b <+
            "<span>Comment on lines \{side}\{anchor.start_line.to_string()}–\{side}\{anchor.end_line.to_string()}</span>"
        }
        if !inline && discussion.remapping {
          b <+
            "<span class=\"discussion-badge\">Updating comment positions</span> <a href=\"\{base}?tab=discussion&amp;discussion=\{id.to_string()}\">Refresh</a>"
        } else if !inline && outdated {
          b <+ "<span class=\"discussion-badge\">Outdated</span>"
        }
      } else {
        b <+ "Discussion by \{discussion.root.actor}"
      }
      if discussion.resolved {
        b <+
          "<span class=\"discussion-badge discussion-state\" data-resolved=\"true\">Resolved</span>"
      }
      b <+ "</summary><div class=\"discussion-content\">"
    }
    if discussion.anchor is Some(anchor) {
      let path = if anchor.side == "old" {
        anchor.old_path
      } else {
        anchor.new_path
      }
      b <+
        "<p class=\"discussion-anchor\"><a href=\"\{base}?tab=changes&amp;commit=\{anchor.commit_sha}&amp;discussion=\{id.to_string()}&amp;code=\{id.to_string()}&amp;mode=line&amp;ignore_comments=false&amp;ignore_tests=false#diff-code\">\{if inline { path } else { "View in Files changed" }}</a> · \{if anchor.commit_sha.is_empty() { "All changes" } else { "Commit " + anchor.commit_sha[:12].to_owned() }}</p><pre class=\"anchor-context\">\{anchor.context}</pre>"
    }
    if !discussion.state_actor.is_empty() {
      b <+
        "<p class=\"muted\">\{if discussion.resolved { "Resolved" } else { "Reopened" }} by \{discussion.state_actor} · \{@web_ui.timestamp(discussion.state_changed_at, relative=true)}</p>"
    }
    b <+
      "\{render_discussion_comment(repo, base, csrf, user, discussion.root, id, contributor, manager, conversation, outdated, author_id~, presentation~, editing_comment~, edit_comment_body~, edit_comment_error~)}"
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
        "<li>\{render_discussion_comment(repo, base, csrf, user, reply, id, contributor, manager, conversation, outdated, author_id~, presentation~, editing_comment~, edit_comment_body~, edit_comment_error~)}</li>"
    }
    b <+ "</ol>"
    if selected && discussion.reply_count > page * 50L {
      b <+
        "<button type=\"button\" class=\"secondary-button\" data-replies-more data-discussion=\"\{id.to_string()}\" data-after=\"\{discussion.replies.last().map(reply => reply.id.to_string()).unwrap_or("0")}\">Load more replies</button>"
    }
    let controls = @moonback.Html(b => {
      if discussion.can_resolve {
        let action = if discussion.resolved {
          "reopen-discussion"
        } else {
          "resolve-discussion"
        }
        b <+
          "<form method=\"post\" action=\"\{base}/\{action}\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"discussion\" value=\"\{id.to_string()}\"><input type=\"hidden\" name=\"state_version\" value=\"\{discussion.state_version.to_string()}\"><button class=\"secondary-button\" type=\"submit\">\{if discussion.resolved { "Reopen" } else { "Resolve" }} \{if inline { "comment" } else { "discussion" }}</button></form>"
      }
    })
    if !inline {
      b <+ "<div class=\"mr-actions discussion-controls\">\{controls}"
    }
    if contributor {
      b <+ "<details class=\"discussion-reply\""
      if reply_body is Some(_) {
        b <+ " open"
      }
      b <+
        "><summary>\{if inline { "Write a reply…" } else { "Reply" }}</summary><form class=\"form-stack mr-form\" method=\"post\" action=\"\{base}/reply\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"discussion\" value=\"\{id.to_string()}\"><label class=\"field\"><span>Reply to discussion #\{id.to_string()}</span><textarea name=\"body\" rows=\"3\" maxlength=\"20000\" required>\{reply_body.unwrap_or("")}</textarea></label>"
      if discussion.resolved {
        b <+
          "<p class=\"muted\">Replying keeps this discussion resolved. Use Reopen \{if inline { "comment" } else { "discussion" }} to mark it unresolved.</p>"
      }
      if inline {
        b <+
          "<div class=\"inline-editor-actions\"><button type=\"button\" class=\"secondary-button\" data-reply-cancel hidden>Cancel</button><button type=\"submit\">Send reply</button></div>"
      } else {
        b <+ "<button type=\"submit\">Send reply</button>"
      }
      b <+ "</form></details>"
    }
    if inline {
      b <+ "<div class=\"mr-actions discussion-controls\">\{controls}</div>"
    } else {
      b <+ "</div>"
    }
    if card {
      b <+ "</article>"
    } else {
      b <+ "</div></details>"
    }
  })
}
