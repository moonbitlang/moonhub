///|
fn render(json : Json) -> Unit {
  match json {
    { "protocol": String("moonhub-diff/1"), .. } => render_structured_diff(json)
    { "patch": String(patch), .. } =>
      println(terminal_text(patch, multiline=true))
    { "chunks": Array(chunks), .. } =>
      for chunk in chunks {
        if chunk is { "text": String(text), .. } {
          println(terminal_text(text, multiline=true))
        }
      }
    { "items": Array(items), .. } =>
      for item in items {
        render(item)
      }
    { "mr": item, .. } | { "issue": item, .. } | { "run": item, .. } => {
      render(item)
      println(json.stringify())
    }
    {
      "number": String(number),
      "title": String(title),
      "status": String(status),
      ..
    } => println("\{number}\t\{status}\t\{terminal_text(title)}")
    {
      "number": String(number),
      "name": String(name),
      "status": String(status),
      ..
    } => println("\{number}\t\{status}\t\{terminal_text(name)}")
    {
      "id": String(id),
      "number": String(number),
      "title": String(title),
      "state": String(state),
      "candidate_sha": String(sha),
      ..
    } => println("\{id}\t!\{number}\t\{state}\t\{terminal_text(title)}\t\{sha}")
    { "title": String(title), "kind": String(kind), .. } =>
      println("\{kind}\t\{terminal_text(title)}")
    _ => println(json.stringify())
  }
}

///|
fn render_structured_diff(json : Json) -> Unit {
  match json {
    { "files": Array(files), .. } =>
      for file in files {
        match file {
          {
            "id": String(id),
            "status": String(status),
            "old_path": String(old),
            "new_path": String(new),
            ..
          } => {
            println(terminal_text("\{id}\t\{status}\t\{old} → \{new}"))
            if file is { "path_error": String(message), .. } {
              println(terminal_text("  " + message))
            }
          }
          _ => ()
        }
      }
    { "error": String(error), .. } => println(terminal_text(error))
    { "document": value, .. } => {
      let document : @diff_protocol.Document = @json.from_json(value) catch {
        _ => {
          println(terminal_text(json.stringify()))
          return
        }
      }
      if json
        is {
          "file": {
            "old_path": String(old),
            "new_path": String(new),
            "old_mode": String(old_mode),
            "new_mode": String(new_mode),
            ..
          },
          ..
        } {
        println(
          terminal_text("\{old} → \{new} · mode \{old_mode} → \{new_mode}"),
        )
      }
      println(terminal_text("\{document.status} · \{document.options.mode}"))
      if document.reordered {
        println(
          "Old declaration order: " +
          document.old_order.map(i => i.to_string()).join(" → "),
        )
        println(
          "New declaration order: " +
          document.new_order.map(i => i.to_string()).join(" → "),
        )
      }
      if document.ignore_reason is Some(reason) {
        println(terminal_text("Filtered: \{reason}"))
      }
      if document.old_eol != document.new_eol ||
        document.old_final_newline != document.new_final_newline {
        println(
          terminal_text(
            "Line endings: \{document.old_eol} → \{document.new_eol}; final newline: \{Repr(document.old_final_newline)} → \{Repr(document.new_final_newline)}",
          ),
        )
      }
      for section in document.sections {
        println(
          terminal_text(
            "Declaration \{section.id} (\{section.kind}): \{section.old_context.unwrap_or("∅")} → \{section.new_context.unwrap_or("∅")}",
          ),
        )
        for reason in section.fallbacks {
          println(terminal_text("Fallback: \{reason}"))
        }
        for hunk in section.hunks {
          println(terminal_text("Hunk \{hunk.id}"))
          for row in hunk.rows {
            for (side, line) in [("old", row.old), ("new", row.new)] {
              if line is Some(line) {
                println(
                  terminal_text(
                    "\{side} \{line.number}: \{line.segments.map(s => s.text).join("")}",
                  ),
                )
              }
            }
          }
        }
      }
    }
    _ => println(terminal_text(json.stringify()))
  }
}
