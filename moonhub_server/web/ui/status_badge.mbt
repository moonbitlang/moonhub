///|
#derive(Eq, Hash)
pub(all) enum StatusTone {
  Passed
  Pending
  Failed
  Accent
  Neutral
}

///|
pub fn status_badge(
  state : String,
  label : String,
  tone : StatusTone,
  extra_class~ : String = "",
  icon? : String,
) -> @moonback.Html {
  let tone_name = match tone {
    Passed => "passed"
    Pending => "pending"
    Failed => "failed"
    Accent => "accent"
    Neutral => "neutral"
  }
  let classes = if extra_class.is_empty() {
    "status-badge"
  } else {
    "status-badge " + extra_class
  }
  Html(b => {
    b <+
      "<span class=\"\{classes}\" data-state=\"\{state}\" data-tone=\"\{tone_name}\">"
    if icon is Some(name) {
      b <+
        "<span class=\"ui-icon\" data-icon=\"\{name}\" aria-hidden=\"true\"></span>"
    }
    b <+ "\{label}</span>"
  })
}
