///|
fn render_index(
  repos~ : Array[@domain.RepoId],
  asset_path_map~ : Map[String, String],
  current_user~ : @domain.CurrentUser? = None,
  personal_owner~ : String? = None,
) -> @moonback.Html {
  @web_ui.layout(
    "moonhub",
    asset_path_map,
    Html(b => {
      b <+
        "<div class=\"page-heading page-heading--actions\"><div class=\"heading-title\"><h1>Repositories</h1><span class=\"count-badge\">\{repos.length().to_string()}</span></div><div class=\"heading-actions\">"
      if personal_owner is Some(owner) {
        b <+
          "<a class=\"button-link\" href=\"/\{owner}/-/repositories/new\"><span class=\"ui-icon\" data-icon=\"plus\" aria-hidden=\"true\"></span>New repository</a>"
      }
      b <+
        "<a class=\"secondary-button button-link\" href=\"/-/orgs\"><span class=\"ui-icon\" data-icon=\"users\" aria-hidden=\"true\"></span>Browse organizations</a></div></div>"
      if repos.is_empty() {
        b <+
          "<div class=\"empty-state\"><span class=\"empty-icon ui-icon\" data-icon=\"book-open\" aria-hidden=\"true\"></span><h2>No repositories yet</h2>"
        if personal_owner is Some(owner) {
          b <+
            "<a href=\"/\{owner}/-/repositories/new\">Create your first repository</a>"
        }
        b <+ "<a href=\"/-/orgs\">Browse your organizations</a></div>"
      } else {
        let total = if repos.length() == 1 {
          "1 repository"
        } else {
          "\{repos.length().to_string()} repositories"
        }
        b <+
          "<section data-filter-list><div class=\"list-toolbar\"><label class=\"search-field\" hidden inert data-filter-control><span class=\"ui-icon\" data-icon=\"search\" aria-hidden=\"true\"></span><input type=\"search\" data-list-filter placeholder=\"Find a repository...\" aria-label=\"Find a repository\"></label><span class=\"list-total\" data-list-total>\{total}</span></div><ul class=\"repository-list\">"
        for repo in repos {
          b <+
            "<li data-filter-item data-filter-text=\"\{repo.path()}\"><a class=\"repository-list-link\" href=\"\{@web_ui.repo_link(repo)}\"><span class=\"repository-icon\"><span class=\"ui-icon\" data-icon=\"book-open\" aria-hidden=\"true\"></span></span><span class=\"repository-identity\"><strong>\{repo.name}</strong><span>\{repo.path()}</span></span><span class=\"repository-owner\">\{repo.owner}</span><span class=\"ui-icon row-chevron\" data-icon=\"chevron-right\" aria-hidden=\"true\"></span></a></li>"
        }
        b <+
          "</ul><p class=\"filter-empty empty-state\" data-filter-empty hidden>No matching repositories.</p></section>"
      }
    }),
    current_user~,
  )
}

///|
fn escape_html_text_chunk(chunk : Bytes) -> Bytes {
  // Escape markup bytes without decoding UTF-8 split across stream chunks.
  let escaped : Array[Byte] = []
  for byte in chunk {
    match byte {
      b'&' => escaped.append(b"&amp;".to_array())
      b'<' => escaped.append(b"&lt;".to_array())
      b'>' => escaped.append(b"&gt;".to_array())
      _ => escaped.push(byte)
    }
  }
  Bytes::from_array(escaped)
}

///|
async fn stream_commit_detail(
  b : @moonback.HtmlBuilder,
  git_dir : String,
  commit : String,
) -> Unit {
  let args = @gitops.git_args(
    git_dir,
    [
      "show", "--no-color", "--no-ext-diff", "--no-textconv", "--format=", "--diff-algorithm=histogram",
      "--diff-merges=first-parent", "--patch", "--find-renames", "--src-prefix=a/",
      "--dst-prefix=b/", "--date=iso-strict", commit, "--",
    ],
    object_mode=RawObjects,
  )
  @async.with_task_group(group => {
    let (reader, writer) = @process.read_from_process()
    defer reader.close()
    let process = @process.spawn(
      group,
      "git",
      args,
      stdout=writer,
      stderr=writer,
    )
    if reader.read_some(max_len=8192) is Some(first_chunk) {
      let first_chunk = @moonback.Html::raw_utf8_chunk(
        escape_html_text_chunk(first_chunk),
      )
      b <+ "<moonhub-commit-diff><pre data-patch>\{first_chunk}"
      while reader.read_some(max_len=8192) is Some(chunk) {
        let chunk = @moonback.Html::raw_utf8_chunk(
          escape_html_text_chunk(chunk),
        )
        b <+ "\{chunk}"
      }
      b <+ "</pre></moonhub-commit-diff>"
    } else {
      b <+ "<p class=\"muted\">No file changes.</p>"
    }
    let _ = process.wait()
  })
}

