///|
#derive(ToJson)
priv struct BrowseManifest {
  manifest : @gitops.DiffManifest
}

///|
pub let index_module : @moonback.Module = Module(ctx => {
  let asset_path_map = ctx.require(@web_context.asset_paths_key)
  let access = ctx.require(@web_context.browser_access_key)
  let repositories = access.repositories
  let personal_owner = access.personal_owner
  ctx.get("/", async fn(req, res) {
    res.send_html(
      render_index(
        repos=repositories(req),
        asset_path_map~,
        current_user=@web_context.current_user_from_request(req),
        personal_owner=personal_owner(req),
      ),
    )
  })
})

///|
pub let repo_browser_module : @moonback.Module = Module(ctx => {
  register_repo_browser(ctx)
})

///|
const DEFAULT_ANON_DIFF_CONCURRENCY : Int32 = 2

///|
fn anon_diff_concurrency_from_env() -> Int32 {
  match @env.get_env_var("MOONHUB_ANON_DIFF_CONCURRENCY") {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      let parsed = Some(@string.parse_int(trimmed, radix=10)) catch {
        _ => None
      }
      match parsed {
        Some(v) if v >= 1 && v <= 32 => v
        _ => DEFAULT_ANON_DIFF_CONCURRENCY
      }
    }
    None => DEFAULT_ANON_DIFF_CONCURRENCY
  }
}

