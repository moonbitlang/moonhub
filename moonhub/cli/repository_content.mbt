///|
async fn run_repository_content(
  action : String,
  repository_path : String,
  matches : @argparse.Matches,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let endpoint = if action == "log" { "commits" } else { action }
  let query = []
  if options.sources.get("ref") is Some(Argv) {
    query.push("ref=" + escape(required(options, "ref")))
  }
  if action == "file" {
    query.push("path=" + escape(required(options, "file-path")))
  } else {
    query.push("page=" + decimal(required(matches, "page")))
    if action == "tree" && option(options, "path") is Some(path) {
      query.push("path=" + escape(path))
    }
  }
  let result = request(
    server,
    token,
    repository_path + "/" + endpoint + "?" + query.join("&"),
    None,
    allow_http~,
  )
  if matches.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else if action == "file" {
    guard result
      is {
        "content": String(content),
        "encoding": String("utf-8" | "base64" as encoding),
        ..
      } else {
      raise InvalidResponse
    }
    if encoding == "utf-8" {
      @stdio.stdout.write(terminal_text(content, multiline=true))
    } else {
      println(terminal_text(content))
    }
  } else {
    guard result
      is { "items": Array(items), "has_more": True | False as more, .. } else {
      raise InvalidResponse
    }
    for item in items {
      let columns = match (action, item) {
        ("branches", { "name": String(name), "sha": String(sha), .. }) =>
          [sha, name]
        (
          "tree",
          { "name": String(name), "type": String(kind), "sha": String(sha), .. },
        ) => [kind, sha, name]
        ("log", { "sha": String(sha), "subject": String(subject), .. }) =>
          [sha, subject]
        _ => raise InvalidResponse
      }
      println(columns.map(value => terminal_text(value)).join("\t"))
    }
    if more is True {
      println("More results available. Use --page to continue.")
    }
  }
}
