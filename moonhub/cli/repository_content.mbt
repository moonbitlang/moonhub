///|
async fn run_repository_content(
  action : String,
  repository_path : String,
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
    query.push("page=" + decimal(required(options, "page")))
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
  let json = options.flags.get("json").unwrap_or(false)
  let more = match action {
    "branches" => {
      let page : @v1.BranchPage = decode_response(result)
      if !json {
        for item in page.items {
          println("\{item.sha.0.0}\t\{terminal_text(item.name)}")
        }
      }
      page.has_more
    }
    "tree" => {
      let page : @v1.RepositoryTree = decode_response(result)
      if !json {
        for item in page.items {
          let kind = match item.kind {
            Blob => "blob"
            Tree => "tree"
            Commit => "commit"
          }
          println("\{kind}\t\{item.sha.0}\t\{terminal_text(item.name)}")
        }
      }
      page.has_more
    }
    "log" => {
      let page : @v1.CommitPage = decode_response(result)
      if !json {
        for item in page.items {
          println("\{item.sha.0.0}\t\{terminal_text(item.subject)}")
        }
      }
      page.has_more
    }
    _ => {
      let file : @v1.RepositoryFile = decode_response(result)
      if !json {
        if file.encoding is Utf8 {
          @stdio.stdout.write(terminal_text(file.content, multiline=true))
        } else {
          println(terminal_text(file.content))
        }
      }
      false
    }
  }
  if json {
    println(result.stringify())
  } else if more {
    println("More results available. Use --page to continue.")
  }
}