///|
fn register_repo_browser(
  ctx : @moonback.ModuleContext,
  blob_downloads? : @async.Semaphore,
  blob_download_wait_timeout_ms~ : Int32 = 10000,
  anon_diff_slots? : @async.Semaphore,
) -> Unit raise {
  let asset_path_map = ctx.require(@web_context.asset_paths_key)
  let access = ctx.require(@web_context.browser_access_key)
  let clone_url = access.clone_url
  let https_origin = ctx.require(@web_context.git_https_origin_key)
  let https_url = (repo : @domain.RepoId) => {
    https_origin.map(origin => "\{origin}/\{repo.path()}.git")
  }
  let manager = access.manager
  let root = ctx.require(@web_context.config_root)
  let pool = ctx.require(@web_context.config_db_pool)
  let diff_executor = ctx.require(@web_context.diff_executor_key)
  let diff_enabled = ctx.require(@web_context.diff_enabled_key)
  let release_service = ctx.require(@web_context.release_service_key)
  let tree_history = ctx.require(@web_context.tree_history_key)
  let blob_downloads = blob_downloads.unwrap_or_else(() => @async.Semaphore(8))
  let anon_diff_slots = anon_diff_slots.unwrap_or_else(() => {
    @async.Semaphore(anon_diff_concurrency_from_env())
  })
  let with_anon_diff_guard = async fn(
    req : @moonback.Request,
    res : @moonback.Responder,
    action : async () -> Unit,
  ) -> Unit {
    if @web_context.current_user_from_request(req) is Some(_) {
      action()
      return
    }
    guard anon_diff_slots.try_acquire() else {
      res.send_text(
        "Anonymous diff capacity reached; retry shortly or sign in.\n",
        status=503,
        headers={ "Cache-Control": "no-store", "Retry-After": "5" },
      )
      return
    }
    defer anon_diff_slots.release()
    action()
  }
  let read_scope = req => {
    @repository.readable_repository_scope(
      pool,
      @web_context.current_user_from_request(req),
      @web_context.repo_param(req),
    )
  }
  let check_scope = (
    req : @moonback.Request,
    scope : @repository.RepositoryScope,
  ) => {
    @repository.require_repository_read(
      pool,
      @web_context.current_user_from_request(req),
      scope,
    )
  }
  let open_repo = async fn(
    req : @moonback.Request,
    scope : @repository.RepositoryScope,
  ) {
    @repository.open_repository_read(
      pool,
      root,
      @web_context.current_user_from_request(req),
      scope,
    )
  }
  let respond_page = async fn(
    req : @moonback.Request,
    res : @moonback.Responder,
    render : async (@repository.RepositoryScope, String) -> @moonback.Html,
  ) {
    let page = {
      let scope = read_scope(req)
      let (reader, git_dir) = open_repo(req, scope)
      defer reader.close()
      let page = render(scope, git_dir)
      check_scope(req, scope)
      page
    }
    res.send_html(page)
  }
  let tree_page = async fn(
    req : @moonback.Request,
    res : @moonback.Responder,
    repository_home : Bool,
  ) {
    let selected = if repository_home {
      @web_context.query_rev(req)
    } else if req.params.get("rev") is Some(_) {
      Some(@web_context.rev_param(req))
    } else {
      None
    }
    let requested_dir = if repository_home {
      req.query().get("path").filter(p => !p.is_empty())
    } else {
      None
    }
    if requested_dir is Some(requested) {
      guard @domain.valid_repo_path(requested) else {
        raise @domain.BadRequest(message="invalid path")
      }
      let result = {
        let scope = read_scope(req)
        let (reader, git_dir) = open_repo(req, scope)
        defer reader.close()
        let revision = tree_history.revision(git_dir, selected)
        let redirect = if revision.sha is Some(sha) {
          let summary = tree_history.summary(scope.id, git_dir, sha)
          let exists = try {
            ignore(
              tree_history.directory(scope.id, git_dir, summary.tree, requested),
            )
            true
          } catch {
            @domain.NotFound(_) => false
            err => raise err
          }
          if exists {
            Some(
              "\{@web_ui.repo_link(scope.repo)}/tree/\{@web_context.url_escape_path(revision.link_rev)}/\{@web_context.url_escape_path(requested)}",
            )
          } else {
            None
          }
        } else {
          None
        }
        let result : Result[String, @moonback.Html] = match redirect {
          Some(location) => Ok(location)
          None =>
            Err(
              render_tree(
                pool~,
                release_service~,
                tree_history~,
                git_dir~,
                asset_path_map~,
                scope~,
                revision~,
                home=false,
                missing_directory=Some(requested),
                clone_url=clone_url(scope.repo),
                https_url=https_url(scope.repo),
                current_user=@web_context.current_user_from_request(req),
                manager=manager(req, scope.repo),
              ),
            )
        }
        check_scope(req, scope)
        result
      }
      match result {
        Ok(location) =>
          res.send_void(
            status=303,
            headers=@web_context.private_page_headers(location~),
          )
        Err(page) => res.send_html(page)
      }
      return
    }
    respond_page(req, res, (scope, git_dir) => {
      let path = if req.params.get("path") is Some(_) {
        @web_context.path_param(req)
      } else {
        ""
      }
      let revision = tree_history.revision(git_dir, selected, path~)
      render_tree(
        pool~,
        release_service~,
        tree_history~,
        git_dir~,
        asset_path_map~,
        scope~,
        revision~,
        home=repository_home && selected is None,
        clone_url=clone_url(scope.repo),
        https_url=https_url(scope.repo),
        current_user=@web_context.current_user_from_request(req),
        manager=manager(req, scope.repo),
      )
    })
  }
  ctx.get("/:owner/:repo", (req, res) => tree_page(req, res, true))
  for
    route in [
      "/:owner/:repo/tree", "/:owner/:repo/tree/:rev", "/:owner/:repo/tree/:rev/*path",
    ] {
    ctx.get(route, (req, res) => tree_page(req, res, false))
  }
  let respond_browse = async fn(
    req : @moonback.Request,
    res : @moonback.Responder,
    run : async (@repository.RepositoryScope, String) -> BrowseResponse,
  ) {
    let headers = @web_context.private_page_headers().to_mut()
    headers.set("Cache-Control", "private, no-store")
    let result = try {
      let scope = read_scope(req)
      let (reader, git_dir) = open_repo(req, scope)
      defer reader.close()
      let result = run(scope, git_dir)
      check_scope(req, scope)
      result
    } catch {
      err => {
        if @async.is_being_cancelled() {
          raise err
        }
        let (status, code, message) = match @web_context.client_error(err) {
          Some(error) if error.0 != 503 => error
          _ => {
            println("browse query failed: \{err}")
            (
              503, "browse_unavailable", "Repository data is temporarily unavailable. Try again.",
            )
          }
        }
        if req.query().get("view") == Some("page") {
          res.send_html(
            @web_ui.render_error(
              status,
              message,
              asset_path_map,
              current_user=@web_context.current_user_from_request(req),
            ),
            status~,
            headers~,
          )
        } else {
          res.send_json(
            ToJson::to_json(@v1.ErrorResponse::{
              error: @v1.ApiError::{ code, message, },
            }),
            status~,
            headers~,
          )
        }
        return
      }
    }
    match result {
      BrowseJson(data) => res.send_json(data, headers~)
      BrowsePage(page) => res.send_html(page, headers~)
    }
  }
  ctx.get("/:owner/:repo/-/browse/refs", (req, res) => {
    respond_browse(req, res, (scope, git_dir) => {
      browse_refs_response(req, scope, tree_history, git_dir, asset_path_map)
    })
  })
  ctx.get("/:owner/:repo/-/browse/:sha/:query", (req, res) => {
    respond_browse(req, res, (scope, git_dir) => {
      guard req.query().get("repo_id") == Some(scope.id.to_string()) else {
        raise @domain.NotFound(message="repository has changed")
      }
      browse_response(req, scope, tree_history, git_dir, asset_path_map)
    })
  })
  ctx.get("/:owner/:repo/raw-image/:rev/*path", async fn(req, res) {
    let scope = read_scope(req)
    let sha = @web_context.rev_param(req)
    guard sha.length() == 40 &&
      sha.iter().all(c => c.is_ascii_digit() || (c >= 'a' && c <= 'f')) else {
      raise @domain.NotFound(message="image not found")
    }
    let path = @web_context.path_param(req)
    guard @domain.valid_repo_path(path) else {
      raise @domain.NotFound(message="image not found")
    }
    let (reader, git_dir) = open_repo(req, scope)
    defer reader.close()
    guard @gitops.lookup_blob(git_dir, sha, path) is Some(blob) else {
      raise @domain.NotFound(message="image not found")
    }
    guard blob.size > 0L && blob.size <= @domain.MAX_IMAGE_BYTES.to_int64() else {
      res.send_text("Unsupported image size", status=415, headers={
        "Cache-Control": "private, no-store",
        "X-Content-Type-Options": "nosniff",
      })
      return
    }
    let bytes = blob.read_bytes(@domain.MAX_IMAGE_BYTES)
    check_scope(req, scope)
    reader.close()
    let media_type : String? = if bytes.length() >= 24 &&
      bytes[:8] == b"\x89PNG\r\n\x1a\n" &&
      bytes[12:16] == b"IHDR" {
      Some("image/png")
    } else if bytes.length() >= 4 &&
      bytes[:3] == b"\xff\xd8\xff" &&
      bytes[bytes.length() - 2:] == b"\xff\xd9" {
      Some("image/jpeg")
    } else if bytes.length() >= 13 &&
      (bytes[:6] == b"GIF87a" || bytes[:6] == b"GIF89a") {
      Some("image/gif")
    } else if bytes.length() >= 16 &&
      bytes[:4] == b"RIFF" &&
      bytes[8:12] == b"WEBP" &&
      (
        bytes[12:16] == b"VP8 " ||
        bytes[12:16] == b"VP8L" ||
        bytes[12:16] == b"VP8X"
      ) {
      Some("image/webp")
    } else {
      None
    }
    guard media_type is Some(content_type) else {
      res.send_text("Unsupported image format", status=415, headers={
        "Cache-Control": "private, no-store",
        "X-Content-Type-Options": "nosniff",
      })
      return
    }
    let writer = res.respond(headers={
      "Content-Type": content_type,
      "Content-Length": bytes.length().to_string(),
      "Cache-Control": "private, no-store",
      "X-Content-Type-Options": "nosniff",
      "Content-Security-Policy": "default-src 'none'; sandbox",
    })
    writer.write(bytes)
  })
  ctx.get("/:owner/:repo/blob", (req, _res) => {
    ignore(read_scope(req))
    raise @domain.NotFound(message="file not found")
  })
  ctx.get("/:owner/:repo/blob/:rev", (req, _res) => {
    ignore(read_scope(req))
    let _ = @web_context.rev_param(req)
    raise @domain.NotFound(message="file not found")
  })
  ctx.get("/:owner/:repo/blob/:rev/*path", async fn(req, res) {
    let scope = read_scope(req)
    let download = req.query().get("download") == Some("1")
    let mut acquired = false
    defer (if acquired { blob_downloads.release() })
    if download {
      @async.with_timeout(
        blob_download_wait_timeout_ms,
        () => {
          blob_downloads.acquire()
          acquired = true
        },
        error=@domain.ServiceUnavailable(
          message="File downloads are temporarily busy. Please try again shortly.",
        ),
      )
    }
    let (reader, git_dir) = open_repo(req, scope)
    defer reader.close()
    if download {
      let (sha, path) = tree_history.download_revision(
        git_dir,
        @web_context.rev_param(req),
        @web_context.path_param(req),
      )
      guard @gitops.lookup_blob(git_dir, sha, path) is Some(blob) else {
        raise @domain.NotFound(message="file not found")
      }
      check_scope(req, scope)
      let filename = path.split("/").last().unwrap().to_owned()
      let writer = res.respond(headers={
        "Content-Type": "application/octet-stream",
        "Content-Length": blob.size.to_string(),
        "Content-Disposition": @web_context.attachment_disposition(
          filename,
          inline=false,
        ),
        "Cache-Control": "private, no-store",
        "X-Content-Type-Options": "nosniff",
      })
      blob.stream(bytes => {
        check_scope(req, scope)
        @async.with_timeout(30000, () => writer.write(bytes))
      })
    } else {
      let revision = tree_history.revision(
        git_dir,
        Some(@web_context.rev_param(req)),
        path=@web_context.path_param(req),
      )
      let page = render_blob(
        git_dir~,
        asset_path_map~,
        scope~,
        revision~,
        tree_history~,
        clone_url=clone_url(scope.repo),
        https_url=https_url(scope.repo),
        current_user=@web_context.current_user_from_request(req),
        manager=manager(req, scope.repo),
      )
      check_scope(req, scope)
      reader.close()
      res.send_html(page)
    }
  })
  ctx.get("/:owner/:repo/commits", async fn(req, res) {
    respond_page(req, res, (scope, git_dir) => {
      let repo = scope.repo
      let revision = tree_history.revision(git_dir, @web_context.query_rev(req))
      render_commits(
        tree_history~,
        git_dir~,
        asset_path_map~,
        access~,
        scope~,
        revision~,
        current_user=@web_context.current_user_from_request(req),
        clone_url=clone_url(repo),
        https_url=https_url(repo),
        manager=manager(req, repo),
      )
    })
  })
  ctx.get("/:owner/:repo/commit", (req, _res) => {
    ignore(read_scope(req))
    raise @domain.NotFound(message="commit not found")
  })
  ctx.get("/:owner/:repo/commit/:commit/diff/files", async fn(req, res) {
    with_anon_diff_guard(req, res, async fn() {
      let scope = read_scope(req)
      let (reader, dir) = open_repo(req, scope)
      defer reader.close()
      let (base, head) = tree_history.commit_comparison(
        scope.id,
        dir,
        @web_context.commit_param(req),
      )
      if req.query().get("retry_stats") == Some("true") {
        ignore(
          diff_executor.retry_unavailable_statistics(
            dir,
            base,
            head,
            object_mode=RawObjects,
          ),
        )
      }
      let manifest = diff_executor.manifest(
        dir,
        base,
        head,
        page=@web_context.diff_page(req),
        object_mode=RawObjects,
      )
      check_scope(req, scope)
      res.send_json(ToJson::to_json(BrowseManifest::{ manifest, }), headers={
        "Cache-Control": "no-store",
      })
    })
  })
  ctx.get("/:owner/:repo/commit/:commit/diff", async fn(req, res) {
    with_anon_diff_guard(req, res, async fn() {
      let scope = read_scope(req)
      let (reader, dir) = open_repo(req, scope)
      defer reader.close()
      let (base, head) = tree_history.commit_comparison(
        scope.id,
        dir,
        @web_context.commit_param(req),
      )
      let result = diff_executor.structured(
        dir,
        base,
        head,
        @web_context.structured_diff_options(req),
        page=@web_context.diff_page(req),
        file_id=req.query().get("file_id").unwrap_or(""),
        object_mode=RawObjects,
      )
      check_scope(req, scope)
      reader.close()
      res.send_json(result, headers={ "Cache-Control": "no-store" })
    })
  })
  ctx.get("/:owner/:repo/commit/:commit", async fn(req, res) {
    with_anon_diff_guard(req, res, async fn() {
      let scope = read_scope(req)
      let repo = scope.repo
      let (reader, git_dir) = open_repo(req, scope)
      defer reader.close()
      let commit = @web_context.commit_param(req)
      if diff_enabled && !@gitops.valid_commit_sha(commit) {
        raise @domain.BadRequest(message="full commit SHA required")
      }
      let detail = tree_history.commit_detail(scope.id, git_dir, commit)
      let base = detail.base_sha
      let head = detail.sha
      let (summary, diff_view, diff_toolbar) = if diff_enabled {
        let options = @web_context.structured_diff_options(req)
        let page = @web_context.diff_page(req)
        if req.query().get("retry_stats") == Some("true") {
          ignore(
            diff_executor.retry_unavailable_statistics(
              git_dir,
              base,
              head,
              object_mode=RawObjects,
            ),
          )
        }
        let manifest = diff_executor.manifest(
          git_dir,
          base,
          head,
          page~,
          object_mode=RawObjects,
        )
        let selected = if req
          .query()
          .get("file_id")
          .filter(id => !id.is_empty())
          is Some(id) {
          Some(
            diff_executor.file(
              git_dir,
              manifest,
              id,
              options,
              object_mode=RawObjects,
            ),
          )
        } else {
          None
        }
        check_scope(req, scope)
        let url = "\{@web_ui.repo_link(repo)}/commit/\{head}"
        let view_url = url +
          "?fixed=1&page=\{manifest.page}" +
          selected.map(file => "&file_id=\{file.file.id}").unwrap_or("")
        (
          manifest.summary,
          Some(
            @web_ui.render_structured_diff(
              manifest,
              selected,
              options,
              url + "/diff?fixed=1",
              url + "?fixed=1",
              view_url~,
              repo_url=@web_ui.repo_link(repo),
              toolbar_target="commit-diff-toolbar",
            ),
          ),
          Some(
            @moonback.Html(b => {
              b <+
                "<moonhub-diff-toolbar id=\"commit-diff-toolbar\"><div data-toolbar-fallback>\{@web_ui.render_diff_options(options, view_url)}</div></moonhub-diff-toolbar>"
            }),
          ),
        )
      } else {
        // Failed summaries are never cached, so retrying needs no eviction.
        let summary = Some(
          diff_executor.patch_summary(
            git_dir,
            base,
            head,
            object_mode=RawObjects,
          ),
        ) catch {
          err if @async.is_being_cancelled() => raise err
          _ => None
        }
        (summary, None, None)
      }
      let page = render_commit(
        access~,
        pool~,
        scope~,
        git_dir~,
        asset_path_map~,
        detail~,
        summary~,
        diff_view~,
        diff_toolbar~,
        current_user=@web_context.current_user_from_request(req),
        manager=manager(req, repo),
      )
      check_scope(req, scope)
      // The commit body streams Git output directly; bound the reader's lifetime
      // even if the client stops consuming the response.
      @async.with_timeout(30000, () => res.send_html(page))
    })
  })
  ctx.get("/:owner/:repo/*path", (req, _res) => {
    ignore(read_scope(req))
    raise @domain.NotFound(message="not found")
  })
}