///|
fn render_file_breadcrumbs(
  repo : @domain.RepoId,
  rev : String,
  path : String,
) -> @moonback.Html {
  let base = "\{@web_ui.repo_link(repo)}/tree/\{@web_context.url_escape_path(rev)}"
  let items : Array[(String, String?)] = [(repo.name, Some(base))]
  let mut ancestor = ""
  let segments = path
    .split("/")
    .filter(segment => !segment.is_empty())
    .collect()
  for i, segment in segments {
    ancestor = if ancestor.is_empty() {
      segment.to_owned()
    } else {
      "\{ancestor}/\{segment}"
    }
    let href = if i == segments.length() - 1 {
      None
    } else {
      Some("\{base}/\{@web_context.url_escape_path(ancestor)}")
    }
    items.push((segment.to_owned(), href))
  }
  @web_ui.render_breadcrumb_trail(items, label="File path", file_path=true)
}

///|
fn quote_shell_argument(value : String) -> String {
  "'" + value.replace_all(old="'", new="'\\''") + "'"
}

///|
async fn render_first_push(
  pool : @database.Database,
  repo : @domain.RepoId,
  branch : String,
  current_user : @domain.CurrentUser?,
  clone_url : String?,
  https_url : String?,
) -> @moonback.Html {
  let can_push = current_user is Some(actor) &&
    @repository.can_access_repository(pool, actor, repo, @repository.Write)
  let push_url = if clone_url is Some(_) { clone_url } else { https_url }
  Html(b => {
    b <+
      "<section class=\"repository-first-push content-stack\"><h2>This repository is empty</h2>"
    if !can_push {
      b <+ "<p>Waiting for the first commit.</p>"
    } else if push_url is Some(url) {
      let refspec = if branch == "HEAD" {
        "HEAD"
      } else {
        "HEAD:refs/heads/" + branch
      }
      let command = "git push -- \{quote_shell_argument(url)} \{quote_shell_argument(refspec)}"
      if clone_url is Some(_) {
        b <+
          "<p>Add a key in <a href=\"/-/settings/ssh-keys\">SSH keys</a>, then run this command from your local repository with a commit ready to push.</p>"
      } else {
        b <+
          "<p>Create an <a href=\"/-/settings/tokens\">access token</a> with Git over HTTPS read and push permission. Run this command from your local repository, then enter your username and use the token as your password.</p>"
      }
      if branch == "HEAD" {
        b <+ "<p>This command pushes your current local branch.</p>"
      }
      b <+ "<pre><code>\{command}</code></pre>"
    } else {
      b <+
        "<p>Contact a site administrator to set up SSH access before pushing your first commit.</p>"
    }
    b <+ "</section>"
  })
}

