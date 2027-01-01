///|
fn form_edit_version(form : Map[String, String]) -> @ids.MergeEditVersion raise {
  @ids.MergeEditVersion::new(
    @web_context.positive_resource_number(
      form.get("edit_version").unwrap_or(""),
    ),
  )
}

///|
priv enum MergeForm[Inline] {
  InlineComment(Inline)
  Direct(MergeFormAction)
}

///|
priv enum MergeFormAction {
  Reply
  ResolveDiscussion
  ReopenDiscussion
  DeleteComment
  RestoreComment
  EditComment
  EditPendingComment
  DiscardPendingComment
  DiscardPendingReview
  DeleteSourceBranch
  EditHeader
  Retarget
  EditBody
  RequestReview
  RemoveReviewer
  SetAssignee
  Dequeue
  Comment
  Review
  Merge
  JumpQueue
  ApproveChecks
  Ready
  Reopen
  Close
  Draft
}

///|
priv struct MergeComparison {
  actor : @domain.CurrentUser
  scope : @repository.RepositoryScope
  mr : @collaboration.MergeRequest
  dir : String
  comparison : @gitops.RevisionComparison
  range : ReviewRange
}

///|
async fn[T] with_merge_comparison(
  pool : @database.Database,
  root : String,
  req : @moonback.Request,
  read : async (MergeComparison) -> T,
) -> T {
  let actor = @web_context.require_current_user(req)
  let scope = @repository.repository_scope(
    pool,
    actor,
    @web_context.repo_param(req),
  )
  let mr = @collaboration.require_merge_request(
    pool,
    scope,
    @web_context.positive_resource_number(
      @web_context.required_param(req, "number", "MR"),
    ),
  )
  let (reader, dir) = @repository.open_repository_read(
    pool,
    root,
    Some(actor),
    scope,
  )
  defer reader.close()
  guard requested_revision(dir, pool, mr, req.query())
    is Some((revision, range)) else {
    raise @domain.BadRequest(message="Comparison unavailable.")
  }
  let comparison = @gitops.revision_comparison(
    dir,
    revision,
    req.query().get("commit").filter(s => !s.is_empty()),
  )
  let result = read({ actor, scope, mr, dir, comparison, range, })
  @repository.require_repository_read(pool, Some(actor), scope)
  result
}

///|
#derive(ToJson)
priv struct MergeManifest {
  manifest : @gitops.DiffManifest
  progress : Map[String, @collaboration.FileProgress]
}

///|
fn is_valid_diff_file_id(id : String) -> Bool {
  id.length() == 64 &&
  id.iter().all(c => c.is_ascii_digit() || (c >= 'a' && c <= 'f'))
}

///|
fn changes_diff_query(
  options : @diff_protocol.Options,
  page? : Int32,
  file_id? : String,
) -> String {
  let out = StringBuilder()
  if page is Some(p) && p > 1 {
    out.write_string("&page=\{p}")
  }
  if file_id is Some(id) && is_valid_diff_file_id(id) {
    out.write_string("&file_id=\{id}")
  }
  out.write_string(
    "&mode=\{options.mode}&ignore_comments=\{options.ignore_comments}&ignore_tests=\{options.ignore_tests}",
  )
  if options.ignores_whitespace() {
    out.write_string("&ignore_whitespace=true")
  }
  if options.context_lines is Some(lines) {
    out.write_string("&context_lines=\{lines}")
  }
  out.to_string()
}

///|
fn form_or_query_diff_query(
  req : @moonback.Request,
  form : Map[String, String],
) -> String {
  let query = req.query()
  let pick = (key : String) => {
    match form.get(key) {
      Some(value) if !value.is_empty() => Some(value)
      _ => query.get(key)
    }
  }
  let has_any = pick("mode") is Some(_) ||
    pick("ignore_comments") is Some(_) ||
    pick("ignore_tests") is Some(_) ||
    pick("ignore_whitespace") is Some(_) ||
    pick("context_lines") is Some(_) ||
    pick("page") is Some(_) ||
    pick("diff_page") is Some(_) ||
    pick("file_id") is Some(_)
  if !has_any {
    return ""
  }
  let context_lines = match pick("context_lines") {
    Some(value) => Some(@string.parse_int(value)) catch { _ => None }
    None => None
  }
  let options = @gitops.diff_options(
    mode?=pick("mode"),
    ignore_comments?=pick("ignore_comments"),
    ignore_tests?=pick("ignore_tests"),
    ignore_whitespace?=pick("ignore_whitespace"),
    context_lines?,
  ) catch {
    _ => @web_context.structured_diff_options(req) catch { _ => return "" }
  }
  let page = match pick("diff_page") {
    Some(value) => Some(@string.parse_int(value)) catch { _ => None }
    None =>
      match query.get("page") {
        Some(value) => Some(@string.parse_int(value)) catch { _ => None }
        None => None
      }
  }
  changes_diff_query(options, page?, file_id?=pick("file_id"))
}

///|
#derive(ToJson)
priv struct ViewedResponse {
  file_id : String
  viewed : Bool
}

