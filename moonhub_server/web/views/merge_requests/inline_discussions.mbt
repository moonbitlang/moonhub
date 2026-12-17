///|
fn render_inline_composer(
  user : @domain.CurrentUser,
  base : String,
  csrf : String,
  version : String,
  commit : String,
  form : Map[String, String],
  error : String?,
) -> @moonback.Html {
  Html(b => {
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
      "<form class=\"form-stack mr-form\" data-inline-form method=\"post\" action=\"\{base}/inline-comment?tab=changes&amp;version=\{version}&amp;commit=\{commit}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"version\" value=\"\{version}\"><input type=\"hidden\" name=\"commit\" value=\"\{commit}\"><input type=\"hidden\" name=\"document_id\" value=\"\{form.get("document_id").unwrap_or("")}\"><input type=\"hidden\" name=\"file_id\" value=\"\{form.get("file_id").unwrap_or("")}\"><input type=\"hidden\" name=\"hunk_id\" value=\"\{form.get("hunk_id").unwrap_or("")}\"><input type=\"hidden\" name=\"diff_page\" value=\"\{form.get("diff_page").unwrap_or("")}\"><input type=\"hidden\" name=\"context_lines\" value=\"\{form.get("context_lines").unwrap_or(@diff_protocol.context_lines.to_string())}\"><input type=\"hidden\" name=\"mode\" value=\"\{form.get("mode").unwrap_or("")}\"><input type=\"hidden\" name=\"ignore_comments\" value=\"\{form.get("ignore_comments").unwrap_or("")}\"><input type=\"hidden\" name=\"ignore_tests\" value=\"\{form.get("ignore_tests").unwrap_or("")}\"><input type=\"hidden\" name=\"path\" value=\"\{form.get("path").unwrap_or("")}\"><input type=\"hidden\" name=\"side\" value=\"\{form.get("side").unwrap_or("new")}\"><input type=\"hidden\" name=\"start_line\" value=\"\{form.get("start_line").unwrap_or("")}\"><input type=\"hidden\" name=\"end_line\" value=\"\{form.get("end_line").unwrap_or("")}\"><label class=\"field\"><span>Comment</span><textarea placeholder=\"Leave a comment\" name=\"body\" required maxlength=\"20000\" rows=\"4\">\{form.get("body").unwrap_or("")}</textarea></label><div class=\"inline-editor-actions\"><button type=\"button\" class=\"text-button\" data-inline-discard hidden>Discard draft</button><button type=\"button\" class=\"secondary-button\" data-inline-cancel hidden>Cancel</button><button type=\"submit\">Comment</button></div></form></div>"
  })
}