///|
async fn render_tree(
  pool~ : @database.Database,
  git_dir~ : String,
  asset_path_map~ : Map[String, String],
  scope~ : @repository.RepositoryScope,
  revision~ : @gitops.BrowseRevision,
  release_service~ : @releases.Service,
  tree_history~ : @gitops.TreeHistory,
  home~ : Bool = false,
  missing_directory~ : String? = None,
  clone_url~ : String? = None,
  https_url~ : String? = None,
  current_user~ : @domain.CurrentUser? = None,
  manager~ : Bool = false,
) -> @moonback.Html {
  let repo = scope.repo
  let repo_id = scope.id
  let rev = revision.rev
  let path = revision.path
  let pinned = revision.sha
  let (head, root_tree, entries) = if pinned is Some(sha) {
    let summary = tree_history.summary(repo_id, git_dir, sha)
    (
      Some(summary.commit),
      Some(summary.tree),
      tree_history.directory(repo_id, git_dir, summary.tree, path),
    )
  } else {
    guard path.is_empty() else {
      raise @domain.NotFound(message="tree not found")
    }
    (None, None, [])
  }
  let latest_release = if path.is_empty() {
    Some(release_service.latest(@releases.access(repo, current_user))) catch {
      @domain.NotFound(message="no published release") => None
      err => raise err
    }
  } else {
    None
  }
  let controls = pinned.map(_ => {
    render_code_controls(repo, repo_id, revision, current_dir=path)
  })
  let link_rev = revision.link_rev
  let base = "\{@web_ui.repo_link(repo)}/tree/\{@web_context.url_escape_path(link_rev)}"
  let first_push = if pinned is None {
    Some(render_first_push(pool, repo, rev, current_user, clone_url, https_url))
  } else {
    None
  }
  let actions = if path.is_empty() &&
    current_user is Some(actor) &&
    revision.selected_default_branch is Some((branch, sha)) {
    @runtime.commit_workflow_runs(pool, actor, repo, branch~, sha~)
  } else {
    []
  }
  let count = if pinned is Some(sha) {
    tree_history.cached_count(repo_id, sha)
  } else {
    Some(0L)
  }
  let deferred = pinned.map(sha => "\{@web_ui.repo_link(repo)}/-/browse/\{sha}")
  let readme = entries
    .iter()
    .find_first(entry => {
      entry.kind == "blob" &&
      ["readme.md", "readme.markdown"].contains(entry.name.to_lower())
    })
  let symlink_targets : Map[String, @gitops.ResolvedSymlink] = Map([])
  if root_tree is Some(tree_oid) {
    for entry in entries {
      if entry.path_is_utf8 && entry.is_symlink() {
        let child = if path.is_empty() {
          entry.name
        } else {
          "\{path}/\{entry.name}"
        }
        symlink_targets[entry.name] = tree_history.resolve_symlink(
          repo_id, git_dir, tree_oid, child, entry,
        )
      }
    }
  }
  let (readme_body, readme_symlink_target) : (String?, String?) = if readme
    is Some(entry) {
    if entry.is_symlink() {
      match symlink_targets.get(entry.name) {
        Some(File(target_path, target_entry)) => {
          let body = tree_history.preview(
            repo_id,
            git_dir,
            target_entry.object_id,
            262144,
          ) catch {
            _ => None
          }
          (body, Some(target_path))
        }
        _ => (None, None)
      }
    } else {
      let body = tree_history.preview(repo_id, git_dir, entry.object_id, 262144) catch {
        _ => None
      }
      (body, None)
    }
  } else {
    (None, None)
  }
  @web_ui.layout(
    repo.path(),
    asset_path_map,
    Html(b => {
      b <+ "\{@web_ui.render_repo_nav(repo, clone_url, https_url~, controls?)}"
      if path.is_empty() {
        b <+ "<div class=\"repository-home\">"
      }
      b <+ "<div class=\"content-stack repository-files\">"
      if missing_directory is Some(missing) {
        let rev_label = match rev.strip_prefix("refs/heads/") {
          Some(name) => name.to_owned()
          None =>
            match rev.strip_prefix("refs/tags/") {
              Some(name) => name.to_owned()
              None => rev
            }
        }
        b <+
          "<p class=\"settings-notice\" role=\"status\">Showing repository root because directory <code>\{missing}</code> does not exist on <code>\{rev_label}</code>.</p>"
      }
      if !path.is_empty() {
        b <+ "\{render_file_breadcrumbs(repo, link_rev, path)}"
      }
      b <+ "<div class=\"commit-summary\">"
      if head is Some(commit) {
        b <+
          "<strong>\{commit.author}\{@web_ui.committer_credit(commit.committer)}</strong><div class=\"commit-message\"><a class=\"commit-subject\" href=\"\{@web_ui.repo_link(repo)}/commit/\{commit.hash}\">\{commit.subject}</a>\{render_commit_actions(repo, actions)}</div><div class=\"commit-metadata\"><a href=\"\{@web_ui.repo_link(repo)}/commit/\{commit.hash}\"><code>\{commit.hash[:12].to_owned()}</code></a><span class=\"muted\">\{@web_ui.timestamp(commit.date, relative=true)}</span></div>"
      } else {
        b <+ "<span class=\"muted\">No commits yet.</span>"
      }
      b <+
        "<a class=\"commit-history\" href=\"\{@web_ui.repo_link(repo)}/commits?rev=\{@web_context.url_escape_path(rev)}\"><span class=\"ui-icon\" data-icon=\"history\" aria-hidden=\"true\"></span>"
      if count is Some(count) {
        b <+
          "<span><strong>\{count.to_string()}</strong> \{if count == 1L { "commit" } else { "commits" }}</span>"
      } else if deferred is Some(base) {
        b <+
          "<span data-browse-count=\"\{base}/count?repo_id=\{repo_id.to_string()}\" role=\"status\">Loading commit count…</span>"
      }
      b <+ "</a></div>"
      if first_push is Some(first_push) {
        b <+ "\{first_push}"
      } else if pinned is Some(sha) && deferred is Some(endpoint) {
        let history_url = "\{endpoint}/history?repo_id=\{repo_id.to_string()}&dir=\{@web_context.url_escape_path(path)}"
        b <+
          "<noscript><p><a href=\"\{history_url}&view=page\">Directory history</a></p></noscript>"
        b <+
          "<div class=\"table-frame file-table\" data-browse-history=\"\{history_url}\"><div class=\"table-scroll\"><table><colgroup><col class=\"file-name-column\"><col></colgroup><thead><tr><th scope=\"col\">Name</th><th scope=\"col\">Last commit</th></tr></thead><tbody>"
        if !path.is_empty() {
          let parent = if path.rev_find("/") is Some(index) {
            "\{base}/\{@web_context.url_escape_path(path[:index].to_owned())}"
          } else {
            base
          }
          b <+
            "<tr><td><a href=\"\{parent}\" aria-label=\"Parent directory\">..</a></td><td></td></tr>"
        }
        for index, entry in entries {
          let is_symlink = entry.is_symlink()
          let icon = if entry.kind == "tree" {
            "folder"
          } else if is_symlink {
            "link"
          } else {
            "file"
          }
          let label = @moonback.Html(b => {
            b <+
              "<span class=\"ui-icon\" data-icon=\"\{icon}\" aria-hidden=\"true\"></span>\{entry.name}"
          })
          if entry.kind == "commit" {
            b <+
              "<tr><td><div class=\"file-name-cell\"><span class=\"file-link\">\{label}</span><span class=\"muted\">Submodule <code>\{entry.object_id}</code></span></div></td><td>"
          } else if !entry.path_is_utf8 {
            b <+
              "<tr><td><span class=\"file-link\">\{label}</span></td><td></td></tr>"
            continue
          } else {
            let child = if path.is_empty() {
              entry.name
            } else {
              "\{path}/\{entry.name}"
            }
            let child_url = @web_context.url_escape_path(child)
            let href = if entry.kind == "tree" {
              "\{base}/\{child_url}"
            } else if is_symlink {
              match symlink_targets.get(entry.name) {
                Some(Directory(target_path)) =>
                  if target_path.is_empty() {
                    base
                  } else {
                    "\{base}/\{@web_context.url_escape_path(target_path)}"
                  }
                _ =>
                  "\{@web_ui.repo_link(repo)}/blob/\{@web_context.url_escape_path(link_rev)}/\{child_url}"
              }
            } else {
              "\{@web_ui.repo_link(repo)}/blob/\{@web_context.url_escape_path(link_rev)}/\{child_url}"
            }
            if is_symlink {
              b <+
                "<tr><td><div class=\"file-name-cell\"><a class=\"file-link\" href=\"\{href}\">\{label}</a><span class=\"muted\">symlink</span></div></td><td>"
            } else {
              b <+
                "<tr><td><a class=\"file-link\" href=\"\{href}\">\{label}</a></td><td>"
            }
          }
          let entry_path = if path.is_empty() {
            entry.name
          } else {
            path + "/" + entry.name
          }
          match tree_history.cached_history(repo_id, sha, entry_path) {
            Found(commit) => b <+ "\{render_path_commit(repo, commit)}"
            NoHistory => b <+ "<span class=\"muted\">No history</span>"
            Pending =>
              b <+
                "<span class=\"muted\" data-history-row=\"\{index.to_string()}\">Loading…</span>"
          }
          b <+ "</td></tr>"
        }
        if entries.is_empty() {
          b <+ "<tr><td colspan=\"2\" class=\"muted\">No files.</td></tr>"
        }
        b <+ "</tbody></table></div></div>"
      }
      if readme is Some(entry) {
        b <+ "<section class=\"readme-preview\"><h2>\{entry.name}"
        if readme_symlink_target is Some(target_path) {
          b <+
            " <span class=\"muted\">→ <a href=\"\{@web_ui.repo_link(repo)}/blob/\{@web_context.url_escape_path(link_rev)}/\{@web_context.url_escape_path(target_path)}\">\{target_path}</a></span>"
        }
        b <+ "</h2>"
        if readme_body is Some(text) {
          let readme_dir = match readme_symlink_target {
            Some(target_path) =>
              match target_path.rev_find("/") {
                Some(i) => target_path[:i].to_owned()
                None => ""
              }
            None => path
          }
          let file_context = revision.sha.map(commit_sha => @web_ui.MarkdownFileContext::{
            repo,
            commit_sha,
            directory: readme_dir,
          })
          b <+
            "<div class=\"markdown-body\">\{@web_ui.markdown(text, repo=Some(repo), file_context~)}</div>"
        } else {
          let file = if path.is_empty() {
            entry.name
          } else {
            path + "/" + entry.name
          }
          b <+
            "<p>Preview unavailable. <a href=\"\{@web_ui.repo_link(repo)}/blob/\{@web_context.url_escape_path(link_rev)}/\{@web_context.url_escape_path(file)}\">Open README</a></p>"
        }
        b <+ "</section>"
      }
      b <+ "</div>"
      if path.is_empty() {
        b <+
          "<aside class=\"repository-releases\" aria-label=\"Releases\"><h2><a href=\"\{@web_ui.repo_link(repo)}/releases\">Releases</a></h2>"
        if latest_release is Some(release) {
          b <+
            "\{@web_ui.status_badge("latest", "Latest", Passed, extra_class="latest-release")}<h3><a href=\"\{@web_ui.repo_link(repo)}/releases/\{release.id.to_string()}\">\{release.title}</a></h3><p class=\"path\">\{release.tag}</p><p class=\"muted\">\{@web_ui.timestamp(release.published_at.unwrap_or(release.created_at), relative=true)}</p>"
        } else {
          b <+ "<p class=\"muted\">No stable releases published.</p>"
        }
        b <+
          "<a href=\"\{@web_ui.repo_link(repo)}/releases\">View all releases</a></aside></div>"
      }
    }),
    head_end=@web_assets.repository_assets_head(asset_path_map),
    current_user~,
    navigation=@web_ui.RepositoryNavigation(
      repo,
      if home {
        "files-root"
      } else {
        "files"
      },
      manager,
    ),
  )
}

