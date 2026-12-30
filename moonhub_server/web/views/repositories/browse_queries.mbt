///|
#derive(ToJson)
priv struct CommitCount {
  count : String
}

///|
#derive(ToJson)
priv struct CommitRow {
  row : Int32
  status : String
  title : String?
  url : String?
  date : String?
}

///|
#derive(ToJson)
priv struct CommitHistory {
  rows : Array[CommitRow]
}

///|
#derive(ToJson)
priv struct FileMatch {
  path : String
  url : String
}

///|
#derive(ToJson)
priv struct FileSearch {
  files : Array[FileMatch]
  total : Int32
  truncated : Bool
  has_next : Bool
}

///|
priv enum BrowseResponse {
  BrowseJson(Json)
  BrowsePage(@moonback.Html)
}

///|
let file_index_limit_notice = "File index is limited to 5,000 paths and 2 MiB of Git output. Browse folders for other files."

///|
let browse_history_page_size : Int32 = 64

///|
let browse_files_page_size : Int32 = 128

///|
fn browse_page_number(req : @moonback.Request) -> Int32 raise {
  let page = @string.parse_int(req.query().get("page").unwrap_or("1")) catch {
    _ => raise @domain.BadRequest(message="invalid page")
  }
  guard page >= 1 && page <= 1000000 else {
    raise @domain.BadRequest(message="invalid page")
  }
  page
}

///|
fn path_commit_title(commit : @gitops.PathCommit) -> String {
  if commit.subject.trim().is_empty() {
    commit.hash[:12].to_owned()
  } else {
    commit.subject
  }
}

///|
fn render_path_commit(
  repo : @domain.RepoId,
  commit : @gitops.PathCommit,
) -> @moonback.Html {
  let title = path_commit_title(commit)
  Html(b => {
    b <+
      "<div class=\"file-row-commit\"><a class=\"file-row-commit-title\" href=\"\{@web_ui.repo_link(repo)}/commit/\{commit.hash}\" title=\"\{title}\">\{title}</a>\{@web_ui.timestamp(commit.date, relative=true)}</div>"
  })
}

///|
fn render_browse_pages(
  href : String,
  page : Int32,
  has_next : Bool,
) -> @moonback.Html {
  Html(b => {
    if page > 1 || has_next {
      b <+ "<nav class=\"pagination\" aria-label=\"Pages\">"
      if page > 1 {
        b <+ "<a href=\"\{href}&page=\{(page - 1).to_string()}\">Previous</a>"
      }
      if has_next {
        b <+ "<a href=\"\{href}&page=\{(page + 1).to_string()}\">Next</a>"
      }
      b <+ "</nav>"
    }
  })
}

///|
fn browse_history_rows(
  req : @moonback.Request,
  entries : Array[@gitops.TreeEntry],
  page : Int32?,
) -> Array[Int32] raise {
  if page is Some(number) {
    let start = (number - 1) * browse_history_page_size
    let end = (start + browse_history_page_size).min(entries.length())
    return Array::makei((end - start).max(0), i => start + i)
  }
  let rows = req.query().get_all("row")
  guard !rows.is_empty() && rows.length() <= browse_history_page_size else {
    raise @domain.BadRequest(message="request up to 64 directory rows")
  }
  let indices = Set([])
  for row in rows {
    let index = @string.parse_int(row) catch {
      _ => raise @domain.BadRequest(message="invalid directory row")
    }
    guard index >= 0 && index < entries.length() else {
      raise @domain.BadRequest(message="invalid directory row")
    }
    indices.insert(index)
  }
  indices.iter().collect()
}

