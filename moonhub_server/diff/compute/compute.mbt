///|
priv struct PreparedSource {
  lines : Array[String]
  count : Int32
  eol : String
}

///|
// Only line mode needs owned strings. Syntax mode can still fall back to a
// Whole document, so keep its original line count and line endings too.
fn prepare_source(source : String?, syntax : Bool) -> PreparedSource? {
  guard source is Some(text) else {
    return Some({ lines: [], count: 0, eol: "absent", })
  }
  // Each UTF-16 code unit requires at most three UTF-8 bytes.
  if text.length() > @protocol.source_limit ||
    (
      text.length() > @protocol.source_limit / 3 &&
      @utf8.encode(text).length() > @protocol.source_limit
    ) {
    return None
  }
  let lines = []
  let mut count = 0
  let mut start = 0
  let mut crlf = false
  let mut lf = false
  for i in 0..<text.length() {
    if text[i] != 10 {
      continue
    }
    count += 1
    if count > @protocol.line_limit {
      return None
    }
    if i > 0 && text[i - 1] == 13 {
      crlf = true
    } else {
      lf = true
    }
    if !syntax {
      lines.push(text[start:i].to_owned())
    }
    start = i + 1
  }
  if start < text.length() {
    count += 1
    if count > @protocol.line_limit {
      return None
    }
    if !syntax {
      lines.push(text[start:].to_owned())
    }
  }
  let eol = if crlf && lf {
    "mixed"
  } else if crlf {
    "crlf"
  } else if lf {
    "lf"
  } else {
    "none"
  }
  Some({ lines, count, eol, })
}

///|
fn line(value : @model.DiffLine) -> @protocol.Line {
  {
    number: value.index + 1,
    segments: value.segments.map(s => @protocol.Segment::{
      kind: match s.kind {
        Unchanged => "unchanged"
        Changed => "changed"
        Ignored => "ignored"
      },
      text: s.text,
    }),
    intraline: value.intraline is Computed,
  }
}

///|
fn original_line(index : Int32, text : String, kind : String) -> @protocol.Line {
  { number: index + 1, segments: [{ kind, text, }], intraline: false, }
}

///|
fn strip_ascii_whitespace(line : String) -> String {
  let out = StringBuilder()
  for ch in line {
    if ch != ' ' && ch != '\t' && ch != '\r' {
      out.write_char(ch)
    }
  }
  out.to_string()
}

///|
fn section(
  id : String,
  kind : String,
  old : @model.LineRange?,
  new : @model.LineRange?,
  old_context : String?,
  new_context : String?,
  fragment : @model.DiffFragment,
  original_lines~ : (Array[String], Array[String])? = None,
) -> @protocol.Section {
  let document = fragment.document.rebase(
    old.map(r => r.start).unwrap_or(0),
    new.map(r => r.start).unwrap_or(0),
  )
  let hunks : Array[@protocol.Hunk] = []
  for i, hunk in document.hunks {
    let rows : Array[@protocol.Row] = []
    for block in hunk.blocks {
      match block {
        ContextBlock(context) =>
          for c in context {
            match original_lines {
              Some((orig_old, orig_new)) => {
                let old_text = orig_old.get(c.old_index).unwrap_or(c.text)
                let new_text = orig_new.get(c.new_index).unwrap_or(c.text)
                rows.push({
                  kind: "context",
                  old: Some(original_line(c.old_index, old_text, "unchanged")),
                  new: Some(original_line(c.new_index, new_text, "unchanged")),
                })
              }
              None => {
                let segments : Array[@protocol.Segment] = [
                  { kind: "unchanged", text: c.text, },
                ]
                rows.push({
                  kind: "context",
                  old: Some({
                    number: c.old_index + 1,
                    segments,
                    intraline: false,
                  }),
                  new: Some({
                    number: c.new_index + 1,
                    segments,
                    intraline: false,
                  }),
                })
              }
            }
          }
        ChangeBlock(changes) | IgnoredBlock(changes) =>
          for row in changes {
            let (left, right) = match (row, original_lines) {
              (Paired(a, b), Some((orig_old, orig_new))) =>
                (
                  Some(
                    original_line(
                      a.index,
                      orig_old.get(a.index).unwrap_or(""),
                      "changed",
                    ),
                  ),
                  Some(
                    original_line(
                      b.index,
                      orig_new.get(b.index).unwrap_or(""),
                      "changed",
                    ),
                  ),
                )
              (OldOnly(a), Some((orig_old, _))) =>
                (
                  Some(
                    original_line(
                      a.index,
                      orig_old.get(a.index).unwrap_or(""),
                      "changed",
                    ),
                  ),
                  None,
                )
              (NewOnly(b), Some((_, orig_new))) =>
                (
                  None,
                  Some(
                    original_line(
                      b.index,
                      orig_new.get(b.index).unwrap_or(""),
                      "changed",
                    ),
                  ),
                )
              (Paired(a, b), None) => (Some(line(a)), Some(line(b)))
              (OldOnly(a), None) => (Some(line(a)), None)
              (NewOnly(b), None) => (None, Some(line(b)))
            }
            rows.push({
              kind: if block is IgnoredBlock(_) {
                "ignored"
              } else {
                "change"
              },
              old: left,
              new: right,
            })
          }
      }
    }
    hunks.push({ id: "\{id}:\{i}", rows, })
  }
  {
    id,
    kind,
    old: old.map(r => { start: r.start + 1, length: r.len, }),
    new: new.map(r => { start: r.start + 1, length: r.len, }),
    old_context,
    new_context,
    hunks,
    fallbacks: fragment.fallbacks.map(reason => Repr(reason).to_string()),
  }
}

