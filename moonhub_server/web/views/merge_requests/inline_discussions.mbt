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
      b <+ "<button type=\"submit\">Comment</button></form></details>"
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
      "<form class=\"form-stack mr-form\" data-inline-form method=\"post\" action=\"\{action}\">\{coordinates}<input type=\"hidden\" name=\"document_id\" value=\"\{form.get("document_id").unwrap_or("")}\"><input type=\"hidden\" name=\"file_id\" value=\"\{form.get("file_id").unwrap_or("")}\"><input type=\"hidden\" name=\"hunk_id\" value=\"\{form.get("hunk_id").unwrap_or("")}\"><input type=\"hidden\" name=\"diff_page\" value=\"\{form.get("diff_page").unwrap_or("")}\"><input type=\"hidden\" name=\"context_lines\" value=\"\{form.get("context_lines").unwrap_or(@diff_protocol.context_lines.to_string())}\"><input type=\"hidden\" name=\"mode\" value=\"\{form.get("mode").unwrap_or("")}\"><input type=\"hidden\" name=\"ignore_comments\" value=\"\{form.get("ignore_comments").unwrap_or("")}\"><input type=\"hidden\" name=\"ignore_tests\" value=\"\{form.get("ignore_tests").unwrap_or("")}\"><input type=\"hidden\" name=\"ignore_whitespace\" value=\"\{form.get("ignore_whitespace").unwrap_or("")}\"><input type=\"hidden\" name=\"path\" value=\"\{form.get("path").unwrap_or("")}\"><input type=\"hidden\" name=\"side\" value=\"\{form.get("side").unwrap_or("new")}\"><input type=\"hidden\" name=\"start_line\" value=\"\{form.get("start_line").unwrap_or("")}\"><input type=\"hidden\" name=\"end_line\" value=\"\{form.get("end_line").unwrap_or("")}\"><label class=\"field\"><span>Comment</span><textarea placeholder=\"Leave a comment\" name=\"body\" required maxlength=\"20000\" rows=\"4\">\{form.get("body").unwrap_or("")}</textarea></label><div class=\"inline-editor-actions\"><button type=\"button\" class=\"text-button\" data-inline-discard hidden>Discard draft</button><button type=\"button\" class=\"secondary-button\" data-inline-cancel hidden>Cancel</button><button type=\"submit\">Comment</button></div></form></div>"
  })
}
