///|
fn render_inline_composer(
  user : @domain.CurrentUser,
  base : String,
  csrf : String,
  range : ReviewRange?,
  commit : String,
  form : Map[String, String],
  error : String?,
) -> @moonback.Html {
  let action = "\{base}/inline-comment?tab=changes\{range.map(r => r.query()).unwrap_or("")}&commit=\{@web_context.url_escape_path(commit)}"
  let coordinates : @moonback.Html = Html(b => {
    b <+ "<input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\">"
    if range is Some(range) {
      b <+ "\{range.fields()}"
    }
    b <+ "<input type=\"hidden\" name=\"commit\" value=\"\{commit}\">"
  })
  let native_recovery = form.get("native_location") == Some("1") &&
    (try (@web_context.diff_selection(form) is None) catch {
      _ => false
    })
  Html(b => {
    if range is Some(_) && (error is None || native_recovery) {
      if error is Some(message) {
        b <+
          "<details class=\"inline-composer\" open><summary>Comment on a line range</summary>\{@web_ui.form_error(message)}"
      } else {
        b <+
          "<noscript><details class=\"inline-composer\"><summary>Comment on a line range</summary>"
      }
      b <+
        "<form class=\"form-stack mr-form\" data-no-draft method=\"post\" action=\"\{action}\">\{coordinates}<input type=\"hidden\" name=\"native_location\" value=\"1\">"
      b <+
        "<label class=\"field\">File path<input name=\"path\" required value=\"\{form.get("path").unwrap_or("")}\"></label>"
      b <+
        "<label class=\"field\">Side<select name=\"side\"><option value=\"new\">New</option><option value=\"old\""
      if form.get("side") == Some("old") {
        b <+ " selected"
      }
      b <+ ">Old</option></select></label>"
      b <+
        "<label class=\"field\">Start line<input type=\"number\" name=\"start_line\" min=\"1\" required value=\"\{form.get("start_line").unwrap_or("")}\"></label>"
      b <+
        "<label class=\"field\">End line<input type=\"number\" name=\"end_line\" min=\"1\" required value=\"\{form.get("end_line").unwrap_or("")}\"></label>"
      b <+
        "<label class=\"field\">Comment<textarea name=\"body\" rows=\"4\" required maxlength=\"20000\">\{form.get("body").unwrap_or("")}</textarea></label>"
      b <+
        "<div class=\"inline-editor-actions\"><button type=\"submit\" name=\"submit_mode\" value=\"pending\" class=\"secondary-button\">Add to review</button><button type=\"submit\">Comment</button></div></form></details>"
      if error is Some(_) {
        return
      }
      b <+ "</noscript>"
    }
    b <+
      "<div id=\"inline-composer\" data-avatar=\"\{user.display_name.iter().next().map(ch => ch.to_string().to_upper()).unwrap_or("?")}\" class=\"inline-composer inline-review-editor\""
    if error is None {
      b <+ " hidden"
    } else {
      b <+ " data-inline-recovery"
    }
    b <+ ">"
    if error is Some(message) {
      b <+ "<p class=\"flash-error\" role=\"alert\">\{message}</p>"
    }
    if error is Some(_) {
      b <+
        "<p class=\"inline-recovery-location\">Saved location: \{form.get("path").unwrap_or("")} · \{form.get("side").unwrap_or("new")} lines \{form.get("start_line").unwrap_or("")}–\{form.get("end_line").unwrap_or("")}. Your comment is preserved below.</p>"
    }
    b <+
      "<form class=\"form-stack mr-form\" data-inline-form method=\"post\" action=\"\{action}\">\{coordinates}<input type=\"hidden\" name=\"document_id\" value=\"\{form.get("document_id").unwrap_or("")}\"><input type=\"hidden\" name=\"file_id\" value=\"\{form.get("file_id").unwrap_or("")}\"><input type=\"hidden\" name=\"hunk_id\" value=\"\{form.get("hunk_id").unwrap_or("")}\"><input type=\"hidden\" name=\"diff_page\" value=\"\{form.get("diff_page").unwrap_or("")}\"><input type=\"hidden\" name=\"context_lines\" value=\"\{form.get("context_lines").unwrap_or(@diff_protocol.context_lines.to_string())}\"><input type=\"hidden\" name=\"mode\" value=\"\{form.get("mode").unwrap_or("")}\"><input type=\"hidden\" name=\"ignore_comments\" value=\"\{form.get("ignore_comments").unwrap_or("")}\"><input type=\"hidden\" name=\"ignore_tests\" value=\"\{form.get("ignore_tests").unwrap_or("")}\"><input type=\"hidden\" name=\"ignore_whitespace\" value=\"\{form.get("ignore_whitespace").unwrap_or("")}\"><input type=\"hidden\" name=\"path\" value=\"\{form.get("path").unwrap_or("")}\"><input type=\"hidden\" name=\"side\" value=\"\{form.get("side").unwrap_or("new")}\"><input type=\"hidden\" name=\"start_line\" value=\"\{form.get("start_line").unwrap_or("")}\"><input type=\"hidden\" name=\"end_line\" value=\"\{form.get("end_line").unwrap_or("")}\"><label class=\"field\"><span>Comment</span><textarea placeholder=\"Leave a comment\" name=\"body\" required maxlength=\"20000\" rows=\"4\">\{form.get("body").unwrap_or("")}</textarea></label><div class=\"inline-editor-actions\"><button type=\"button\" class=\"text-button\" data-inline-discard hidden>Discard draft</button><button type=\"button\" class=\"secondary-button\" data-inline-cancel hidden>Cancel</button><button type=\"submit\" name=\"submit_mode\" value=\"pending\" class=\"secondary-button\">Add to review</button><button type=\"submit\">Comment</button></div></form></div>"
  })
}