///|
async fn render_blob(
  git_dir~ : String,
  asset_path_map~ : Map[String, String],
  scope~ : @repository.RepositoryScope,
  revision~ : @gitops.BrowseRevision,
  tree_history~ : @gitops.TreeHistory,
  clone_url~ : String? = None,
  https_url~ : String? = None,
  current_user~ : @domain.CurrentUser? = None,
  manager~ : Bool = false,
) -> @moonback.Html {
  let repo = scope.repo
  let path = revision.path
  guard revision.sha is Some(sha) && !path.is_empty() else {
    raise @domain.NotFound(message="file not found")
  }
  let link_rev = revision.link_rev
  let markdown = path.to_lower().has_suffix(".md") ||
    path.to_lower().has_suffix(".markdown")
  let directory_end = path.rev_find("/")
  let directory = directory_end.map(i => path[:i].to_owned()).unwrap_or("")
  let name = directory_end.map(i => path[i + 1:].to_owned()).unwrap_or(path)
  let summary = tree_history.summary(scope.id, git_dir, sha)
  let siblings = tree_history.directory(
    scope.id,
    git_dir,
    summary.tree,
    directory,
  )
  guard siblings
    .iter()
    .find_first(entry => {
      entry.path_is_utf8 && entry.kind == "blob" && entry.name == name
    })
    is Some(entry) else {
    raise @domain.NotFound(message="file not found")
  }
  let is_symlink = entry.is_symlink()
  let resolved_symlink : @gitops.ResolvedSymlink? = if is_symlink {
    Some(
      tree_history.resolve_symlink(scope.id, git_dir, summary.tree, path, entry),
    )
  } else {
    None
  }
  let sibling_symlink_targets : Map[String, @gitops.ResolvedSymlink] = Map([])
  for sibling in siblings {
    if sibling.path_is_utf8 && sibling.is_symlink() {
      let child = if directory.is_empty() {
        sibling.name
      } else {
        directory + "/" + sibling.name
      }
      sibling_symlink_targets[sibling.name] = tree_history.resolve_symlink(
        scope.id,
        git_dir,
        summary.tree,
        child,
        sibling,
      )
    }
  }
  let content = tree_history.preview(
    scope.id,
    git_dir,
    entry.object_id,
    262144,
    line_limit=Some(2000),
  )
  @web_ui.layout(
    "\{repo.path()}:\{path}",
    asset_path_map,
    Html(b => {
      b <+
        "\{@web_ui.render_repo_nav(repo, clone_url, https_url~, controls=render_code_controls(repo, scope.id, revision, current_dir=directory, history=true))}"
      b <+
        "\{render_file_breadcrumbs(repo, link_rev, path)}<div class=\"file-workspace\"><nav class=\"directory-navigation\" aria-label=\"Directory navigation\"><h3>Files</h3>"
      for sibling in siblings {
        if sibling.kind == "commit" {
          b <+
            "<span class=\"directory-file-name\">\{sibling.name} (submodule)</span>"
          continue
        }
        if !sibling.path_is_utf8 {
          b <+ "<span class=\"directory-file-name\">\{sibling.name}</span>"
          continue
        }
        let child = if directory.is_empty() {
          sibling.name
        } else {
          directory + "/" + sibling.name
        }
        let href = if sibling.kind == "tree" {
          "\{@web_ui.repo_link(repo)}/tree/\{@web_context.url_escape_path(link_rev)}/\{@web_context.url_escape_path(child)}"
        } else if sibling.is_symlink() {
          match sibling_symlink_targets.get(sibling.name) {
            Some(Directory(target_path)) =>
              if target_path.is_empty() {
                "\{@web_ui.repo_link(repo)}/tree/\{@web_context.url_escape_path(link_rev)}"
              } else {
                "\{@web_ui.repo_link(repo)}/tree/\{@web_context.url_escape_path(link_rev)}/\{@web_context.url_escape_path(target_path)}"
              }
            _ =>
              "\{@web_ui.repo_link(repo)}/blob/\{@web_context.url_escape_path(link_rev)}/\{@web_context.url_escape_path(child)}"
          }
        } else {
          "\{@web_ui.repo_link(repo)}/blob/\{@web_context.url_escape_path(link_rev)}/\{@web_context.url_escape_path(child)}"
        }
        b <+ "<a href=\"\{href}\""
        if child == path {
          b <+ " aria-current=\"page\""
        }
        if sibling.is_symlink() {
          b <+ ">\{sibling.name} (symlink)</a>"
        } else {
          b <+ ">\{sibling.name}</a>"
        }
      }
      b <+
        "</nav><div class=\"file-content\"><div class=\"file-toolbar\"><code>\{path}</code><button class=\"secondary-button\" type=\"button\" data-copy-path hidden disabled>Copy path</button>"
      if content is Some(_) {
        b <+
          "<button class=\"secondary-button\" type=\"button\" data-copy-file hidden disabled>Copy text</button>"
      }
      b <+
        "<a class=\"button-link secondary-button\" href=\"\{@web_ui.repo_link(repo)}/blob/\{sha}/\{@web_context.url_escape_path(path)}?download=1\" download>Download file</a><span data-copy-status role=\"status\"></span></div>"
      if resolved_symlink is Some(resolved) {
        let raw_target = content.unwrap_or("")
        b <+
          "<p class=\"settings-notice\" role=\"status\"><strong>Symbolic link</strong> → <code>\{raw_target}</code>"
        match resolved {
          File(target_path, _) =>
            b <+
              " · <a href=\"\{@web_ui.repo_link(repo)}/blob/\{@web_context.url_escape_path(link_rev)}/\{@web_context.url_escape_path(target_path)}\">Open target file (\{target_path})</a>"
          Directory(target_path) => {
            let target_href = if target_path.is_empty() {
              "\{@web_ui.repo_link(repo)}/tree/\{@web_context.url_escape_path(link_rev)}"
            } else {
              "\{@web_ui.repo_link(repo)}/tree/\{@web_context.url_escape_path(link_rev)}/\{@web_context.url_escape_path(target_path)}"
            }
            let target_label = if target_path.is_empty() {
              "repository root"
            } else {
              target_path
            }
            b <+
              " · <a href=\"\{target_href}\">Open target directory (\{target_label})</a>"
          }
          Broken(_) =>
            b <+
              " · <span class=\"muted\">Target cannot be resolved within this repository revision.</span>"
        }
        b <+ "</p>"
      }
      guard content is Some(content) else {
        b <+
          "<span data-file-name hidden>\{path}</span><p class=\"muted\">Preview is available for UTF-8 text up to 256 KiB and 2,000 lines.</p></div></div>"
        return
      }
      if markdown && !is_symlink {
        b <+
          "<div class=\"file-preview-tabs\" hidden><button class=\"secondary-button\" type=\"button\" data-file-tab=\"preview\" aria-pressed=\"true\">Preview</button><button class=\"secondary-button\" type=\"button\" data-file-tab=\"code\" aria-pressed=\"false\">Code</button></div><section class=\"markdown-body file-markdown-preview\" data-file-preview>\{@web_ui.markdown(content, repo=Some(repo), file_context=Some({ repo, commit_sha: sha, directory }))}</section>"
      }
      let lines = content.split("\n").collect()
      let line_number_digits = lines.length().to_string().length()
      b <+
        "<div data-file-code><moonhub-file-view><span data-file-name hidden>\{path}</span><div class=\"diff-controls file-view-controls\"><label class=\"checkbox-field\"><input type=\"checkbox\" data-file-wrap checked>Wrap lines</label></div><div class=\"file-code-stage\" style=\"--file-line-number-width:\{line_number_digits.to_string()}ch\"><pre data-file-content><code>"
      for i, line in lines {
        let num = (i + 1).to_string()
        let text = line.strip_suffix("\r").unwrap_or(line).to_owned()
        b <+
          "<span class=\"code-line\" id=\"L\{num}\"><a class=\"line-number\" href=\"#L\{num}\" aria-label=\"Line \{num}\">\{num}</a><span class=\"code-line-text\">\{text}</span></span>"
      }
      b <+
        "</code></pre></div><pre data-file-source hidden>\{content}</pre></moonhub-file-view></div></div></div>"
    }),
    head_end=@web_assets.repository_assets_head(asset_path_map, code_view=true),
    current_user~,
    navigation=@web_ui.RepositoryNavigation(repo, "files", manager),
  )
}

