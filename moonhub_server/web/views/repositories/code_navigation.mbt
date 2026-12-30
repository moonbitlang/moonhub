///|
let inline_branch_picker_limit : Int32 = 128

///|
fn branch_choice_href(
  base : String,
  value : String,
  current_dir : String,
) -> String {
  if current_dir.is_empty() {
    "\{base}?rev=\{@web_context.url_escape_path(value)}"
  } else {
    "\{base}?rev=\{@web_context.url_escape_path(value)}&path=\{@web_context.url_escape_path(current_dir)}"
  }
}

///|
fn render_branch_picker(
  repo : @domain.RepoId,
  base : String,
  navigation : @gitops.BrowseRevision,
  current_dir~ : String = "",
  target~ : String = "tree",
) -> @moonback.Html {
  let rev = navigation.rev
  let selected_label = navigation.refs
    .iter()
    .find_first(item => {
      let (value, label) = item
      value == rev ||
      (
        label.has_prefix("Branch: ") &&
        !value.has_prefix("refs/") &&
        rev == "refs/heads/" + value
      )
    })
    .map(item => item.1)
    .unwrap_or(rev)
  let remote = navigation.refs.length() > inline_branch_picker_limit
  let refs_endpoint = "\{@web_ui.repo_link(repo)}/-/browse/refs"
  let picker_url = if remote {
    let query_parts = []
    if target != "tree" {
      query_parts.push("target=\{@web_context.url_escape_path(target)}")
    }
    if !current_dir.is_empty() {
      query_parts.push("path=\{@web_context.url_escape_path(current_dir)}")
    }
    if query_parts.is_empty() {
      refs_endpoint
    } else {
      refs_endpoint + "?" + query_parts.join("&")
    }
  } else {
    ""
  }
  Html(b => {
    if remote {
      b <+
        "<details class=\"branch-picker\" data-dismissable data-branch-picker=\"\{picker_url}\">"
    } else {
      b <+ "<details class=\"branch-picker\" data-dismissable>"
    }
    b <+
      "<summary class=\"button-link secondary-button\"><span class=\"ui-icon\" data-icon=\"git-branch\" aria-hidden=\"true\"></span>\{selected_label}</summary><div class=\"branch-picker-panel\"><h3>Switch branches or tags</h3>"
    if navigation.refs.is_empty() {
      b <+
        "<p class=\"muted\">No branches or tags available. Browse the current revision.</p>"
    } else if remote {
      b <+
        "<form class=\"branch-picker-form\" action=\"\{refs_endpoint}\"><input type=\"hidden\" name=\"view\" value=\"page\">"
      if target != "tree" {
        b <+ "<input type=\"hidden\" name=\"target\" value=\"\{target}\">"
      }
      if !current_dir.is_empty() {
        b <+ "<input type=\"hidden\" name=\"path\" value=\"\{current_dir}\">"
      }
      b <+
        "<input class=\"branch-picker-query\" type=\"search\" name=\"q\" aria-label=\"Filter branches and tags\" placeholder=\"Filter branches and tags\" autocomplete=\"off\"><button type=\"submit\" class=\"button-link secondary-button\">Search branches and tags</button></form><p class=\"branch-picker-status muted\" role=\"status\">\{navigation.refs.length().to_string()} branches and tags</p><div class=\"branch-picker-results\" data-branch-results></div><div class=\"pagination\" data-branch-pages hidden><button type=\"button\" class=\"button-link secondary-button\" data-branch-prev>Previous</button><button type=\"button\" class=\"button-link secondary-button\" data-branch-next>Next</button></div>"
    } else {
      b <+
        "<input class=\"branch-picker-query\" type=\"search\" aria-label=\"Filter branches and tags\" placeholder=\"Filter branches and tags\" autocomplete=\"off\" hidden><div class=\"branch-picker-results\"><p class=\"branch-picker-status muted\" role=\"status\"></p>"
      for (value, label) in navigation.refs {
        let name = label
          .split_once(": ")
          .map_or(label, pair => pair.1.to_owned())
        let href = branch_choice_href(base, value, current_dir)
        b <+ "<a data-branch-choice=\"\{name}\" href=\"\{href}\">\{label}</a>"
      }
      b <+ "</div>"
    }
    b <+ "</div></details>"
  })
}

///|
fn render_code_controls(
  repo : @domain.RepoId,
  repo_id : @domain.RepositoryId,
  navigation : @gitops.BrowseRevision,
  current_dir~ : String = "",
  history~ : Bool = false,
) -> @moonback.Html {
  let base = @web_ui.repo_link(repo)
  let rev = navigation.rev
  let files = "\{base}/-/browse/\{navigation.sha.unwrap()}/files"
  Html(b => {
    b <+
      "<div class=\"code-navigation\">\{render_branch_picker(repo, base, navigation, current_dir~)}"
    b <+
      "<details class=\"file-finder\" data-dismissable data-file-finder=\"\{files}?repo_id=\{repo_id.to_string()}\"><summary class=\"button-link secondary-button\">Go to file <kbd>t</kbd></summary><div class=\"file-finder-panel\"><form action=\"\{files}\"><input type=\"hidden\" name=\"repo_id\" value=\"\{repo_id.to_string()}\"><input type=\"hidden\" name=\"view\" value=\"page\"><label class=\"field\"><span>Find a file</span><input type=\"search\" name=\"q\" data-file-query autocomplete=\"off\" placeholder=\"Search file paths…\"></label><button type=\"submit\" class=\"button-link secondary-button\">Search files</button></form><p class=\"muted\" data-file-count role=\"status\"></p><p class=\"settings-notice\" data-file-limit hidden>\{file_index_limit_notice}</p><ul class=\"file-finder-results\" data-file-results></ul><div class=\"pagination\" data-file-pages hidden><button type=\"button\" class=\"button-link secondary-button\" data-file-prev>Previous</button><button type=\"button\" class=\"button-link secondary-button\" data-file-next>Next</button></div></div></details>"
    if history {
      b <+
        "<a class=\"button-link secondary-button\" href=\"\{base}/commits?rev=\{@web_context.url_escape_path(rev)}\">History</a>"
    }
    b <+ "</div>"
  })
}