///|
fn pending_anchor_label(anchor : @gitops.DiffAnchor) -> String {
  let path = if anchor.side == "old" && !anchor.old_path.is_empty() {
    anchor.old_path
  } else if !anchor.new_path.is_empty() {
    anchor.new_path
  } else {
    anchor.old_path
  }
  let lines = if anchor.start_line == anchor.end_line {
    "line \{anchor.start_line.to_string()}"
  } else {
    "lines \{anchor.start_line.to_string()}–\{anchor.end_line.to_string()}"
  }
  "\{path} · \{anchor.side} \{lines}"
}

///|
fn pending_saved_diff_url(
  base : String,
  target : String,
  anchor : @gitops.DiffAnchor,
) -> String {
  let commit_part = if anchor.commit_sha.is_empty() {
    ""
  } else {
    "&commit=" + @web_context.url_escape_path(anchor.commit_sha)
  }
  "\{base}?tab=changes&base_sha=\{@web_context.url_escape_path(anchor.base_sha)}&head_sha=\{@web_context.url_escape_path(anchor.head_sha)}&target=\{@web_context.url_escape_path(target)}\{commit_part}"
}

///|
fn render_pending_comment_location(
  base : String,
  target : String,
  item : @collaboration.PendingMergeComment,
) -> @moonback.Html {
  let saved_sha = if item.anchor.commit_sha.is_empty() {
    item.anchor.head_sha
  } else {
    item.anchor.commit_sha
  }
  let saved_url = pending_saved_diff_url(base, target, item.anchor)
  Html(b => {
    match item.position {
      Current => b <+ "<code>\{pending_anchor_label(item.anchor)}</code>"
      Checking => {
        b <+
          "<code>\{pending_anchor_label(item.anchor)}</code> <span class=\"discussion-badge\" data-pending-position=\"checking\">Checking position</span>"
        b <+
          "<p class=\"muted pending-position-meta\">Saved on <code title=\"\{saved_sha}\">\{short_sha(saved_sha)}</code> · <a href=\"\{saved_url}\">View saved diff</a></p>"
        if !item.anchor.context.is_empty() {
          b <+ "<pre class=\"anchor-context\">\{item.anchor.context}</pre>"
        }
      }
      Moved(mapped) => {
        b <+
          "<code>\{pending_anchor_label(mapped)}</code> <span class=\"badge\" data-pending-position=\"moved\">Moved from \{pending_anchor_label(item.anchor)}</span>"
        b <+
          "<p class=\"muted pending-position-meta\">Saved on <code title=\"\{saved_sha}\">\{short_sha(saved_sha)}</code> · <a href=\"\{saved_url}\">View saved diff</a></p>"
        if !item.anchor.context.is_empty() {
          b <+ "<pre class=\"anchor-context\">\{item.anchor.context}</pre>"
        }
      }
      Outdated => {
        b <+
          "<code>\{pending_anchor_label(item.anchor)}</code> <span class=\"discussion-badge\" data-pending-position=\"outdated\">Outdated</span>"
        b <+
          "<p class=\"muted pending-position-meta\">Original line changed since <code title=\"\{saved_sha}\">\{short_sha(saved_sha)}</code> · <a href=\"\{saved_url}\">View saved diff</a></p>"
        if !item.anchor.context.is_empty() {
          b <+ "<pre class=\"anchor-context\">\{item.anchor.context}</pre>"
        }
      }
    }
  })
}

///|
fn render_pending_review_panel(
  repo : @domain.RepoId,
  base : String,
  target : String,
  csrf : String,
  pending : Array[@collaboration.PendingMergeComment],
  view_query : String,
) -> @moonback.Html {
  Html(b => {
    if pending.is_empty() {
      return
    }
    let count = pending.length()
    let noun = if count == 1 { "comment" } else { "comments" }
    b <+
      "<section class=\"pending-review-panel\" id=\"pending-review\" aria-label=\"Pending review comments\"><header class=\"pending-review-header\"><div><strong>Pending review</strong> <span class=\"badge badge-pending\">\{count.to_string()} pending \{noun}</span><p class=\"muted\">Only visible to you until you submit your review.</p></div><div class=\"pending-review-actions\"><form method=\"post\" action=\"\{base}/discard-pending-review?\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><button type=\"submit\" class=\"text-button\">Discard all</button></form><button type=\"button\" data-review-open>Finish review (\{count.to_string()})</button></div></header><div class=\"pending-review-list\">"
    for item in pending {
      let id_str = item.id.to_string()
      b <+
        "<article class=\"pending-comment-card\" id=\"pending-comment-\{id_str}\" data-pending-comment-id=\"\{id_str}\"><header class=\"pending-comment-header\"><span class=\"badge badge-pending\">Pending</span>\{render_pending_comment_location(base, target, item)}</header><div class=\"markdown-body\">\{@web_ui.markdown(item.body, repo=Some(repo))}</div><div class=\"pending-comment-controls\"><details class=\"pending-comment-edit\"><summary>Edit</summary><form class=\"form-stack mr-form\" data-no-draft method=\"post\" action=\"\{base}/edit-pending-comment?\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"pending_comment\" value=\"\{id_str}\"><label class=\"field\"><span>Pending comment</span><textarea name=\"body\" rows=\"3\" required maxlength=\"20000\">\{item.body}</textarea></label><div class=\"inline-editor-actions\"><button type=\"submit\">Save</button></div></form></details><form method=\"post\" action=\"\{base}/discard-pending-comment?\{view_query}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"pending_comment\" value=\"\{id_str}\"><button type=\"submit\" class=\"text-button\">Discard</button></form></div></article>"
    }
    b <+ "</div></section>"
  })
}
