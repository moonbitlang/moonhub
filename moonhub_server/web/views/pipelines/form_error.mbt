///|
priv enum FormFailure {
  Invalid(String)
  Stale(String)
}

///|
async fn respond_form_error(
  req : @moonback.Request,
  res : @moonback.Responder,
  csrf_scope : String,
  failure : FormFailure,
  render : async (String, String, Bool) -> @moonback.Html,
) -> Unit {
  let (status, message, reload) = match failure {
    Invalid(message) => (400, message, false)
    Stale(message) => (409, message, true)
  }
  let csrf = @web_context.request_form_token(req, csrf_scope)
  res.send_html(
    render(csrf, message, reload),
    status~,
    headers=@web_context.private_page_headers(),
  )
}
