///|
fn render_manifest(manifest : @diff_protocol.DiffManifest) -> Unit {
  for file in manifest.files {
    println(
      terminal_text(
        "\{file.id}\t\{file.status}\t\{file.old_path} → \{file.new_path}",
      ),
    )
    if file.path_error is Some(message) {
      println(terminal_text("  " + message))
    }
  }
}

///|
fn render_file_diff(diff : @diff_protocol.FileDiff) -> Unit {
  if diff.error is Some(error) {
    println(terminal_text(error))
  } else if diff.document is Some(document) {
    let file = diff.file
    println(
      terminal_text(
        "\{file.old_path} → \{file.new_path} · mode \{file.old_mode} → \{file.new_mode}",
      ),
    )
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
}