///|
pub let merge_requests_module : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let addresses = ctx.require(@web_context.config_ssh_addresses)
  let diff_executor = ctx.require(@web_context.diff_executor_key)
  let diff_enabled = ctx.require(@web_context.diff_enabled_key)
  let workspace_comparison = async fn(req : @moonback.Request) {
    with_merge_comparison(pool, root, req, ctx => {
      let { actor, scope, mr, dir, comparison, range, } = ctx
      if req.query().get("retry_stats") == Some("true") {
        ignore(
          diff_executor.retry_unavailable_statistics(
            dir,
            comparison.base_sha,
            comparison.head_sha,
            object_mode=RawObjects,
          ),
        )
      }
      let manifest = diff_executor.manifest(
        dir,
        comparison.base_sha,
        comparison.head_sha,
        page=@web_context.diff_page(req),
        object_mode=RawObjects,
      )
      let options = @web_context.structured_diff_options(req)
      let diff_query = changes_diff_query(
        options,
        page=manifest.page,
        file_id?=req.query().get("file_id"),
      )
      (
        actor,
        scope,
        mr,
        manifest,
        "tab=changes" +
        range.query() +
        comparison.commit.map(c => "&commit=" + c.hash).unwrap_or("") +
        diff_query,
      )
    })
  }
  ctx.get("/:owner/:repo/merge-requests/:number/diff/files", async fn(
    req,
    res,
  ) {
    let (actor, scope, mr, manifest, _) = workspace_comparison(req)
    let progress = @collaboration.merge_file_progress(
      pool, scope, actor, mr, manifest,
    )
    @repository.require_repository_read(pool, Some(actor), scope)
    res.send_json(ToJson::to_json(MergeManifest::{ manifest, progress, }), headers={
      "Cache-Control": "no-store",
    })
  })
  ctx.get("/:owner/:repo/merge-requests/:number/diff/discussions", async fn(
    req,
    res,
  ) {
    let (actor, scope, mr, manifest, view_query) = workspace_comparison(req)
    guard manifest.files
      .iter()
      .find_first(file => file.id == req.query().get("file_id").unwrap_or(""))
      is Some(file) &&
      file.path_error is None else {
      raise @domain.NotFound(message="file is not on this comparison page")
    }
    let cursor = req
      .query()
      .get("after")
      .map(@web_context.positive_resource_number)
      .unwrap_or(0L)
    let base = "\{@web_ui.repo_link(scope.repo)}/merge-requests/\{mr.number}"
    let csrf = @web_context.request_form_token(req, "merge-requests")
    let contributor = @repository.can_access_repository(
      pool,
      actor,
      scope.repo,
      Write,
    )
    let manager = @identity.can_manage_team(pool, actor, scope.team_id)
    let fragments : Array[@moonback.Html] = []
    let mut next : Int64? = None
    if req.query().get("discussion") is Some(value) {
      let id = @web_context.positive_resource_number(value)
      let thread = @collaboration.merge_discussion(pool, scope, actor, mr, id)
      guard [thread.anchor, thread.display_anchor].any(value => {
        value is Some(anchor) &&
        anchor.base_sha == manifest.base_sha &&
        anchor.head_sha == manifest.head_sha &&
        anchor.old_path == file.old_path &&
        anchor.new_path == file.new_path
      }) else {
        raise @domain.NotFound(message="discussion is not on this file")
      }
      let replies = @collaboration.merge_discussion_replies_after(
        pool, scope, actor, mr, id, cursor,
      )
      for i, reply in replies {
        if i < 50 {
          fragments.push(
            render_discussion_comment(
              scope.repo,
              base,
              csrf,
              actor,
              reply,
              id,
              contributor,
              manager,
              Some(view_query),
              false,
              author_id=mr.author_id,
              presentation=Inline,
            ),
          )
        }
      }
      if replies.length() > 50 {
        next = Some(replies[49].id)
      }
    } else {
      let threads = @collaboration.merge_file_discussions(
        pool,
        scope,
        actor,
        mr,
        manifest,
        file,
        after=cursor,
      )
      for i, thread in threads {
        if i < 50 {
          fragments.push(
            render_merge_discussion(
              scope.repo,
              base,
              csrf,
              actor,
              thread,
              contributor,
              manager,
              true,
              1L,
              lazy_loaded=true,
              conversation=Some(view_query),
              author_id=mr.author_id,
              presentation=Inline,
            ),
          )
        }
      }
      if threads.length() > 50 {
        next = Some(threads[49].id)
      }
    }
    @repository.require_repository_read(pool, Some(actor), scope)
    res.send_html(
      @moonback.Html(b => {
        b <+
          "<div data-discussion-page data-comparison=\"\{manifest.comparison_id}\" data-next=\"\{next.map(n => n.to_string()).unwrap_or("")}\">"
        for fragment in fragments {
          b <+ "\{fragment}"
        }
        b <+ "</div>"
      }),
      headers={ "Cache-Control": "no-store" },
    )
  })
  ctx.post("/:owner/:repo/merge-requests/:number/viewed", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = @repository.repository_scope(
      pool,
      actor,
      @web_context.repo_param(req),
    )
    let mr = @collaboration.require_merge_request(
      pool,
      scope,
      @web_context.positive_resource_number(
        @web_context.required_param(req, "number", "MR"),
      ),
    )
    let form = @web_context.protected_form(req, "merge-requests")
    guard !form.contains("version") else {
      raise @domain.BadRequest(
        message="Reload this page to use SHA-based comparisons.",
      )
    }
    let range = ReviewRange::of_form(form)
    let page = @string.parse_int(form.get("page").unwrap_or("1")) catch {
      _ => raise @domain.BadRequest(message="invalid diff page")
    }
    let context = @string.parse_int(
      form
      .get("context_lines")
      .unwrap_or(@diff_protocol.context_lines.to_string()),
    ) catch {
      _ => raise @domain.BadRequest(message="invalid context lines")
    }
    let options = @gitops.diff_options(
      mode=form.get("mode").unwrap_or("lexical"),
      ignore_comments=form.get("ignore_comments").unwrap_or("true"),
      ignore_tests=form.get("ignore_tests").unwrap_or("true"),
      ignore_whitespace=form.get("ignore_whitespace").unwrap_or("false"),
      context_lines=context,
    )
    let state = form.get("viewed").unwrap_or("")
    guard state == "true" || state == "false" else {
      raise @domain.BadRequest(message="invalid Viewed state")
    }
    let commit = form.get("commit").filter(s => !s.is_empty())
    let file_id = form.get("file_id").unwrap_or("")
    let (reader, dir) = @repository.open_repository_read(
      pool,
      root,
      Some(actor),
      scope,
    )
    defer reader.close()
    @collaboration.with_range_retry(() => {
      @collaboration.set_merge_file_viewed_from_comparison(
        pool,
        scope,
        actor,
        mr,
        dir,
        diff_executor,
        Coordinates(
          range.base_sha,
          range.head_sha,
          range.target,
          range.target_sha,
        ),
        commit,
        page,
        file_id,
        state == "true",
        root~,
      )
    })
    @repository.require_repository_read(pool, Some(actor), scope)
    if form.get("format") == Some("json") {
      res.send_json(
        ToJson::to_json(ViewedResponse::{ file_id, viewed: state == "true", }),
        headers={ "Cache-Control": "no-store" },
      )
    } else {
      let ws = if options.ignores_whitespace() {
        "&ignore_whitespace=true"
      } else {
        ""
      }
      res.send_void(
        status=303,
        headers=@web_context.private_page_headers(
          location="\{@web_ui.repo_link(scope.repo)}/merge-requests/\{mr.number}?tab=changes\{range.query()}&commit=\{commit.unwrap_or("")}&page=\{page}&file_id=\{file_id}&mode=\{options.mode}&ignore_comments=\{options.ignore_comments.to_string()}&ignore_tests=\{options.ignore_tests.to_string()}\{ws}&context_lines=\{context}#diff-code",
        ),
      )
    }
  })
  ctx.get("/:owner/:repo/merge-requests/:number/diff", async fn(req, res) {
    let result = with_merge_comparison(pool, root, req, ctx => {
      let { dir, comparison, .. } = ctx
      diff_executor.structured(
        dir,
        comparison.base_sha,
        comparison.head_sha,
        @web_context.structured_diff_options(req),
        page=@web_context.diff_page(req),
        file_id=req.query().get("file_id").unwrap_or(""),
        object_mode=RawObjects,
      )
    })
    res.send_json(result, headers={ "Cache-Control": "no-store" })
  })
  ctx.get("/:owner/:repo/merge-requests", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = @repository.repository_scope(
      pool,
      actor,
      @web_context.repo_param(req),
    )
    let status = req.query().get("status").unwrap_or("open")
    guard status == "open" || status == "closed" || status == "merged" else {
      raise @domain.BadRequest(message="invalid merge request status")
    }
    let page = req
      .query()
      .get("page")
      .map_or(1L, @web_context.positive_resource_number)
    guard page <= 100000L else {
      raise @domain.BadRequest(message="invalid page")
    }
    let query = req.query().get("q").unwrap_or("")
    let mine = req.query().get("mine").unwrap_or("all")
    guard ["all", "author", "reviews", "assigned"].contains(mine) else {
      raise @domain.BadRequest(message="invalid merge request filter")
    }
    let author_filter = req
      .query()
      .get("author")
      .unwrap_or("")
      .trim()
      .to_owned()
    let reviewer_filter = req
      .query()
      .get("reviewer")
      .unwrap_or("")
      .trim()
      .to_owned()
    let assignee_filter = req
      .query()
      .get("assignee")
      .unwrap_or("")
      .trim()
      .to_owned()
    let target_filter = req
      .query()
      .get("target")
      .unwrap_or("")
      .trim()
      .to_owned()
    guard author_filter.length() <= 100 &&
      reviewer_filter.length() <= 100 &&
      assignee_filter.length() <= 100 &&
      target_filter.length() <= 255 else {
      raise @domain.BadRequest(message="invalid merge request filter")
    }
    let sort = req.query().get("sort").unwrap_or("newest")
    guard sort == "newest" || sort == "updated" else {
      raise @domain.BadRequest(message="invalid merge request sort")
    }
    let author_id = if !author_filter.is_empty() {
      let resolved = @collaboration.resolve_merge_filter_user(
        pool, author_filter,
      )
      if mine == "author" && resolved != actor.id.0 {
        -1L
      } else {
        resolved
      }
    } else if mine == "author" {
      actor.id.0
    } else {
      0L
    }
    let reviewer_id = if !reviewer_filter.is_empty() {
      let resolved = @collaboration.resolve_merge_filter_user(
        pool, reviewer_filter,
      )
      if mine == "reviews" && resolved != actor.id.0 {
        -1L
      } else {
        resolved
      }
    } else if mine == "reviews" {
      actor.id.0
    } else {
      0L
    }
    let assignee_id = if !assignee_filter.is_empty() {
      let resolved = @collaboration.resolve_merge_filter_user(
        pool, assignee_filter,
      )
      if mine == "assigned" && resolved != actor.id.0 {
        -1L
      } else {
        resolved
      }
    } else if mine == "assigned" {
      actor.id.0
    } else {
      0L
    }
    let (rows, counts) = @collaboration.list_merge_requests_with_counts(
      pool,
      scope,
      status,
      page,
      query~,
      author=author_id,
      reviewer=reviewer_id,
      assignee=assignee_id,
      target=target_filter,
      recently_updated=sort == "updated",
    )
    let filter_options = @collaboration.merge_filter_options(pool, scope)
    let clone = @repository.effective_ssh_endpoint(pool, addresses).map(endpoint => {
      endpoint.clone_url(scope.repo)
    })
    res.send_html(
      render_merge_list(
        assets,
        actor,
        scope,
        rows,
        @collaboration.merge_list_metadata(pool, scope, rows),
        counts,
        query,
        mine,
        sort,
        status,
        page,
        @repository.can_access_repository(
          pool,
          actor,
          scope.repo,
          @repository.Write,
        ),
        @identity.can_manage_team(pool, actor, scope.team_id),
        clone,
        author_filter~,
        reviewer_filter~,
        assignee_filter~,
        target_filter~,
        filter_options~,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  async fn load_branch_preview(
    git_dir : String,
    branches : Array[String],
    target : String,
    source : String,
  ) -> BranchPreview {
    if target.is_empty() || source.is_empty() || target == source {
      return {
        target,
        source,
        commit_count: 0L,
        commits: [],
        files_count: None,
        diff_totals: None,
        patch: "",
        truncated: false,
        error: Some(
          "Choose different source and target branches to preview changes.",
        ),
      }
    }
    if !branches.contains(target) || !branches.contains(source) {
      return {
        target,
        source,
        commit_count: 0L,
        commits: [],
        files_count: None,
        diff_totals: None,
        patch: "",
        truncated: false,
        error: Some("Selected branch is unavailable."),
      }
    }
    let shas = @gitops.branch_shas(git_dir, [target, source]) catch {
      _ => Map([])
    }
    guard shas.get(target) is Some(target_sha) &&
      shas.get(source) is Some(source_sha) else {
      return {
        target,
        source,
        commit_count: 0L,
        commits: [],
        files_count: None,
        diff_totals: None,
        patch: "",
        truncated: false,
        error: Some("Selected branch is unavailable."),
      }
    }
    let revision = @gitops.compare_if_unique(
      git_dir, source_sha, target_sha, target,
    ) catch {
      _ => None
    }
    guard revision is Some(revision) else {
      return {
        target,
        source,
        commit_count: 0L,
        commits: [],
        files_count: None,
        diff_totals: None,
        patch: "",
        truncated: false,
        error: Some("These branches do not share a unique common ancestor."),
      }
    }
    let commit_count = @gitops.revision_commit_count(git_dir, revision) catch {
      _ => 0L
    }
    let commits = @gitops.revision_commits(git_dir, revision, 1L) catch {
      _ => []
    }
    let summary : @gitops.DiffSummary? = Some(
      diff_executor.patch_summary(
        git_dir,
        revision.base_sha,
        revision.source_sha,
        object_mode=RawObjects,
      ),
    ) catch {
      _ => None
    }
    let files_count = summary.map(s => s.total_files)
    let diff_totals = summary.bind(s => {
      match (s.additions, s.deletions) {
        (Some(a), Some(d)) => Some((a, d))
        _ => None
      }
    })
    let mut truncated = false
    let patch = try {
      let (code, output) = @gitops.merge_git_command(
        git_dir,
        [
          "diff",
          "--no-ext-diff",
          "--no-textconv",
          "--find-renames",
          "--unified=3",
          "--no-color",
          revision.base_sha,
          revision.source_sha,
          "--",
        ],
        object_mode=RawObjects,
        stdout_only=true,
        limit=512 * 1024,
        limit_error=@gitops.DiffFailure("preview truncated"),
      )
      if code == 0 {
        output
      } else {
        ""
      }
    } catch {
      @gitops.DiffFailure(_) => {
        truncated = true
        ""
      }
      _ => ""
    }
    {
      target,
      source,
      commit_count,
      commits,
      files_count,
      diff_totals,
      patch,
      truncated,
      error: None,
    }
  }
  ctx.get("/:owner/:repo/merge-requests/preview", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = @repository.repository_scope(
      pool,
      actor,
      @web_context.repo_param(req),
    )
    @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
    let (reader, git_dir) = @repository.open_repository_read(
      pool,
      root,
      Some(actor),
      scope,
    )
    defer reader.close()
    let branches = @domain.split_lines(
      @gitops.merge_git(git_dir, [
        "for-each-ref", "--format=%(refname:strip=2)", "--count=1000", "refs/heads/",
      ]),
    )
    let target = req.query().get("target").unwrap_or("")
    let source = req.query().get("source").unwrap_or("")
    let preview = load_branch_preview(git_dir, branches, target, source)
    @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
    reader.close()
    res.send_html(
      render_branch_preview(@web_ui.repo_link(scope.repo), preview),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.get("/:owner/:repo/merge-requests/new", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = @repository.repository_scope(
      pool,
      actor,
      @web_context.repo_param(req),
    )
    @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
    let (reader, git_dir) = @repository.open_repository_read(
      pool,
      root,
      Some(actor),
      scope,
    )
    defer reader.close()
    let branches = @domain.split_lines(
      @gitops.merge_git(git_dir, [
        "for-each-ref", "--format=%(refname:strip=2)", "--count=1000", "refs/heads/",
      ]),
    )
    let default = @gitops.default_ref(git_dir)
    let resolved_default = if branches.contains(default) {
      default
    } else if branches.contains("main") {
      "main"
    } else if branches.contains("master") {
      "master"
    } else {
      branches.get(0).unwrap_or("")
    }
    let initial_form : Map[String, String] = {
      "issue": req.query().get("issue").unwrap_or(""),
    }
    let target = match req.query().get("target") {
      Some(value) if branches.contains(value) => {
        initial_form.set("target", value)
        value
      }
      _ => resolved_default
    }
    let source = match req.query().get("source") {
      Some(value) if branches.contains(value) => {
        initial_form.set("source", value)
        value
      }
      _ =>
        branches
        .filter(branch => branch != target)
        .get(0)
        .unwrap_or(branches.get(0).unwrap_or(""))
    }
    let preview = if branches.length() >= 2 {
      Some(load_branch_preview(git_dir, branches, target, source))
    } else {
      None
    }
    @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
    reader.close()
    res.send_html(
      render_merge_new(
        assets,
        actor,
        scope,
        branches,
        default,
        @web_context.request_form_token(req, "merge-requests"),
        initial_form,
        None,
        manager=@identity.can_manage_team(pool, actor, scope.team_id),
        preview~,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/:owner/:repo/merge-requests", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let scope = @repository.repository_scope(pool, actor, repo)
    let form = @web_context.protected_form(
      req,
      "merge-requests",
      limit=@web_context.collaboration_form_limit,
    )
    let created = @repository.with_repository_write(pool, root, actor, scope, (
      scope,
      git_dir,
    ) => {
      let issue = form.get("issue").unwrap_or("")
      @collaboration.create_merge_request(
        pool,
        scope,
        git_dir,
        actor,
        form.get("title").unwrap_or(""),
        form.get("description").unwrap_or(""),
        form.get("source").unwrap_or(""),
        form.get("target").unwrap_or(""),
        form.get("draft") == Some("on"),
        issue?=if issue.is_empty() {
          None
        } else {
          Some(
            @collaboration.IssueNumber::new(
              @web_context.positive_resource_number(issue),
            ),
          )
        },
      )
    }) catch {
      @domain.BadRequest(message~) | @gitops.Failure(message~) => {
        let (reader, git_dir) = @repository.open_repository_read(
          pool,
          root,
          Some(actor),
          scope,
        )
        defer reader.close()
        let branches = @domain.split_lines(
          @gitops.merge_git(git_dir, [
            "for-each-ref", "--format=%(refname:strip=2)", "--count=1000", "refs/heads/",
          ]),
        )
        let default = @gitops.default_ref(git_dir)
        let preview = if branches.length() >= 2 {
          Some(
            load_branch_preview(
              git_dir,
              branches,
              form.get("target").unwrap_or(default),
              form.get("source").unwrap_or(""),
            ),
          )
        } else {
          None
        }
        @repository.authorize_repository(
          pool,
          actor,
          scope.repo,
          @repository.Write,
        )
        reader.close()
        res.send_html(
          render_merge_new(
            assets,
            actor,
            scope,
            branches,
            default,
            @web_context.request_form_token(req, "merge-requests"),
            form,
            Some(message),
            manager=@identity.can_manage_team(pool, actor, scope.team_id),
            preview~,
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{@web_ui.repo_link(repo)}/merge-requests/\{created.number}",
      ),
    )
  })
  async fn send_merge_detail_with_edit(
    req : @moonback.Request,
    res : @moonback.Responder,
    actor : @domain.CurrentUser,
    scope : @repository.RepositoryScope,
    number : Int64,
    action_error : String?,
    review_body : String?,
    discussion_recovery : (Int64, String?)?,
    edit_mode : String,
    edit_values : Map[String, String],
    error_status : Int32,
    editing_comment : Int64?,
    edit_comment_body : String?,
  ) -> Unit {
    let inline_form = if edit_mode == "inline" { edit_values } else { Map([]) }
    let inline_selection = @web_context.diff_selection(inline_form)
    let mr = @collaboration.require_merge_request(pool, scope, number)
    let comparison_status = @collaboration.merge_comparison_status(mr)
    let stale = match comparison_status {
      "pending" => "Updating branch comparison."
      "branches_unavailable" => "Branches are unavailable."
      "comparison_unavailable" => "Cannot compare the current branches."
      _ => ""
    }
    let (reader, git_dir) = @repository.open_repository_read(
      pool,
      root,
      Some(actor),
      scope,
    )
    defer reader.close()
    let header_conflict = edit_mode == "header" && error_status == 409
    let requested = if header_conflict {
      // The submitted URL may refer to an unavailable or archived comparison.
      current_review_range(mr)
    } else if edit_mode == "inline" {
      let range = ReviewRange::of_form(inline_form)
      Some((range.resolve(git_dir, pool, mr), range))
    } else {
      requested_revision(git_dir, pool, mr, req.query())
    }
    let revision = requested.map(pair => pair.0)
    let navigation = requested.map(pair => pair.1)
    let selected = revision.map(r => r.range_activity_id).unwrap_or(0L)
    let range_query = navigation.map(r => r.query()).unwrap_or("")
    if (req.query().has("version") || req.query().has("activity")) &&
      action_error is None {
      let redirect = StringBuilder()
      redirect.write_string(
        "\{@web_ui.repo_link(scope.repo)}/merge-requests/\{number}?",
      )
      for (key, value) in req.query().iter() {
        if key != "version" && key != "activity" {
          redirect.write_string(
            "\{@web_context.url_escape_path(key)}=\{@web_context.url_escape_path(value)}&",
          )
        }
      }
      redirect.write_string(
        range_query.strip_prefix("&").unwrap_or("").to_owned(),
      )
      res.send_void(
        status=303,
        headers=@web_context.private_page_headers(location=redirect.to_string()),
      )
      return
    }
    let code = req
      .query()
      .get("code")
      .map(@web_context.positive_resource_number)
    let requested_discussion = if code is Some(_) {
      code
    } else {
      req.query().get("discussion").map(@web_context.positive_resource_number)
    }
    let mut anchor_error = ""
    let discussion_filter = req.query().get("filter").unwrap_or("all")
    guard ["all", "unresolved", "resolved"].contains(discussion_filter) else {
      raise @domain.BadRequest(message="invalid discussion filter")
    }
    if requested_discussion is Some(id) {
      let discussion = @collaboration.merge_discussion(
        pool, scope, actor, mr, id,
      )
      if discussion.anchor is Some(anchor) &&
        (code is Some(_) || req.query().get("tab") != Some("discussion")) {
        let original = @collaboration.comparison_for_activity(
          pool,
          mr,
          version=discussion.version,
        )
        let original_query = if code is None &&
          req.query().get("tab") == Some("changes") &&
          revision is Some(selected_range) &&
          req.query().get("commit").unwrap_or("") == anchor.commit_sha &&
          (if anchor.commit_sha.is_empty() {
            selected_range.base_sha == anchor.base_sha &&
            selected_range.source_sha == anchor.head_sha
          } else {
            @gitops.contains_review_commit(
              git_dir,
              selected_range,
              anchor.commit_sha,
            )
          }) {
          range_query
        } else if anchor.commit_sha.is_empty() {
          ReviewRange::{
            ..ReviewRange::of_revision(original, exact=true),
            base_sha: anchor.base_sha,
            head_sha: anchor.head_sha,
          }.query()
        } else {
          ReviewRange::of_revision(original, exact=true).query()
        }
        let mut file_page = @web_context.diff_page(req)
        let mut file_id = req.query().get("file_id").unwrap_or("")
        if diff_enabled && (code is Some(_) || !req.query().has("page")) {
          try {
            match
              diff_executor.locate_anchor(
                git_dir,
                anchor,
                object_mode=RawObjects,
              ) {
              Some((manifest, id)) => {
                file_page = manifest.page
                file_id = id
              }
              None =>
                anchor_error = "The commented file is unavailable in this comparison. The saved discussion context is shown below."
            }
          } catch {
            @gitops.DiffFailure(message) => anchor_error = message
            err => raise err
          }
        }
        @repository.require_repository_read(pool, Some(actor), scope)
        if req.query().get("tab") != Some("changes") ||
          req.query().get("discussion") != Some(id.to_string()) ||
          preserved_range(req.query()) != original_query ||
          req.query().get("commit").unwrap_or("") != anchor.commit_sha ||
          file_page != @web_context.diff_page(req) ||
          file_id != req.query().get("file_id").unwrap_or("") {
          let comment = req
            .query()
            .get("comment")
            .map(@web_context.positive_resource_number)
          let discussion_page = @web_context.positive_resource_number(
            req.query().get("discussion_page").unwrap_or("1"),
          )
          let commit_page = @web_context.positive_resource_number(
            req.query().get("commit_page").unwrap_or("1"),
          )
          let options = @web_context.structured_diff_options(req)
          let target = StringBuilder()
          target.write_string(
            "\{@web_ui.repo_link(scope.repo)}/merge-requests/\{mr.number}?tab=changes\{original_query}&commit=\{anchor.commit_sha}&discussion=\{id}&discussion_page=\{discussion_page}&commit_page=\{commit_page}&filter=\{discussion_filter}",
          )
          // Preserve an omitted file page on errors so a refresh retries locating
          // notification/legacy links, without creating a redirect loop.
          if anchor_error.is_empty() || req.query().has("page") {
            target.write_string("&page=\{file_page}")
          }
          if file_id.length() == 64 &&
            file_id
            .iter()
            .all(c => c.is_ascii_digit() || (c >= 'a' && c <= 'f')) {
            target.write_string("&file_id=\{file_id}")
          }
          target.write_string(
            "&mode=\{options.mode}&ignore_comments=\{(options.ignore_comments).to_string()}&ignore_tests=\{(options.ignore_tests).to_string()}\{if options.ignores_whitespace() { "&ignore_whitespace=true" } else { "" }}",
          )
          if comment is Some(comment) {
            target.write_string("&comment=\{comment}")
          }
          let edit_comment = req
            .query()
            .get("edit_comment")
            .map(@web_context.positive_resource_number)
          if edit_comment is Some(edit_comment) {
            target.write_string("&edit_comment=\{edit_comment}")
          }
          if code is Some(code) {
            target.write_string("&code=\{code}#diff-code")
          } else {
            let anchor_comment = match comment {
              Some(id) => Some(id)
              None => edit_comment
            }
            target.write_string(
              anchor_comment
              .map(id => "#comment-\{id}")
              .unwrap_or("#discussion-\{id}"),
            )
          }
          @repository.require_repository_read(pool, Some(actor), scope)
          reader.close()
          res.send_void(
            status=303,
            headers=@web_context.private_page_headers(
              location=target.to_string(),
            ),
          )
          return
        }
      }
    }
    let tab = if header_conflict {
      "discussion"
    } else if edit_mode == "inline" {
      "changes"
    } else {
      req.query().get("tab").unwrap_or("discussion")
    }
    guard ["discussion", "commits", "changes", "checks"].contains(tab) else {
      raise @domain.BadRequest(message="invalid merge request tab")
    }
    let selected_commit = (if header_conflict {
      None
    } else if edit_mode == "inline" {
      inline_form.get("commit")
    } else {
      req.query().get("commit")
    }).filter(value => !value.is_empty())
    guard selected_commit is None || tab == "changes" else {
      raise @domain.BadRequest(
        message="commit selection requires the Changes view",
      )
    }
    let commit_page = req
      .query()
      .get("commit_page")
      .map_or(1L, @web_context.positive_resource_number)
    let selected_discussion = if discussion_recovery is Some((id, _)) {
      Some(id)
    } else {
      req.query().get("discussion").map(@web_context.positive_resource_number)
    }
    let selected_comment = req
      .query()
      .get("comment")
      .map(@web_context.positive_resource_number)
    let editing_comment = match editing_comment {
      Some(id) => Some(id)
      None =>
        req
        .query()
        .get("edit_comment")
        .map(@web_context.positive_resource_number)
    }
    let page_comment = match selected_comment {
      Some(id) => Some(id)
      None => editing_comment
    }
    let discussion_page = if page_comment is Some(comment) {
      guard selected_discussion is Some(discussion) else {
        raise @domain.BadRequest(message="comment target requires a discussion")
      }
      @collaboration.merge_discussion_comment_page(
        pool, scope, actor, mr, discussion, comment,
      )
    } else {
      @web_context.positive_resource_number(
        req.query().get("discussion_page").unwrap_or("1"),
      )
    }
    let mut comparison : @gitops.RevisionComparison? = None
    let mut patch = ""
    let mut diff_error = anchor_error
    let mut structured_view : @moonback.Html? = None
    let mut diff_toolbar : @moonback.Html? = None
    let mut recovery_location : String? = None
    let mut commits : Array[@gitops.RevisionCommitInfo] = []
    let mut commit_count : Int64? = None
    let mut files_count : Int32? = None
    let mut diff_totals : (Int64, Int64)? = None
    let ci_annotations = if tab == "changes" && revision is Some(comparison) {
      @collaboration.merge_check_annotations(pool, scope, mr, comparison)
    } else {
      []
    }
    let acceptance_reports = if (tab == "discussion" || tab == "checks") &&
      revision is Some(comparison) {
      @collaboration.merge_check_acceptance_reports(pool, scope, mr, comparison)
    } else {
      []
    }
    let deployments = if (tab == "discussion" || tab == "checks") &&
      revision is Some(comparison) {
      @collaboration.merge_check_deployment_links(pool, scope, mr, comparison)
    } else {
      []
    }
    if revision is Some(revision) {
      if !revision.base_sha.is_empty() {
        commit_count = Some(@gitops.revision_commit_count(git_dir, revision)) catch {
          @gitops.Failure(_) => None
          err => raise err
        }
        let summary : @gitops.DiffSummary? = Some(
          diff_executor.patch_summary(
            git_dir,
            revision.base_sha,
            revision.source_sha,
            object_mode=RawObjects,
          ),
        ) catch {
          @gitops.DiffFailure(_) | @gitops.Failure(_) | @domain.BadRequest(_) =>
            None
          err => raise err
        }
        match summary {
          Some(summary) => {
            files_count = Some(summary.total_files)
            if summary.additions is Some(additions) &&
              summary.deletions is Some(deletions) {
              diff_totals = Some((additions, deletions))
            }
          }
          None =>
            files_count = Some(
              diff_executor.changed_file_count(
                git_dir,
                revision.base_sha,
                revision.source_sha,
                object_mode=RawObjects,
              ),
            ) catch {
              @gitops.DiffFailure(_) | @gitops.Failure(_) => None
              err => raise err
            }
        }
      }
      if tab == "changes" || tab == "commits" {
        commits = @gitops.revision_commits(git_dir, revision, commit_page)
      }
      if tab == "changes" {
        let selected = @gitops.revision_comparison(
          git_dir, revision, selected_commit,
        )
        comparison = Some(selected)
        if anchor_error.is_empty() {
          try {
            if diff_enabled {
              let options = inline_selection
                .map(value => value.options)
                .unwrap_or_else(() => @web_context.structured_diff_options(req))
              if req.query().get("retry_stats") == Some("true") {
                ignore(
                  diff_executor.retry_unavailable_statistics(
                    git_dir,
                    selected.base_sha,
                    selected.head_sha,
                    object_mode=RawObjects,
                  ),
                )
              }
              let manifest = diff_executor.manifest(
                git_dir,
                selected.base_sha,
                selected.head_sha,
                page=inline_selection
                  .map(value => value.page)
                  .unwrap_or_else(() => @web_context.diff_page(req)),
                object_mode=RawObjects,
              )
              let file = if (if edit_mode == "inline" {
                  inline_form.get("file_id")
                } else {
                  req.query().get("file_id")
                }).filter(id => !id.is_empty())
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
              let base = "\{@web_ui.repo_link(scope.repo)}/merge-requests/\{mr.number}"
              let query = "?commit=\{selected_commit.unwrap_or("")}\{range_query}"
              let page_url = base +
                query +
                "&tab=changes&discussion_page=\{discussion_page}&commit_page=\{commit_page}&filter=\{discussion_filter}" +
                selected_discussion.map(id => "&discussion=\{id}").unwrap_or("") +
                selected_comment.map(id => "&comment=\{id}").unwrap_or("")
              let view_url = page_url +
                "&page=\{manifest.page}" +
                file.map(result => "&file_id=\{result.file.id}").unwrap_or("") +
                code.map(id => "&code=\{id}").unwrap_or("")
              if edit_mode == "inline" {
                recovery_location = Some(
                  view_url +
                  "&mode=\{options.mode}&ignore_comments=\{options.ignore_comments}&ignore_tests=\{options.ignore_tests}\{if options.ignores_whitespace() { "&ignore_whitespace=true" } else { "" }}&context_lines=\{options.context_lines.unwrap_or(@diff_protocol.context_lines)}",
                )
              }
              structured_view = Some(
                @web_ui.render_structured_diff(
                  manifest,
                  file,
                  options,
                  base + "/diff" + query,
                  page_url,
                  view_url~,
                  repo_url=@web_ui.repo_link(scope.repo),
                  toolbar_target="mr-diff-toolbar",
                  progress=@collaboration.merge_file_progress(
                    pool, scope, actor, mr, manifest,
                  ),
                  viewed_url=base + "/viewed",
                  csrf=@web_context.request_form_token(req, "merge-requests"),
                  range_fields=navigation.unwrap().fields(),
                  commit=selected_commit.unwrap_or(""),
                  ci_annotations~,
                ),
              )
              diff_toolbar = Some(
                @moonback.Html(b => {
                  b <+
                    "<moonhub-diff-toolbar id=\"mr-diff-toolbar\"><div data-toolbar-fallback>\{@web_ui.render_diff_options(options, view_url)}</div></moonhub-diff-toolbar>"
                }),
              )
            } else {
              patch = @gitops.merge_git(
                git_dir,
                [
                  "diff",
                  "--no-ext-diff",
                  "--no-textconv",
                  "--find-renames",
                  "--unified=3",
                  "--no-color",
                  selected.base_sha,
                  selected.head_sha,
                  "--",
                ],
                object_mode=RawObjects,
              )
            }
          } catch {
            @domain.BadRequest(message~)
            | @gitops.Failure(message~)
            | @gitops.DiffFailure(message) => diff_error = message
            err => raise err
          }
        }
      }
    }
    @repository.require_repository_read(pool, Some(actor), scope)
    let blocker = if !stale.is_empty() {
      stale
    } else if (tab == "discussion" || tab == "checks") &&
      current_range(revision, mr) &&
      revision is Some(value) {
      @collaboration.merge_blocker(pool, scope, mr, value)
    } else {
      "Comparison is not available; refresh to retry."
    }
    let before = req
      .query()
      .get("before")
      .map(@web_context.positive_resource_number)
    let timeline = if tab == "discussion" {
      @collaboration.merge_conversation(
        pool,
        scope,
        actor,
        mr,
        before=if selected_discussion is Some(_) { None } else { before },
        filter=discussion_filter,
        selected=selected_discussion,
        reply_page=discussion_page,
      )
    } else {
      []
    }
    let timeline_ranges : Map[Int64, ReviewRange] = Map([])
    let versions = timeline.filter_map(entry => {
      let (item, thread) = entry
      if thread is None || is_review_event(item.kind) {
        Some(item.version)
      } else {
        None
      }
    })
    for range in @collaboration.timeline_comparisons(pool, mr, versions) {
      timeline_ranges[range.range_activity_id] = ReviewRange::of_revision(range)
    }
    let discussions = if tab != "changes" {
      []
    } else if selected_discussion is Some(id) {
      [
        @collaboration.merge_discussion(
          pool,
          scope,
          actor,
          mr,
          id,
          page=discussion_page,
        ),
      ]
    } else {
      @collaboration.list_merge_discussions(
        pool,
        scope,
        actor,
        mr,
        discussion_page,
        filter=discussion_filter,
        anchor_version=selected,
        comparison~,
      )
    }
    let feedback_count = @collaboration.merge_conversation_count(pool, mr)
    let (approved, requested_changes) = @collaboration.merge_review_counts(
      pool, scope, mr,
    )
    let clone = @repository.effective_ssh_endpoint(pool, addresses).map(endpoint => {
      endpoint.clone_url(scope.repo)
    })
    let checks = if (tab == "discussion" || tab == "checks") &&
      revision is Some(comparison) {
      @collaboration.merge_check_details(pool, scope, mr, comparison)
    } else {
      []
    }
    let external_statuses = if (tab == "discussion" || tab == "checks") &&
      revision is Some(comparison) {
      @collaboration.merge_external_status_details(pool, scope, mr, comparison)
    } else {
      []
    }
    let contributor = @repository.can_access_repository(
      pool,
      actor,
      scope.repo,
      @repository.Write,
    )
    let manager = @identity.can_manage_team(pool, actor, scope.team_id)
    let can_delete_source_branch = mr.status == "merged" &&
      contributor &&
      (manager || mr.author_id == actor.id) &&
      @collaboration.can_delete_merged_source_branch(pool, scope, git_dir, mr)
    let header_branches = [
      mr.source,
      revision.map(value => value.target_branch).unwrap_or(mr.target),
      mr.target,
    ]
    let available_refs = @domain.split_lines(
      @gitops.merge_git(
        git_dir,
        [
          "for-each-ref",
          "--format=%(refname)",
          "--",
          ..header_branches.map(branch => "refs/heads/" + branch),
        ],
      ),
    ) catch {
      @gitops.Failure(_) | @gitops.InternalFailure(_) => []
      err => raise err
    }
    let branches = if edit_mode == "header" &&
      mr.status == "open" &&
      current_range(revision, mr) {
      @domain.split_lines(
        @gitops.merge_git(git_dir, [
          "for-each-ref", "--format=%(refname:strip=2)", "--count=1000", "refs/heads/",
        ]),
      )
    } else {
      []
    }
    @repository.require_repository_read(pool, Some(actor), scope)
    reader.close()
    let headers = @web_context.private_page_headers(
      refresh=action_error is None &&
        (
          comparison_status == "pending" ||
          mr.job_status == "pending" ||
          mr.job_status == "running"
        ),
    ).to_mut()
    let changes_options = inline_selection
      .map(value => value.options)
      .unwrap_or_else(() => @web_context.structured_diff_options(req))
    let changes_page = inline_selection
      .map(value => value.page)
      .unwrap_or_else(() => @web_context.diff_page(req))
    let changes_file_id = (if edit_mode == "inline" {
      inline_form.get("file_id")
    } else {
      req.query().get("file_id")
    }).filter(id => !id.is_empty())
    let changes_query = if tab == "changes" {
      changes_diff_query(
        changes_options,
        page=changes_page,
        file_id?=changes_file_id,
      )
    } else {
      ""
    }
    let detail = "\{@web_ui.repo_link(scope.repo)}/merge-requests/\{number}"
    if discussion_recovery is Some((id, _)) {
      let view = if req.query().get("tab") == Some("discussion") {
        if selected > 0L {
          "tab=discussion\{range_query}&"
        } else {
          "tab=discussion&"
        }
      } else if req.query().get("tab") == Some("changes") {
        "tab=changes\{range_query}" +
        selected_commit
        .map(value => "&commit=" + @web_context.url_escape_path(value))
        .unwrap_or("") +
        changes_query +
        "&"
      } else {
        ""
      }
      let recovery_suffix = match editing_comment {
        Some(comment_id) => "&edit_comment=\{comment_id}#comment-\{comment_id}"
        None => "#discussion-\{id}"
      }
      headers.set(
        "X-MoonHub-Recovery-Location",
        "\{detail}?\{view}discussion=\{id}\{recovery_suffix}",
      )
    } else if edit_mode == "inline" {
      headers.set(
        "X-MoonHub-Recovery-Location",
        recovery_location.unwrap_or(
          "\{detail}?tab=changes\{range_query}&commit=\{selected_commit.unwrap_or("")}",
        ),
      )
    } else if review_body is Some(_) {
      headers.set(
        "X-MoonHub-Recovery-Location",
        "\{detail}?tab=\{tab}\{range_query}",
      )
    }
    let pending_comments = if contributor && tab == "changes" {
      @collaboration.list_pending_merge_comments(
        pool,
        scope,
        actor,
        mr,
        git_dir~,
      )
    } else {
      []
    }
    res.send_html(
      render_merge_detail(
        assets,
        actor,
        scope,
        mr,
        revision,
        navigation,
        tab,
        timeline,
        before,
        feedback_count,
        commit_count,
        files_count,
        discussions,
        discussion_filter,
        selected_discussion,
        discussion_page,
        commits,
        commit_page,
        comparison,
        patch,
        diff_error,
        structured_view,
        blocker,
        approved,
        requested_changes,
        @collaboration.required_merge_approvals(pool, scope, mr.target),
        stale,
        @collaboration.merge_self_approval_allowed(pool, mr),
        contributor,
        manager,
        @web_context.request_form_token(req, "merge-requests"),
        clone,
        checks,
        @collaboration.review_requests(pool, actor, scope, mr),
        @collaboration.review_candidates(pool, actor, scope, mr),
        assignee_candidates=@collaboration.merge_assignee_candidates(
          pool, actor, scope,
        ),
        @collaboration.thread_subscription(pool, actor, scope, mr.id, false),
        @web_context.request_form_token(req, "notifications"),
        team_candidates=@collaboration.review_team_candidates(
          pool, actor, scope, mr,
        ),
        queue_policy=@collaboration.merge_queue_policy(
          pool,
          scope.id,
          mr.target,
        ),
        queue_items=@collaboration.merge_queue_items(
          pool,
          scope,
          Some(actor),
          mr.target,
        ),
        stack=@collaboration.merge_stack(pool, scope, mr),
        last_review=if tab == "changes" {
          @collaboration.last_review_sha(pool, mr, actor)
        } else {
          None
        },
        timeline_ranges~,
        diff_toolbar~,
        ci_annotations~,
        acceptance_reports~,
        deployments~,
        branches~,
        available_refs~,
        action_error~,
        review_body~,
        reply_body=discussion_recovery.bind(recovery => recovery.1),
        edit_mode~,
        edit_values~,
        header_conflict~,
        inline_form~,
        diff_totals~,
        can_delete_source_branch~,
        editing_comment~,
        edit_comment_body~,
        changes_query~,
        pending_comments~,
        external_statuses~,
      ),
      status=if action_error is Some(_) { error_status } else { 200 },
      headers=headers.to_immut(),
    )
  }
  async fn send_merge_detail(
    req : @moonback.Request,
    res : @moonback.Responder,
    actor : @domain.CurrentUser,
    scope : @repository.RepositoryScope,
    number : Int64,
    action_error : String?,
    review_body : String?,
    discussion_recovery : (Int64, String?)?,
    edit_mode : String,
    edit_values : Map[String, String],
    error_status : Int32,
  ) -> Unit {
    send_merge_detail_with_edit(
      req,
      res,
      actor,
      scope,
      number,
      action_error,
      review_body,
      discussion_recovery,
      edit_mode,
      edit_values,
      error_status,
      None,
      None,
    )
  }
  ctx.get("/:owner/:repo/merge-requests/:number", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = @repository.repository_scope(
      pool,
      actor,
      @web_context.repo_param(req),
    )
    let number = @web_context.positive_resource_number(
      @web_context.required_param(req, "number", "merge request"),
    )
    send_merge_detail(
      req,
      res,
      actor,
      scope,
      number,
      None,
      None,
      None,
      req
      .query()
      .get("edit")
      .filter(mode => ["header", "body"].contains(mode))
      .unwrap_or(""),
      Map([]),
      400,
    )
  })
  ctx.post("/:owner/:repo/merge-requests/:number/:action", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let number = @web_context.positive_resource_number(
      @web_context.required_param(req, "number", "merge request"),
    )
    let action : MergeForm[Unit] = match
      @web_context.required_param(req, "action", "action") {
      "inline-comment" => InlineComment(())
      "reply" => Direct(Reply)
      "resolve-discussion" => Direct(ResolveDiscussion)
      "reopen-discussion" => Direct(ReopenDiscussion)
      "delete-comment" => Direct(DeleteComment)
      "restore-comment" => Direct(RestoreComment)
      "edit-comment" => Direct(EditComment)
      "edit-pending-comment" => Direct(EditPendingComment)
      "discard-pending-comment" => Direct(DiscardPendingComment)
      "discard-pending-review" => Direct(DiscardPendingReview)
      "delete-source-branch" => Direct(DeleteSourceBranch)
      "edit-header" => Direct(EditHeader)
      "retarget" => Direct(Retarget)
      "edit-body" => Direct(EditBody)
      "request-review" => Direct(RequestReview)
      "remove-reviewer" => Direct(RemoveReviewer)
      "assignee" => Direct(SetAssignee)
      "dequeue" => Direct(Dequeue)
      "comment" => Direct(Comment)
      "review" => Direct(Review)
      "merge" => Direct(Merge)
      "jump-queue" => Direct(JumpQueue)
      "approve-checks" => Direct(ApproveChecks)
      "ready" => Direct(Ready)
      "reopen" => Direct(Reopen)
      "close" => Direct(Close)
      "draft" => Direct(Draft)
      _ => raise @domain.BadRequest(message="invalid merge request action")
    }
    let scope : @repository.RepositoryScope? = Some(
      @repository.repository_scope(pool, actor, repo),
    ) catch {
      @domain.NotFound(_) if action is Direct(Review | Comment) => None
      err => raise err
    }
    let form = @web_context.protected_form(
      req,
      "merge-requests",
      limit=@web_context.collaboration_form_limit,
    )
    let send_revoked_review_recovery = async fn() {
      res.send_html(
        render_revoked_review_recovery(
          assets,
          actor,
          form.get("body").unwrap_or(""),
        ),
        status=403,
        headers=@web_context.private_page_headers(),
      )
    }
    guard scope is Some(scope) else {
      send_revoked_review_recovery()
      return
    }
    let obsolete = form.contains("version") ||
      req.query().has("version") ||
      req.query().has("activity")
    guard !obsolete ||
      action
      is Direct(
        DeleteComment
        | RestoreComment
        | EditComment
        | Retarget
        | EditHeader,
      ) else {
      raise @domain.BadRequest(
        message="This form uses an obsolete code version. Reload the pull request and confirm the commit SHA.",
      )
    }
    let mut discussion = form
      .get("discussion")
      .map(@web_context.positive_resource_number)
    let mut reply_page = 1L
    let mut reply_id : Int64? = None
    let mut pending_comment_id : Int64? = None
    let mut inline_error : String? = None
    let mut retargeted = false
    @collaboration.with_range_retry(() => {
      let prepared : MergeForm[@collaboration.PreparedDiscussion] = match
        action {
        Direct(operation) => Direct(operation)
        InlineComment(_) => {
          let (reader, git_dir) = @repository.open_repository_read(
            pool,
            root,
            Some(actor),
            scope,
          )
          defer reader.close()
          let mr = @collaboration.require_merge_request(pool, scope, number)
          let start_line = @web_context.positive_resource_number(
            form.get("start_line").unwrap_or(""),
          )
          let range = ReviewRange::of_form(form)
          InlineComment(
            @collaboration.prepare_anchored_merge_discussion(
              pool,
              scope,
              actor,
              mr,
              git_dir,
              Coordinates(
                range.base_sha,
                range.head_sha,
                range.target,
                range.target_sha,
              ),
              form.get("commit").filter(value => !value.is_empty()),
              form.get("path").unwrap_or(""),
              form.get("side").unwrap_or(""),
              start_line,
              form
              .get("end_line")
              .map(@web_context.positive_resource_number)
              .unwrap_or(start_line),
              form.get("body").unwrap_or(""),
              structured?=@web_context.diff_selection(form).map(selection => {
                (diff_executor, selection)
              }),
            ),
          )
        }
      }
      @repository.with_repository_write(pool, root, actor, scope, (
        scope,
        git_dir,
      ) => {
        let mr = @collaboration.require_merge_request(pool, scope, number)
        match prepared {
          InlineComment(prepared) =>
            if form.get("submit_mode") == Some("pending") {
              pending_comment_id = Some(
                @collaboration.create_pending_merge_comment(
                  pool, scope, actor, mr, prepared,
                ),
              )
            } else {
              let created = @collaboration.create_prepared_merge_discussion(
                pool, scope, actor, mr, prepared,
              )
              discussion = Some(created)
              reply_id = Some(created)
            }
          Direct(Reply) => {
            guard discussion is Some(id) else {
              raise @domain.BadRequest(message="missing discussion")
            }
            reply_id = Some(
              @collaboration.reply_merge_discussion(
                pool,
                scope,
                actor,
                mr,
                id,
                form.get("body").unwrap_or(""),
              ),
            )
            let thread = @collaboration.merge_discussion(
              pool, scope, actor, mr, id,
            )
            reply_page = (thread.reply_count - 1L) / 50L + 1L
          }
          Direct(ResolveDiscussion | ReopenDiscussion) => {
            guard discussion is Some(id) else {
              raise @domain.BadRequest(message="missing discussion")
            }
            let state_version = @ids.DiscussionStateVersion::new(
              @web_context.positive_resource_number(
                form.get("state_version").unwrap_or(""),
              ),
            )
            @collaboration.set_merge_discussion_resolved(
              pool,
              scope,
              actor,
              mr,
              id,
              if action is Direct(ResolveDiscussion) {
                Resolve(state_version)
              } else {
                Reopen(state_version)
              },
            )
          }
          Direct(DeleteComment | RestoreComment) => {
            let comment = @web_context.positive_resource_number(
              form.get("comment").unwrap_or(""),
            )
            if discussion is Some(id) {
              reply_page = @collaboration.merge_discussion_comment_page(
                pool, scope, actor, mr, id, comment,
              )
              reply_id = Some(comment)
            }
            @collaboration.set_merge_comment_deleted(
              pool,
              scope,
              actor,
              mr,
              comment,
              @web_context.positive_resource_number(
                form.get("version").unwrap_or(""),
              ),
              action is Direct(DeleteComment),
            )
          }
          Direct(EditComment) => {
            let comment = @web_context.positive_resource_number(
              form.get("comment").unwrap_or(""),
            )
            if discussion is Some(id) {
              reply_page = @collaboration.merge_discussion_comment_page(
                pool, scope, actor, mr, id, comment,
              )
              reply_id = Some(comment)
            }
            @collaboration.edit_merge_comment(
              pool,
              scope,
              actor,
              mr,
              comment,
              @web_context.positive_resource_number(
                form.get("version").unwrap_or(""),
              ),
              form.get("body").unwrap_or(""),
            )
          }
          Direct(DeleteSourceBranch) =>
            @collaboration.delete_merged_source_branch(
              pool,
              scope,
              git_dir,
              actor,
              mr,
              expected_sha=form.get("head_sha").unwrap_or(""),
            )
          Direct(EditHeader | Retarget) => {
            let target = form.get("target").unwrap_or(mr.target)
            retargeted = target != mr.target ||
              action is Direct(Retarget) ||
              (
                form.get("original_target") is Some(original) &&
                target != original
              )
            if obsolete {
              raise @domain.StaleVersion(
                message="This form uses an obsolete code version. Reload the pull request and confirm the commit SHA.",
              )
            }
            let (expected, observed) = if retargeted {
              (form_edit_version(form), Some(form_retarget(form, req.query()))) catch {
                @domain.BadRequest(_) =>
                  raise @domain.StaleVersion(
                    message="Missing comparison version.",
                  )
                err => raise err
              }
            } else {
              (form_edit_version(form), None)
            }
            @collaboration.update_merge_request(
              pool,
              scope,
              git_dir,
              actor,
              mr,
              if action is Direct(EditHeader) {
                form.get("title").unwrap_or("")
              } else {
                mr.title
              },
              mr.description,
              target,
              expected,
              observed?,
            )
          }
          Direct(EditPendingComment) => {
            let id = @web_context.positive_resource_number(
              form.get("pending_comment").unwrap_or(""),
            )
            @collaboration.edit_pending_merge_comment(
              pool,
              scope,
              actor,
              mr,
              id,
              form.get("body").unwrap_or(""),
            )
            pending_comment_id = Some(id)
          }
          Direct(DiscardPendingComment) => {
            let id = @web_context.positive_resource_number(
              form.get("pending_comment").unwrap_or(""),
            )
            @collaboration.discard_pending_merge_comment(
              pool, scope, actor, mr, id,
            )
          }
          Direct(DiscardPendingReview) =>
            @collaboration.discard_pending_merge_review(pool, scope, actor, mr)
          Direct(EditBody) =>
            @collaboration.edit_merge_request(
              pool,
              scope,
              actor,
              mr,
              Edit(mr.title, form.get("description").unwrap_or("")),
              expected=form_edit_version(form),
            )
          Direct(RequestReview) => {
            let team_slug = form
              .get("team_slug")
              .map(s => s.trim().to_owned())
              .unwrap_or("")
            if !team_slug.is_empty() {
              @collaboration.request_merge_team_review(
                pool, actor, scope, mr, team_slug,
              )
            } else {
              @collaboration.request_merge_review(
                pool,
                actor,
                scope,
                mr,
                @domain.UserId::new(
                  @web_context.positive_resource_number(
                    form.get("reviewer").unwrap_or(""),
                  ),
                ),
              )
            }
          }
          Direct(RemoveReviewer) =>
            @collaboration.remove_merge_review_request(
              pool,
              actor,
              scope,
              mr,
              @domain.UserId::new(
                @web_context.positive_resource_number(
                  form.get("reviewer").unwrap_or(""),
                ),
              ),
            )
          Direct(SetAssignee) => {
            let value = form.get("assignee").unwrap_or("0")
            let assignee : @domain.UserId? = if value == "0" || value.is_empty() {
              None
            } else {
              Some(
                @domain.UserId::new(
                  @web_context.positive_resource_number(value),
                ),
              )
            }
            @collaboration.set_merge_assignee(pool, actor, scope, mr, assignee)
          }
          Direct(Dequeue) =>
            @collaboration.dequeue_merge(
              pool,
              scope,
              git_dir,
              actor,
              number,
              @web_context.positive_resource_number(
                form.get("queue_entry").unwrap_or(""),
              ),
            )
          Direct(Comment) =>
            @collaboration.submit_merge_comment(
              pool,
              actor,
              mr,
              form.get("body").unwrap_or(""),
            )
          Direct(Review) => {
            let body = form.get("body").unwrap_or("")
            let review : @collaboration.MergeReview = match
              form.get("decision").unwrap_or("") {
              "approved" => Approve(body)
              "changes_requested" => RequestChanges(body)
              "withdrawn" => Withdraw(body)
              "comment" => Comment(body)
              _ => raise @domain.BadRequest(message="invalid review decision")
            }
            @collaboration.submit_merge_review(
              pool,
              scope,
              git_dir,
              actor,
              number,
              form_review_range(form),
              review,
              target_sha?=form.get("target_sha"),
            )
          }
          Direct(ApproveChecks) => {
            require_check_authorization(mr, form)
            @collaboration.require_current_merge_comparison(pool, git_dir, mr)
            @collaboration.approve_merge_checks(pool, scope, git_dir, actor, mr)
          }
          Direct(Merge | JumpQueue) =>
            @collaboration.enqueue_merge(
              pool,
              scope,
              git_dir,
              actor,
              number,
              {
                range: form_review_range(form),
                edit_version: form_edit_version(form),
              },
              target_sha?=form.get("target_sha"),
              jump_queue=action is Direct(JumpQueue),
              authorize_queue_checks=true,
            )
          Direct(Ready | Reopen) => {
            let observed = Some(form_review_range(form)) catch {
              @domain.BadRequest(_) if action is Direct(Reopen) => None
              err => raise err
            }
            @collaboration.activate_merge_request_with_checks(
              pool,
              scope,
              git_dir,
              actor,
              mr,
              form_edit_version(form),
              if action is Direct(Reopen) {
                Reopen
              } else {
                MarkReady
              },
              observed,
              target_sha?=form.get("target_sha"),
            )
          }
          Direct(Close | Draft) =>
            @collaboration.edit_merge_request(
              pool,
              scope,
              actor,
              mr,
              if action is Direct(Close) {
                Close(git_dir)
              } else {
                Draft(git_dir)
              },
              expected=form_edit_version(form),
            )
        }
      })
    }) catch {
      @domain.Forbidden(message~) if action is Direct(Review | Comment) => {
        send_merge_detail(
          req,
          res,
          actor,
          scope,
          number,
          Some(message),
          Some(form.get("body").unwrap_or("")),
          None,
          "",
          form,
          403,
        ) catch {
          @domain.NotFound(_) => send_revoked_review_recovery()
          err => raise err
        }
        return
      }
      @domain.NotFound(_) as err if action is Direct(Review | Comment) => {
        if @repository.can_access_repository(
            pool,
            actor,
            scope.repo,
            @repository.Write,
          ) {
          raise err
        }
        send_merge_detail(
          req,
          res,
          actor,
          scope,
          number,
          Some(
            "Your repository write access changed, so this review could not be submitted.",
          ),
          Some(form.get("body").unwrap_or("")),
          None,
          "",
          form,
          403,
        ) catch {
          @domain.NotFound(_) => send_revoked_review_recovery()
          err => raise err
        }
        return
      }
      @collaboration.ObservationConflict(..) | @domain.StaleVersion(_) if retargeted => {
        send_merge_detail(
          req,
          res,
          actor,
          scope,
          number,
          Some(
            "The original comparison is missing or has changed. Refresh the pull request and review the current commits before changing the target.",
          ),
          None,
          None,
          "header",
          form,
          409,
        )
        return
      }
      @collaboration.ObservationConflict(message~, ..)
      | @domain.StaleVersion(message~) if action
        is Direct(Merge | JumpQueue | ApproveChecks | Review | Ready | Reopen) => {
        send_merge_detail(
          req,
          res,
          actor,
          scope,
          number,
          Some(message),
          if action is Direct(Review | Comment) {
            Some(form.get("body").unwrap_or(""))
          } else {
            None
          },
          None,
          "",
          form,
          409,
        )
        return
      }
      @domain.BadRequest(message~) | @gitops.Failure(message~) if action
        is Direct(
          Merge
          | JumpQueue
          | ApproveChecks
          | Review
          | Comment
          | Ready
          | Reopen,
        ) => {
        let review_body = if action is Direct(Review | Comment) {
          Some(form.get("body").unwrap_or(""))
        } else {
          None
        }
        send_merge_detail(
          req,
          res,
          actor,
          scope,
          number,
          Some(message),
          review_body,
          None,
          "",
          if action is Direct(Review | Comment) {
            form
          } else {
            Map([])
          },
          400,
        )
        return
      }
      @domain.BadRequest(message~) | @domain.StaleVersion(message~) if action
        is Direct(Reply | ResolveDiscussion | ReopenDiscussion) &&
        discussion is Some(id) => {
        let reply_body = if action is Direct(Reply) {
          Some(form.get("body").unwrap_or(""))
        } else {
          None
        }
        send_merge_detail(
          req,
          res,
          actor,
          scope,
          number,
          Some(message),
          None,
          Some((id, reply_body)),
          "",
          Map([]),
          400,
        )
        return
      }
      @domain.BadRequest(message~)
      | @domain.StaleVersion(message~)
      | @gitops.Failure(message~) if action
        is Direct(EditHeader | EditBody | Retarget) => {
        send_merge_detail(
          req,
          res,
          actor,
          scope,
          number,
          Some(message),
          None,
          None,
          if action is Direct(EditBody) {
            "body"
          } else {
            "header"
          },
          form,
          400,
        )
        return
      }
      @domain.BadRequest(message~) | @domain.StaleVersion(message~) as err if action
        is Direct(EditComment) => {
        let comment = Some(
          @web_context.positive_resource_number(
            form.get("comment").unwrap_or(""),
          ),
        ) catch {
          _ => None
        }
        let status = if err is @domain.StaleVersion(_) { 409 } else { 400 }
        send_merge_detail_with_edit(
          req,
          res,
          actor,
          scope,
          number,
          Some(message),
          None,
          discussion.map(id => (id, None)),
          "",
          Map([]),
          status,
          comment,
          Some(form.get("body").unwrap_or("")),
        )
        return
      }
      @domain.BadRequest(message~)
      | @domain.StaleVersion(message~)
      | @domain.Forbidden(message~)
      | @gitops.Failure(message~) as err if action is Direct(DeleteSourceBranch) => {
        let status = match err {
          @domain.Forbidden(_) => 403
          @domain.StaleVersion(_) => 409
          _ => 400
        }
        send_merge_detail(
          req,
          res,
          actor,
          scope,
          number,
          Some(message),
          None,
          None,
          "",
          Map([]),
          status,
        )
        return
      }
      @domain.BadRequest(message~) | @domain.StaleVersion(message~) if action
        is InlineComment(_) => inline_error = Some(message)
      err => raise err
    }
    if inline_error is Some(_) {
      let scope = @repository.repository_scope(pool, actor, repo)
      let base = "\{@web_ui.repo_link(repo)}/merge-requests/\{number}"
      let range = ReviewRange::of_form(form)
      let commit = form.get("commit").unwrap_or("")
      // Rebuild the immutable comparison with its original options and location.
      // Invalid or unavailable coordinates fall back to a visible recovery form.
      try {
        send_merge_detail(
          req,
          res,
          actor,
          scope,
          number,
          inline_error,
          None,
          None,
          "inline",
          form,
          400,
        )
        return
      } catch {
        @domain.BadRequest(_)
        | @domain.NotFound(_)
        | @gitops.Failure(_)
        | @gitops.DiffFailure(_) => ()
        err => raise err
      }
      res.send_html(
        @web_ui.layout(
          "Comment on code",
          assets,
          Html(b => {
            b <+
              "<div data-draft-actor=\"\{actor.id.to_string()}\"><a data-confirm-unstored-draft href=\"\{base}?tab=changes\{range.query()}&amp;commit=\{@web_context.url_escape_path(commit)}\">Back to changes</a><h1>Comment on code</h1>"
            b <+
              "\{render_inline_composer(actor, base, @web_context.request_form_token(req, "merge-requests"), Some(range), commit, form, inline_error)}</div>"
          }),
          current_user=Some(actor),
          navigation=@web_ui.RepositoryNavigation(
            scope.repo,
            "pull-detail",
            @identity.can_manage_team(pool, actor, scope.team_id),
          ),
        ),
        status=400,
        headers=@web_context.private_page_headers(),
      )
      return
    }
    let location = "\{@web_ui.repo_link(repo)}/merge-requests/\{number}" +
      (if discussion is Some(id) {
        let view = if req.query().get("tab") == Some("discussion") {
          "tab=discussion" + preserved_range(req.query()) + "&"
        } else if req.query().get("tab") == Some("changes") {
          "tab=changes" +
          preserved_range(req.query()) +
          req
          .query()
          .get("commit")
          .map(value => "&commit=" + @web_context.url_escape_path(value))
          .unwrap_or("") +
          form_or_query_diff_query(req, form) +
          "&"
        } else {
          ""
        }
        if reply_id is Some(reply) {
          "?\{view}discussion=\{id}&discussion_page=\{reply_page}&comment=\{reply}#comment-\{reply}"
        } else {
          "?\{view}discussion=\{id}#discussion-\{id}"
        }
      } else if pending_comment_id is Some(_) ||
        action
        is Direct(
          EditPendingComment
          | DiscardPendingComment
          | DiscardPendingReview,
        ) {
        let query = "?tab=changes" +
          preserved_range(req.query()) +
          req
          .query()
          .get("commit")
          .map(value => "&commit=" + @web_context.url_escape_path(value))
          .unwrap_or("") +
          form_or_query_diff_query(req, form)
        match pending_comment_id {
          Some(id) => "\{query}#pending-comment-\{id}"
          None => "\{query}#pending-review"
        }
      } else if action is Direct(ApproveChecks) {
        "?tab=checks\{ReviewRange::of_form(form).query()}#pr-checks"
      } else if action is Direct(EditHeader) || action is Direct(EditBody) {
        let tab = req.query().get("tab").unwrap_or("discussion")
        let query = if retargeted {
          "?tab=" + @web_context.url_escape_path(tab)
        } else {
          "?tab=" +
          @web_context.url_escape_path(tab) +
          preserved_range(req.query()) +
          req
          .query()
          .get("commit")
          .map(v => "&commit=" + @web_context.url_escape_path(v))
          .unwrap_or("")
        }
        query + (if action is Direct(EditBody) { "#pr-body" } else { "" })
      } else {
        ""
      })
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(location~),
    )
  })
  ctx.get("/:owner/:repo/merge-queue", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = @repository.repository_scope(
      pool,
      actor,
      @web_context.repo_param(req),
    )
    let branch = req.query().get("branch").unwrap_or("")
    let items = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      branch,
    )
    res.send_html(
      render_merge_queue(assets, actor, scope.repo, branch, items),
      headers=@web_context.private_page_headers(refresh=!items.is_empty()),
    )
  })
  ctx.get("/:owner/:repo/settings/branches", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let scope = @repository.repository_scope(
      pool,
      actor,
      @web_context.repo_param(req),
    )
    let rules = @collaboration.managed_branch_rules(pool, actor, scope)
    let status_apps = @collaboration.list_status_apps(pool, actor, scope)
    res.send_html(
      render_branch_rules(
        assets,
        actor,
        scope,
        rules,
        @web_context.request_form_token(req, "branch-rules"),
        status_apps~,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/:owner/:repo/settings/branches/apps", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let scope = @repository.repository_scope(pool, actor, repo)
    let form = @web_context.protected_form(req, "branch-rules")
    let csrf = @web_context.request_form_token(req, "branch-rules")
    try {
      let created = @collaboration.create_status_app(
        pool,
        scope,
        actor,
        form.get("slug").unwrap_or(""),
        form.get("name").unwrap_or(""),
      )
      let rules = @collaboration.managed_branch_rules(pool, actor, scope)
      let status_apps = @collaboration.list_status_apps(pool, actor, scope)
      res.send_html(
        render_branch_rules(
          assets,
          actor,
          scope,
          rules,
          csrf,
          status_apps~,
          created_app=Some(created),
        ),
        status=201,
        headers=@web_context.private_page_headers(),
      )
    } catch {
      @domain.BadRequest(message~) => {
        let rules = @collaboration.managed_branch_rules(pool, actor, scope)
        let status_apps = @collaboration.list_status_apps(pool, actor, scope)
        res.send_html(
          render_branch_rules(
            assets,
            actor,
            scope,
            rules,
            csrf,
            status_apps~,
            app_error=Some(message),
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
      }
      err => raise err
    }
  })
  ctx.post("/:owner/:repo/settings/branches/apps/:id/revoke", async fn(
    req,
    res,
  ) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let scope = @repository.repository_scope(pool, actor, repo)
    ignore(@web_context.protected_form(req, "branch-rules"))
    let app_id = @web_context.positive_resource_number(
      @web_context.required_param(req, "id", "status app"),
    )
    ignore(@collaboration.revoke_status_app(pool, scope, actor, app_id))
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{@web_ui.repo_link(repo)}/settings/branches#external-status-apps",
      ),
    )
  })
  ctx.post("/:owner/:repo/settings/branches", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let repo = @web_context.repo_param(req)
    let scope = @repository.repository_scope(pool, actor, repo)
    let form = @web_context.protected_form(req, "branch-rules")
    try {
      let approvals = match form.get("approvals").unwrap_or("1") {
        "0" => 0L
        "1" => 1L
        _ => raise @domain.BadRequest(message="invalid approval requirement")
      }
      @collaboration.change_branch_rule(
        pool,
        root,
        actor,
        scope,
        form.get("branch").unwrap_or(""),
        if form.get("action") == Some("remove") {
          Remove
        } else {
          Protect({
            approvals,
            allow_self_approval: form.get("allow_self_approval") == Some("on"),
            merge_queue: if form.get("merge_queue") == Some("on") {
              let defaults = @collaboration.MergeQueuePolicy::default()
              Set({
                merge_method: form
                .get("queue_merge_method")
                .unwrap_or(defaults.merge_method),
                build_concurrency: form
                .get("queue_build_concurrency")
                .map(@web_context.positive_resource_number)
                .map(@v1.Count::new)
                .unwrap_or(defaults.build_concurrency),
                timeout_minutes: form
                .get("queue_timeout_minutes")
                .map(@web_context.positive_resource_number)
                .map(@v1.Count::new)
                .unwrap_or(defaults.timeout_minutes),
                minimum_batch: form
                .get("queue_minimum_batch")
                .map(@web_context.positive_resource_number)
                .map(@v1.Count::new)
                .unwrap_or(defaults.minimum_batch),
                maximum_batch: form
                .get("queue_maximum_batch")
                .map(@web_context.positive_resource_number)
                .map(@v1.Count::new)
                .unwrap_or(defaults.maximum_batch),
                batch_wait_minutes: form
                .get("queue_batch_wait_minutes")
                .map(@web_context.positive_resource_number)
                .map(@v1.Count::new)
                .unwrap_or(defaults.batch_wait_minutes),
                only_passing: form.get("queue_only_passing") == Some("on"),
                queue_mode: match form.get("queue_mode") {
                  Some("batched") => Some("batched")
                  _ => None
                },
              })
            } else {
              Clear
            },
            checks: @domain.split_lines(form.get("checks").unwrap_or(""))
            .map(path => path.trim().to_owned())
            .filter(path => !path.is_empty())
            .map(@collaboration.parse_required_check),
          })
        },
        dismiss_stale_approvals?=form
          .get("dismiss_stale_approvals")
          .map(value => value == "true"),
        require_last_push_approval?=form
          .get("require_last_push_approval")
          .map(value => value == "true"),
        preserve_approvals_on_equivalent_rebase?=form
          .get("preserve_approvals_on_equivalent_rebase")
          .map(value => value == "true"),
        check_policy?=form.get("check_policy"),
      )
    } catch {
      @domain.BadRequest(message~) => {
        @repository.require_current_scope(pool, scope)
        @repository.authorize_repository(pool, actor, repo, @repository.Write)
        guard @identity.can_manage_team(pool, actor, scope.team_id) else {
          raise @domain.Forbidden(message="team owner or admin required")
        }
        res.send_html(
          render_branch_rules(
            assets,
            actor,
            scope,
            @collaboration.branch_rules(pool, scope),
            @web_context.request_form_token(req, "branch-rules"),
            error=Some(message),
            submitted=form,
            status_apps=@collaboration.list_status_apps(pool, actor, scope),
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{@web_ui.repo_link(repo)}/settings/branches",
      ),
    )
  })
})