///|
fn render_commit_merges(
  base : String,
  prs : Array[@web_context.CommitPullRequest],
) -> @moonback.Html {
  Html(b => {
    for pr in prs {
      b <+
        "<span><a href=\"\{base}/merge-requests/\{pr.number.to_string()}\">!\{pr.number.to_string()}</a>\{@web_ui.merge_credit(pr.merged_by)}</span> "
    }
  })
}

///|
async fn render_commits(
  tree_history~ : @gitops.TreeHistory,
  git_dir~ : String,
  asset_path_map~ : Map[String, String],
  scope~ : @repository.RepositoryScope,
  access~ : @web_context.BrowserAccess,
  revision~ : @gitops.BrowseRevision,
  clone_url~ : String? = None,
  https_url~ : String? = None,
  current_user~ : @domain.CurrentUser? = None,
  manager~ : Bool = false,
) -> @moonback.Html {
  let repo = scope.repo
  let commits = if revision.sha is Some(sha) {
    tree_history.list_commits(git_dir, sha) catch {
      @gitops.GitCommandFailed(_) =>
        raise @domain.NotFound(message="commit not found")
      err => raise err
    }
  } else {
    []
  }
  let prs = (access.commit_pull_requests)(scope, commits.map(c => c.hash))
  @web_ui.layout(
    "\{repo.path()} commits",
    asset_path_map,
    Html(b => {
      b <+ "\{@web_ui.render_repo_nav(repo, clone_url, https_url~)}"
      b <+ "<div class=\"content-stack\"><h2>Commits</h2>"
      if revision.sha is Some(_) {
        b <+
          "\{render_branch_picker(repo, @web_ui.repo_link(repo) + "/commits", revision, target="commits")}"
      }
      b <+
        "<div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"commits-table\"><thead><tr><th>Commit</th><th>Subject</th><th>Author</th><th>Date</th><th>Pull requests</th></tr></thead><tbody>"
      for commit in commits {
        let href = "\{@web_ui.repo_link(repo)}/commit/\{commit.hash}"
        let short_hash = commit.hash[:7].to_owned()
        b <+
          "<tr role=\"row\"><td class=\"commit-id-cell\"><a class=\"path\" href=\"\{href}\" title=\"\{commit.hash}\">\{short_hash}</a></td><td class=\"commit-subject-cell\">\{commit.subject}</td><td class=\"commit-author-cell\">\{commit.author}\{@web_ui.committer_credit(commit.committer)}</td><td class=\"commit-date-cell muted numeric\">\{commit.date}</td><td class=\"commit-prs-cell\">\{render_commit_merges(@web_ui.repo_link(repo), prs.get(commit.hash).unwrap_or([]))}</td></tr>"
      }
      if commits.is_empty() {
        b <+ "<tr><td colspan=\"5\" class=\"muted\">No commits.</td></tr>"
      }
      b <+ "</tbody></table></div></div></div>"
    }),
    head_end=@web_assets.repository_assets_head(asset_path_map),
    current_user~,
    navigation=@web_ui.RepositoryNavigation(repo, "commits", manager),
  )
}

