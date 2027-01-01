///|
extenum @moonback.TypedBox += {
  DiffExecutorDependency(@gitops.DiffExecutor)
  DiffEnabled(Bool)
}

///|
pub let diff_executor_key : @moonback.TypedKey[@gitops.DiffExecutor] = TypedKey(
  name="moonhub.diff_executor",
  box=value => DiffExecutorDependency(value),
  unbox=value => {
    match value {
      DiffExecutorDependency(executor) => Some(executor)
      _ => None
    }
  },
)

///|
pub let diff_enabled_key : @moonback.TypedKey[Bool] = TypedKey(
  name="moonhub.diff_enabled",
  box=value => DiffEnabled(value),
  unbox=value => {
    match value {
      DiffEnabled(enabled) => Some(enabled)
      _ => None
    }
  },
)

///|
pub fn structured_diff_options(
  req : @moonback.Request,
) -> @diff_protocol.Options raise {
  @gitops.diff_options(
    mode=req.query().get("mode").unwrap_or("lexical"),
    ignore_comments=req.query().get("ignore_comments").unwrap_or("true"),
    ignore_tests=req.query().get("ignore_tests").unwrap_or("true"),
    ignore_whitespace=req.query().get("ignore_whitespace").unwrap_or("false"),
    context_lines=diff_context_lines(req.query().get("context_lines")),
  )
}

///|
pub fn diff_page(req : @moonback.Request) -> Int32 raise {
  let page = @string.parse_int(req.query().get("page").unwrap_or("1")) catch {
    _ => raise @domain.BadRequest(message="invalid diff page")
  }
  guard page > 0 && page <= 100000 else {
    raise @domain.BadRequest(message="invalid diff page")
  }
  page
}

///|
pub fn diff_selection(
  form : Map[String, String],
) -> @gitops.DiffSelection? raise {
  // The shared inline editor also posts ordinary Git ranges. Its unfilled
  // MoonDiff fields carry no identity until a structured line is selected.
  if [
      "document_id", "file_id", "hunk_id", "diff_page", "mode", "ignore_comments",
      "ignore_tests",
    ].all(key => form.get(key) == Some("")) &&
    optional_form_value(form, "ignore_whitespace").unwrap_or("false") == "false" &&
    optional_form_value(form, "context_lines").unwrap_or(
      @diff_protocol.context_lines.to_string(),
    ) ==
    @diff_protocol.context_lines.to_string() {
    return None
  }
  let page = form
    .get("diff_page")
    .map(value => {
      @string.parse_int64(value) catch {
        _ => raise @domain.BadRequest(message="invalid diff page")
      }
    })
  @gitops.diff_selection(
    form.get("document_id"),
    form.get("file_id"),
    form.get("hunk_id"),
    page,
    mode=form.get("mode"),
    ignore_comments=form.get("ignore_comments"),
    ignore_tests=form.get("ignore_tests"),
    ignore_whitespace=optional_form_value(form, "ignore_whitespace"),
    context_lines=form
      .get("context_lines")
      .map(value => diff_context_lines(Some(value)).to_int64()),
  )
}

///|
fn diff_context_lines(value : String?) -> Int32 raise {
  let count = @string.parse_int(
    value.unwrap_or(@diff_protocol.context_lines.to_string()),
  ) catch {
    _ => raise @domain.BadRequest(message="invalid context lines")
  }
  guard count >= 0 && count <= @diff_protocol.line_limit else {
    raise @domain.BadRequest(message="invalid context lines")
  }
  count
}