///|
async fn browse_response(
  req : @moonback.Request,
  scope : @repository.RepositoryScope,
  browser : @gitops.TreeHistory,
  git_dir : String,
  assets : Map[String, String],
) -> BrowseResponse {
  let sha = @web_context.required_param(req, "sha", "commit")
  guard @gitops.valid_commit_sha(sha) else {
    raise @domain.NotFound(message="commit not found")
  }
  let query = @web_context.required_param(req, "query", "browse query")
  let base = @web_ui.repo_link(scope.repo)
  let endpoint = "\{base}/-/browse/\{sha}/\{query}"
  let repo_id = scope.id.to_string()
  let as_page = req.query().get("view") == Some("page")
  let user = @web_context.current_user_from_request(req)
  match query {
    "count" => {
      let count = browser.count(scope.id, git_dir, sha)
      BrowseJson(ToJson::to_json(CommitCount::{ count: count.to_string(), }))
    }
    "history" => {
      let dir = req.query().get("dir").unwrap_or("")
      guard dir.is_empty() || @domain.valid_repo_path(dir) else {
        raise @domain.BadRequest(message="invalid directory path")
      }
      let page = if as_page { Some(browse_page_number(req)) } else { None }
      let summary = browser.summary(scope.id, git_dir, sha, deferred=true)
      let entries = browser.directory(
        scope.id,
        git_dir,
        summary.tree,
        dir,
        deferred=true,
      )
      let rows = browse_history_rows(req, entries, page)
      let history = browser.history(
        scope.id,
        git_dir,
        sha,
        dir,
        rows.map(index => entries[index]),
      )
      if page is Some(page) {
        let back = if dir.is_empty() {
          "\{base}/tree/\{sha}"
        } else {
          "\{base}/tree/\{sha}/\{@web_context.url_escape_path(dir)}"
        }
        let directory = if dir.is_empty() { "/" } else { dir }
        let pages = "\{endpoint}?repo_id=\{repo_id}&view=page&dir=\{@web_context.url_escape_path(dir)}"
        BrowsePage(
          @web_ui.layout(
            "Directory history",
            assets,
            Html(b => {
              b <+
                "<div class=\"content-stack\"><h1>Directory history</h1><p><a href=\"\{back}\">Back to directory</a> <code>\{directory}</code></p><div class=\"table-frame file-table\"><div class=\"table-scroll\"><table><colgroup><col class=\"file-name-column\"><col></colgroup><thead><tr><th scope=\"col\">Name</th><th scope=\"col\">Last commit</th></tr></thead><tbody>"
              for i, index in rows {
                b <+ "<tr><td>\{entries[index].name}</td><td>"
                match history[i] {
                  Found(commit) =>
                    b <+ "\{render_path_commit(scope.repo, commit)}"
                  NoHistory => b <+ "<span class=\"muted\">No history</span>"
                  Pending =>
                    b <+
                      "<span class=\"muted\">Temporarily unavailable. Reload to retry.</span>"
                }
                b <+ "</td></tr>"
              }
              if rows.is_empty() {
                b <+ "<tr><td colspan=\"2\">No files on this page.</td></tr>"
              }
              b <+
                "</tbody></table></div></div>\{render_browse_pages(pages, page, page * browse_history_page_size < entries.length())}</div>"
            }),
            current_user=user,
          ),
        )
      } else {
        let items = rows.mapi((i, index) => {
          let (status, found) = match history[i] {
            Found(commit) => ("found", Some(commit))
            NoHistory => ("empty", None)
            Pending => ("retry", None)
          }
          CommitRow::{
            row: index,
            status,
            title: found.map(path_commit_title),
            url: found.map(commit => "\{base}/commit/\{commit.hash}"),
            date: found.map(commit => commit.date),
          }
        })
        BrowseJson(ToJson::to_json(CommitHistory::{ rows: items, }))
      }
    }
    "files" => {
      let page = browse_page_number(req)
      let text = req.query().get("q").unwrap_or("")
      let needle = text.trim().to_owned().to_lower()
      let summary = browser.summary(scope.id, git_dir, sha, deferred=true)
      let (index, truncated) = browser.files(scope.id, git_dir, summary.tree)
      let matches = index.filter(path => path.to_lower().contains(needle))
      let start = ((page - 1) * browse_files_page_size).min(matches.length())
      let end = (start + browse_files_page_size).min(matches.length())
      let has_next = end < matches.length()
      let files = matches[start:end].map(path => {
        (path, "\{base}/blob/\{sha}/\{@web_context.url_escape_path(path)}")
      })
      if as_page {
        let pages = "\{endpoint}?repo_id=\{repo_id}&view=page&q=\{@web_context.url_escape_path(text)}"
        let file_word = if matches.length() == 1 { "file" } else { "files" }
        BrowsePage(
          @web_ui.layout(
            "Find a file",
            assets,
            Html(b => {
              b <+
                "<div class=\"content-stack\"><h1>Find a file</h1><p><a href=\"\{base}/tree/\{sha}\">Back to files</a></p><form action=\"\{endpoint}\"><input type=\"hidden\" name=\"repo_id\" value=\"\{repo_id}\"><input type=\"hidden\" name=\"view\" value=\"page\"><label class=\"field\"><span>Find a file</span><input type=\"search\" name=\"q\" value=\"\{text}\"></label><button type=\"submit\" class=\"button-link secondary-button\">Search files</button></form><p>\{matches.length().to_string()} matching \{file_word}</p>"
              if truncated {
                b <+
                  "<p class=\"settings-notice\">\{file_index_limit_notice}</p>"
              }
              b <+ "<ul class=\"file-finder-results\">"
              for (path, url) in files {
                b <+ "<li data-file-result><a href=\"\{url}\">\{path}</a></li>"
              }
              b <+ "</ul>\{render_browse_pages(pages, page, has_next)}</div>"
            }),
            current_user=user,
          ),
        )
      } else {
        let items : Array[FileMatch] = files.map(item => FileMatch::{
          path: item.0,
          url: item.1,
        })
        BrowseJson(
          ToJson::to_json(FileSearch::{
            files: items,
            total: matches.length(),
            truncated,
            has_next,
          }),
        )
      }
    }
    _ => raise @domain.NotFound(message="browse query not found")
  }
}
