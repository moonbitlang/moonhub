///|
fn calculate(
  old : String?,
  new : String?,
  path~ : String = "a.mbt",
  mode~ : String = "lexical",
  ignore_comments~ : Bool = true,
  ignore_tests~ : Bool = true,
  ignore_whitespace~ : Bool = false,
) -> @protocol.Document {
  let response = @compute.compute({
    protocol: @protocol.protocol_version,
    old_path: path,
    new_path: path,
    old_source: old,
    new_source: new,
    options: @protocol.Options::new(
      mode~,
      ignore_comments~,
      ignore_tests~,
      ignore_whitespace~,
    ),
  })
  response.document.unwrap()
}

///|
test "declaration pairing preserves both orders and original coordinates" {
  let old = "fn a() { 1 }\n\n///|\nfn b() { 2 }\n"
  let new = "fn b() { 3 }\n\n///|\nfn a() { 1 }\n"
  let doc = calculate(Some(old), Some(new))
  assert_true(doc.reordered)
  assert_true(doc.old_order != doc.new_order)
  let b = doc.sections
    .iter()
    .find_first(s => s.new_context.unwrap_or("").contains("fn b"))
    .unwrap()
  assert_eq(b.old.unwrap().start, 3)
  let changed = b.hunks[0].rows
    .iter()
    .find_first(r => r.kind == "change")
    .unwrap()
  assert_eq(changed.old.unwrap().number, 4)
  assert_eq(changed.new.unwrap().number, 1)
}

///|
test "filtering statuses are distinct from empty files and line mode disables filters" {
  let doc = calculate(
    Some("// one\nfn a() { 1 }\n"),
    Some("// two\nfn a() { 1 }\n"),
  )
  assert_eq(doc.status, "ignored_only")
  let test_file = calculate(
    None,
    Some("test { assert_true(true) }\n"),
    path="a_test.mbt",
  )
  assert_eq(test_file.status, "ignored_only")
  let text = calculate(
    None,
    Some("test { assert_true(true) }\n"),
    path="a_test.mbt",
    mode="line",
  )
  assert_eq(text.options.mode, "line")
  assert_true(!text.options.ignore_tests)
  assert_true(text.sections[0].hunks[0].rows[0].old is None)
  assert_eq(text.sections[0].hunks[0].rows[0].new.unwrap().number, 1)
}

///|
test "interface files use lines and newline changes remain metadata" {
  let doc = calculate(Some("α\r\n"), Some("α"), path="pkg.generated.mbti")
  assert_eq(doc.options.mode, "line")
  assert_eq(doc.old_eol, "crlf")
  assert_eq(doc.new_eol, "none")
  assert_true(doc.old_final_newline == Some(true))
  assert_true(doc.new_final_newline == Some(false))
  let ending = calculate(Some("same\n"), Some("same"), path="text")
  assert_eq(ending.status, "changed")
  assert_true(ending.sections[0].hunks.is_empty())
}

///|
test "syntax errors carry fallback and protocol/source limits are checked" {
  let doc = calculate(Some("fn a() { 1 }\n"), Some("fn a(\n"))
  assert_true(doc.sections.iter().any(s => !s.fallbacks.is_empty()))
  let response = @compute.compute({
    protocol: "wrong",
    old_path: "",
    new_path: "",
    old_source: None,
    new_source: None,
    options: @protocol.Options::new(),
  })
  assert_true(response.error is Some(_))
  let response = @compute.compute({
    protocol: @protocol.protocol_version,
    old_path: "",
    new_path: "",
    old_source: Some("\n".repeat(20001)),
    new_source: None,
    options: @protocol.Options::new(),
  })
  assert_true(response.error == Some("source limit exceeded"))
}

///|
test "UTF-8 byte size is bounded separately from the line count" {
  let response = @compute.compute({
    protocol: @protocol.protocol_version,
    old_path: "a.mbt",
    new_path: "a.mbt",
    old_source: None,
    new_source: Some("a".repeat(@protocol.source_limit + 1)),
    options: @protocol.Options::new(),
  })
  assert_true(response.error == Some("source limit exceeded"))
}

