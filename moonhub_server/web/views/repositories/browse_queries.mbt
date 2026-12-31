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
#derive(ToJson)
priv struct RefMatch {
  name : String
  label : String
  url : String
}

///|
#derive(ToJson)
priv struct RefSearch {
  refs : Array[RefMatch]
  total : Int32
  has_next : Bool
}

///|
priv enum BrowseResponse {
  BrowseJson(Json)
  BrowsePage(@moonback.Html)
}

///|
let file_index_limit_notice = "Results are limited for large repositories. Refine your search or browse folders for other files."

///|
let browse_history_page_size : Int32 = 64

///|
let browse_files_page_size : Int32 = 128

///|
let browse_refs_page_size : Int32 = 64

///|
fn browse_page_number(req : @moonback.Request) -> Int32 raise {
  let page = @string.parse_int(req.query().get("page").unwrap_or("1")) catch {
    _ => raise @domain.BadRequest(message="invalid page")
  }
  guard page >= 1 && page <= @domain.max_page.to_int() else {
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
async fn browse_refs_response(
  req : @moonback.Request,
  scope : @repository.RepositoryScope,
  browser : @gitops.TreeHistory,
  git_dir : String,
  assets : Map[String, String],
) -> BrowseResponse {
  let page = browse_page_number(req)
  let text = req.query().get("q").unwrap_or("")
  let needle = text.trim().to_owned().to_lower()
  let target = req.query().get("target").unwrap_or("tree")
  guard target == "tree" || target == "commits" else {
    raise @domain.BadRequest(message="invalid branch picker target")
  }
  let current_dir = req.query().get("path").unwrap_or("")
  guard current_dir.is_empty() || @domain.valid_repo_path(current_dir) else {
    raise @domain.BadRequest(message="invalid directory path")
  }
  let repo_base = @web_ui.repo_link(scope.repo)
  let endpoint = "\{repo_base}/-/browse/refs"
  let base = if target == "commits" {
    "\{repo_base}/commits"
  } else {
    repo_base
  }
  let link_dir = if target == "commits" { "" } else { current_dir }
  let matches = browser
    .refs(git_dir)
    .filter_map(item => {
      let (value, label) = item
      let name = label.split_once(": ").map_or(label, pair => pair.1.to_owned())
      if needle.is_empty() || name.to_lower().contains(needle) {
        Some((value, name, label))
      } else {
        None
      }
    })
  let start = ((page - 1) * browse_refs_page_size).min(matches.length())
  let end = (start + browse_refs_page_size).min(matches.length())
  let has_next = end < matches.length()
  let items : Array[RefMatch] = matches[start:end].map(item => RefMatch::{
    name: item.1,
    label: item.2,
    url: branch_choice_href(base, item.0, link_dir),
  })
  if req.query().get("view") != Some("page") {
    return BrowseJson(
      ToJson::to_json(RefSearch::{
        refs: items,
        total: matches.length(),
        has_next,
      }),
    )
  }
  let back = if link_dir.is_empty() {
    base
  } else {
    "\{base}?path=\{@web_context.url_escape_path(link_dir)}"
  }
  let extra_qs = (if target != "tree" {
      "&target=\{@web_context.url_escape_path(target)}"
    } else {
      ""
    }) +
    (if !link_dir.is_empty() {
      "&path=\{@web_context.url_escape_path(link_dir)}"
    } else {
      ""
    })
  let pages = "\{endpoint}?view=page\{extra_qs}&q=\{@web_context.url_escape_path(text)}"
  let ref_word = if matches.length() == 1 {
    "branch or tag"
  } else {
    "branches and tags"
  }
  BrowsePage(
    @web_ui.layout(
      "Switch branches or tags",
      assets,
      Html(b => {
        b <+
          "<div class=\"content-stack\"><h1>Switch branches or tags</h1><p><a href=\"\{back}\">Back to repository</a></p><form action=\"\{endpoint}\"><input type=\"hidden\" name=\"view\" value=\"page\">"
        if target != "tree" {
          b <+ "<input type=\"hidden\" name=\"target\" value=\"\{target}\">"
        }
        if !link_dir.is_empty() {
          b <+ "<input type=\"hidden\" name=\"path\" value=\"\{link_dir}\">"
        }
        b <+
          "<label class=\"field\"><span>Filter branches and tags</span><input type=\"search\" name=\"q\" value=\"\{text}\"></label><button type=\"submit\" class=\"button-link secondary-button\">Search branches and tags</button></form><p>\{matches.length().to_string()} matching \{ref_word}</p><ul class=\"file-finder-results\">"
        for item in items {
          b <+
            "<li><a data-branch-choice=\"\{item.name}\" href=\"\{item.url}\">\{item.label}</a></li>"
        }
        b <+ "</ul>\{render_browse_pages(pages, page, has_next)}</div>"
      }),
      current_user=@web_context.current_user_from_request(req),
    ),
  )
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
      let (matches, truncated) = browser.search_files(
        scope.id,
        git_dir,
        summary.tree,
        needle,
      )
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