///|
async fn render_commit(
  access~ : @web_context.BrowserAccess,
  diff_view~ : @moonback.Html? = None,
  diff_toolbar~ : @moonback.Html? = None,
  git_dir~ : String,
  asset_path_map~ : Map[String, String],
  pool~ : @database.Database,
  scope~ : @repository.RepositoryScope,
  detail~ : @gitops.CommitDetail,
  summary~ : @gitops.DiffSummary?,
  current_user~ : @domain.CurrentUser? = None,
  manager~ : Bool = false,
) -> @moonback.Html {
  let repo = scope.repo
  let base = @web_ui.repo_link(repo)
  let sha = detail.sha
  let short = sha[:7].to_owned()
  let initial = detail.author
    .iter()
    .next()
    .map(ch => ch.to_string().to_upper())
    .unwrap_or("?")
  let prs = (access.commit_pull_requests)(scope, [sha]).get(sha).unwrap_or([])
  let actions = if current_user is Some(actor) {
    @runtime.commit_workflow_runs(pool, actor, repo, sha~)
  } else {
    []
  }
  @web_ui.layout(
    "\{repo.path()} \{sha}",
    asset_path_map,
    Html(b => {
      b <+
        "<section class=\"commit-detail\"><div class=\"commit-title\"><h1>Commit <code>\{short}</code></h1><a class=\"button-link secondary-button\" href=\"\{base}/tree/\{sha}\">Browse files</a></div>"
      b <+
        "<div class=\"pr-commit-meta\"><span class=\"pr-commit-avatar\" aria-hidden=\"true\">\{initial}</span><strong>\{detail.author}</strong><span class=\"muted\">authored \{@web_ui.timestamp(detail.date, relative=true)}</span>\{@web_ui.committer_credit(detail.committer)}\{render_commit_actions(repo, actions)}</div>"
      b <+
        "<div class=\"commit-card\"><div class=\"commit-text\">\{@web_ui.commit_message(repo, detail.message)}</div>"
      if detail.message_truncated {
        b <+ "<p class=\"muted\">Commit message truncated.</p>"
      }
      b <+ "<div class=\"commit-revisions\"><div>"
      for branch in detail.branches {
        b <+
          "<a href=\"\{base}/tree/\{@web_context.url_escape_path(branch)}\">\{branch}</a>"
      }
      if detail.branches_truncated {
        b <+ "<span class=\"muted\">Showing the first 100 branches.</span>"
      }
      b <+ "\{render_commit_merges(base, prs)}"
      b <+ "</div><div class=\"pr-commit-actions\">"
      if detail.parents.is_empty() {
        b <+ "Root commit"
      } else {
        b <+ "\{if detail.parents.length() > 1 { "Parents" } else { "Parent" }}"
        for parent in detail.parents {
          b <+
            "<a class=\"path\" href=\"\{base}/commit/\{parent}\">\{parent[:7].to_owned()}</a>"
        }
      }
      b <+
        "<span>commit <code title=\"\{sha}\">\{short}</code></span><button type=\"button\" class=\"icon-button\" data-copy-sha=\"\{sha}\" aria-label=\"Copy full SHA\" title=\"Copy full SHA\"><span class=\"ui-icon\" data-icon=\"copy\" aria-hidden=\"true\"></span></button><span class=\"pr-copy-feedback\" role=\"status\"></span></div></div>"
      b <+ "<div class=\"commit-stats\">"
      if summary is Some(summary) {
        let count = summary.total_files
        b <+
          "<strong>\{count.to_string()} \{if count == 1 { "file" } else { "files" }} changed</strong>"
      }
      b <+ "<span class=\"workspace-stats\" data-commit-stats=\"\{sha}\">"
      if summary
        is Some({ additions: Some(added), deletions: Some(removed), .. }) {
        b <+
          "<span class=\"additions\">+\{added.to_string()}</span> <span class=\"deletions\">−\{removed.to_string()}</span>"
      } else {
        b <+ "Stats unavailable"
        if diff_view is None {
          b <+
            " <a href=\"\{base}/commit/\{sha}?retry_stats=true\">Retry statistics</a>"
        }
      }
      b <+ "</span></div></div></section>"
      if diff_toolbar is Some(toolbar) {
        b <+ "\{toolbar}"
      }
      if diff_view is Some(view) {
        b <+ "\{view}"
      } else {
        stream_commit_detail(b, git_dir, sha)
      }
    }),
    head_end=@web_assets.repository_assets_head(asset_path_map, code_view=true),
    header_content=None,
    current_user~,
    navigation=@web_ui.RepositoryNavigation(repo, "commits", manager),
  )
}