///|
test "expanded context retains source coordinates and default semantic options" {
  let old = Array::makei(80, i => "line \{i}").join("\n")
  let new = old.replace(old="line 40", new="changed 40")
  let calculate = (context : Int32) => {
    @compute.compute({
      protocol: @protocol.protocol_version,
      old_path: "a.txt",
      new_path: "a.txt",
      old_source: Some(old),
      new_source: Some(new),
      options: @protocol.Options::new(context_lines=context),
    }).document.unwrap()
  }
  assert_eq(calculate(0).sections[0].hunks[0].rows.length(), 1)
  assert_true(
    @compute.compute({
      protocol: @protocol.protocol_version,
      old_path: "a.txt",
      new_path: "a.txt",
      old_source: Some(old),
      new_source: Some(new),
      options: @protocol.Options::new(context_lines=20001),
    }).document
    is None,
  )
  let compact = calculate(3)
  let expanded = calculate(23)
  let full = calculate(20000)
  assert_eq(compact.sections[0].hunks[0].rows.length(), 7)
  assert_eq(expanded.sections[0].hunks[0].rows.length(), 47)
  assert_eq(full.sections[0].hunks[0].rows.length(), 80)
  assert_eq(expanded.sections[0].hunks[0].rows[0].old.unwrap().number, 18)
  let defaults = @protocol.Options::new()
  assert_eq(defaults.mode, "lexical")
  assert_true(defaults.ignore_comments && defaults.ignore_tests)
  assert_true(defaults.context_lines is None)
  assert_eq(@protocol.context_lines, 3)
  assert_true(@protocol.Options::new(context_lines=3) == defaults)
  let legacy : @protocol.Options = @json.from_json({
    "mode": "lexical",
    "ignore_comments": true,
    "ignore_tests": true,
  })
  assert_true(defaults == legacy)
}

///|
test "Whole ranges preserve absent empty mixed and unterminated lines" {
  for
    (source, count, eol) in [
      (None, 0, "absent"),
      (Some(""), 0, "none"),
      (Some("\n"), 1, "lf"),
      (Some("🌙\r\n\n末尾"), 3, "mixed"),
      (Some("\r\n\r\n"), 2, "crlf"),
      (Some("first\rsecond"), 1, "none"),
    ] {
    let doc = calculate(source, source, path="notes.txt")
    assert_eq(doc.old_eol, eol)
    assert_eq(doc.new_eol, eol)
    assert_eq(doc.sections[0].old.unwrap().length, count)
    assert_eq(doc.sections[0].new.unwrap().length, count)
  }
  let syntax = calculate(Some("fn a(\r\n"), Some("fn b(\n\n"), mode="ast")
  assert_eq(syntax.kind, "whole")
  assert_eq(syntax.sections[0].old.unwrap().length, 1)
  assert_eq(syntax.sections[0].new.unwrap().length, 2)
}

///|
test "line limit includes a final unterminated line and byte limit counts Unicode" {
  let exact = "a\n".repeat(@protocol.line_limit)
  let doc = calculate(Some(exact), Some(exact), mode="line")
  assert_eq(doc.sections[0].old.unwrap().length, @protocol.line_limit)
  for mode in ["line", "lexical", "ast"] {
    for text in [exact + "a", "🌙".repeat(@protocol.source_limit / 4 + 1)] {
      let response = @compute.compute({
        protocol: @protocol.protocol_version,
        old_path: "a.mbt",
        new_path: "a.mbt",
        old_source: None,
        new_source: Some(text),
        options: @protocol.Options::new(mode~),
      })
      assert_true(response.error == Some("source limit exceeded"))
    }
  }
}

///|
test "ignore_whitespace hides whitespace-only changes and preserves original lines and coordinates" {
  let ws_old = "alpha  beta\n  gamma\t\n"
  let ws_new = "alpha beta\n    gamma\n"
  let shown = calculate(
    Some(ws_old),
    Some(ws_new),
    path="notes.txt",
    mode="line",
  )
  assert_eq(shown.status, "changed")
  assert_true(shown.ignore_reason is None)
  assert_true(!shown.sections[0].hunks.is_empty())
  let hidden = calculate(
    Some(ws_old),
    Some(ws_new),
    path="notes.txt",
    mode="line",
    ignore_whitespace=true,
  )
  assert_eq(hidden.status, "ignored_only")
  assert_eq(hidden.ignore_reason, Some("WhitespaceOnly"))
  assert_eq(hidden.options.ignore_whitespace, Some(true))
  assert_true(hidden.sections[0].hunks.is_empty())

  let mixed_old = "  line 1\n\tline 2\nline 3\nline 4\nline 5\n  before value\nline 7\n"
  let mixed_new = "line 1\n  line 2  \nline 3\nline 4\nline 5\n    after value\nline 7\n"
  let mixed = calculate(
    Some(mixed_old),
    Some(mixed_new),
    path="notes.txt",
    mode="line",
    ignore_whitespace=true,
  )
  assert_eq(mixed.status, "changed")
  assert_eq(mixed.sections[0].hunks.length(), 1)
  let rows = mixed.sections[0].hunks[0].rows
  // Only the substantive edit at line 6 (plus surrounding context) appears;
  // lines 1-2 whitespace-only reformatting is excluded.
  assert_true(rows.iter().all(r => r.old.map(l => l.number).unwrap_or(0) >= 3))
  let changed = rows.iter().find_first(r => r.kind == "change").unwrap()
  assert_eq(changed.old.unwrap().number, 6)
  assert_eq(changed.new.unwrap().number, 6)
  assert_eq(changed.old.unwrap().segments[0].text, "  before value")
  assert_eq(changed.new.unwrap().segments[0].text, "    after value")
}