///|
pub fn compute(request : @protocol.Request) -> @protocol.Response {
  let error = if request.protocol != @protocol.protocol_version {
    Some("unsupported diff protocol")
  } else if request.options.context_lines.unwrap_or(@protocol.context_lines) < 0 ||
    request.options.context_lines.unwrap_or(@protocol.context_lines) >
    @protocol.line_limit {
    Some("invalid context lines")
  } else if !["lexical", "ast", "line"].contains(request.options.mode) {
    Some("unsupported diff mode")
  } else {
    None
  }
  if error is Some(_) {
    return { protocol: @protocol.protocol_version, document: None, error, }
  }
  let old = request.old_source.unwrap_or("")
  let new = request.new_source.unwrap_or("")
  let syntax = request.options.mode != "line" &&
    (request.old_path.has_suffix(".mbt") || request.new_path.has_suffix(".mbt"))
  guard prepare_source(request.old_source, syntax) is Some(left) &&
    prepare_source(request.new_source, syntax) is Some(right) else {
    return {
      protocol: @protocol.protocol_version,
      document: None,
      error: Some("source limit exceeded"),
    }
  }
  let options = if syntax {
    request.options
  } else {
    @protocol.Options::new(
      mode="line",
      ignore_comments=false,
      ignore_tests=false,
      ignore_whitespace=request.options.ignores_whitespace(),
      context_lines=request.options.context_lines.unwrap_or(
        @protocol.context_lines,
      ),
    )
  }
  let ignore_ws_line = !syntax && options.ignores_whitespace()
  let (document, status, ignore_reason) = if syntax {
    let result = @mbtdiff.diff(
      old,
      new,
      old_name=request.old_path,
      new_name=request.new_path,
      options=@mbtdiff.DiffOptions(
        context_lines=options.context_lines.unwrap_or(@protocol.context_lines),
        graph_limit=@protocol.graph_limit,
        ignore_comments=options.ignore_comments,
        ignore_tests=options.ignore_tests,
        mode=if options.mode == "ast" { Ast } else { Lexical },
      ),
    )
    (
      result.document(),
      match result.status() {
        Identical => "identical"
        Changed => "changed"
        Reordered => "reordered"
        NoStructuralChanges => "no_structural_changes"
        IgnoredOnly => "ignored_only"
      },
      result.ignore_reason().map(r => Repr(r).to_string()),
    )
  } else if ignore_ws_line {
    let norm_old = left.lines.map(strip_ascii_whitespace)
    let norm_new = right.lines.map(strip_ascii_whitespace)
    let line_doc = @linediff.line_diff(
      old=norm_old[:],
      new=norm_new[:],
      context=options.context_lines.unwrap_or(@protocol.context_lines),
    )
    let (status, reason) = if old == new {
      ("identical", None)
    } else if line_doc.hunks.is_empty() {
      ("ignored_only", Some("WhitespaceOnly"))
    } else {
      ("changed", None)
    }
    (
      @model.DiffDocument::Whole({ document: line_doc, fallbacks: [], }),
      status,
      reason,
    )
  } else {
    (
      @model.DiffDocument::Whole({
        document: @linediff.line_diff(
          old=left.lines[:],
          new=right.lines[:],
          context=options.context_lines.unwrap_or(@protocol.context_lines),
        ),
        fallbacks: [],
      }),
      if old == new {
        "identical"
      } else {
        "changed"
      },
      None,
    )
  }
  let sections : Array[@protocol.Section] = []
  let mut old_order = []
  let mut new_order = []
  let mut reordered = false
  let kind = match document {
    Whole(fragment) => {
      sections.push(
        section(
          "0",
          "whole",
          Some({ start: 0, len: left.count, }),
          Some({ start: 0, len: right.count, }),
          None,
          None,
          fragment,
          original_lines=if ignore_ws_line {
            Some((left.lines, right.lines))
          } else {
            None
          },
        ),
      )
      "whole"
    }
    TopLevel(top) => {
      old_order = top.old_order.to_owned()
      new_order = top.new_order.to_owned()
      reordered = top.reordered
      for i, value in top.sections {
        sections.push(
          match value {
            Matched(old~, new~, old_context~, new_context~, diff~) =>
              section(
                i.to_string(),
                "matched",
                Some(old),
                Some(new),
                old_context,
                new_context,
                diff,
              )
            Deleted(old~, old_context~, diff~) =>
              section(
                i.to_string(),
                "deleted",
                Some(old),
                None,
                old_context,
                None,
                diff,
              )
            Inserted(new~, new_context~, diff~) =>
              section(
                i.to_string(),
                "inserted",
                None,
                Some(new),
                None,
                new_context,
                diff,
              )
          },
        )
      }
      "top_level"
    }
  }
  {
    protocol: @protocol.protocol_version,
    error: None,
    document: Some({
      protocol: @protocol.protocol_version,
      engine: @protocol.engine_version,
      options,
      status,
      kind,
      ignore_reason,
      reordered,
      old_order,
      new_order,
      old_eol: left.eol,
      new_eol: right.eol,
      old_final_newline: request.old_source.map(s => s.has_suffix("\n")),
      new_final_newline: request.new_source.map(s => s.has_suffix("\n")),
      sections,
    }),
  }
}
