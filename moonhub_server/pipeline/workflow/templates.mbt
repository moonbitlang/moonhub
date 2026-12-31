///|
fn runtime_template(value : String) -> Bool {
  value.contains("${{") &&
  (try {
    ignore(env_segments(value, "template"))
    value.contains("github.event_path")
  } catch {
    _ => true
  })
}

///|
// Find the closing `}}` delimiter outside single-quoted string literals.
fn split_expression_delimiter(code : StringView) -> (String, String)? {
  let chars = code.to_owned().to_array()
  let mut quoted = false
  let mut i = 0
  while i + 1 < chars.length() {
    if chars[i] == '\'' {
      if quoted && chars[i + 1] == '\'' {
        i += 2
        continue
      }
      quoted = !quoted
    }
    if !quoted && chars[i] == '}' && chars[i + 1] == '}' {
      return Some(
        (
          String::from_array(chars[:i].to_owned()),
          String::from_array(chars[i + 2:].to_owned()),
        ),
      )
    }
    i += 1
  }
  None
}

///|
fn validate_template(
  value : String,
  ctx : String,
) -> Unit raise InvalidWorkflow {
  guard !value.contains("\u{0000}") &&
    @utf8.encode(value).length() <= max_source_bytes else {
    raise InvalidWorkflow("\{ctx}: invalid or oversized template")
  }
  // Secrets have a separate execution-time channel. Never silently interpret
  // unknown/mixed secret references as empty expression context fields.
  let mut rest = value
  while rest.split_once("${{") is Some((_, expression)) {
    guard split_expression_delimiter(expression) is Some((code, after)) else {
      raise InvalidWorkflow("\{ctx}: unterminated expression")
    }
    guard !code.trim().is_empty() else {
      raise InvalidWorkflow("\{ctx}: empty expression")
    }
    let chars = (code + " ").to_array()
    let mut quoted = false
    let mut token = StringBuilder()
    let mut i = 0
    while i < chars.length() {
      let ch = chars[i]
      if ch == '\'' {
        if quoted && i + 1 < chars.length() && chars[i + 1] == '\'' {
          i += 2
          continue
        }
        quoted = !quoted
      }
      if !quoted &&
        (ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '_') {
        token.write_char(ch)
      } else {
        guard token.to_string().to_lower() != "secrets" else {
          raise InvalidWorkflow(
            "\{ctx}: secret expressions require an entire env or with value",
          )
        }
        token = StringBuilder()
      }
      i += 1
    }
    rest = after
  }
}

///|
fn template_string(
  value : @yaml.Yaml?,
  ctx : String,
) -> String? raise InvalidWorkflow {
  match value {
    None => None
    Some(String(text)) => {
      validate_template(text, ctx)
      Some(text)
    }
    _ => raise InvalidWorkflow("\{ctx} must be a string")
  }
}
