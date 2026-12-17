///|
let routes_module : @moonback.Module = Module(ctx => {
  ctx.add_middleware(@common.rest_error_middleware(native_response_handler))
  let diff_executor = ctx.require(@web_context.diff_executor_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
  let git_binary = ctx.require(@web_context.git_hook_binary_key)
  for advertise in [true, false] {
    let handler : @moonback.Handler = (req, res) => {
      let bytes = try {
        let token = @common.authorization_token(
          req,
          ["bearer", "token"],
          "job Git bearer credential required",
          max_token=80,
        )
        guard token is Some(token) else {
          raise @domain.Unauthorized(
            message="job Git bearer credential required",
          )
        }
        ignore(
          coordinator.authenticate_job_api(
            token,
            @web_context.repo_param(req),
            "git:write",
          ),
        )
        if advertise {
          guard req.query().get("service") == Some("git-receive-pack") else {
            raise @domain.BadRequest(message="only receive-pack is supported")
          }
        } else {
          guard req.headers.get("content-type") ==
            Some("application/x-git-receive-pack-request") &&
            req.headers.get("content-encoding") is None else {
            raise @domain.BadRequest(
              message="Git receive-pack content required",
            )
          }
        }
        @pipeline.job_git_exchange(
          pool,
          coordinator,
          root,
          git_binary,
          @web_context.repo_param(req),
          token,
          if advertise {
            b""
          } else {
            @web_context.read_bounded_body(req, 67108864)
          },
          advertise,
        )
      } catch {
        err => {
          let (status, json) = api_error(err)
          res.send_json(json, status~, headers={
            "Cache-Control": "no-store",
            "Connection": "close",
          })
          return
        }
      }
      let writer = res.respond(status=200, headers={
        "Content-Type": if advertise {
          "application/x-git-receive-pack-advertisement"
        } else {
          "application/x-git-receive-pack-result"
        },
        "Cache-Control": "no-store",
        "Content-Length": bytes.length().to_string(),
      })
      writer.write(bytes)
    }
    if advertise {
      ctx.get("/repos/:owner/:repo/git/info/refs", handler)
    } else {
      ctx.post("/repos/:owner/:repo/git/git-receive-pack", handler)
    }
  }
  ctx.get(
    "/repos/:owner/:repo/dependency-grants",
    api_handler(req => @v1.ListResponse::{
      items: @runtime.dependency_grants(
        pool,
        api_actor(pool, req, "read"),
        @web_context.repo_param(req),
      ),
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/dependency-grants",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let body = api_body(req, [
        "kind", "target", "ref", "credential", "version", "delete",
      ])
      @runtime.save_dependency_grant(
        pool,
        actor,
        @web_context.repo_param(req),
        @common.field(body, "kind"),
        @common.field(body, "target"),
        @common.field(body, "ref"),
        match body.get("credential") {
          None | Some(Null) => None
          Some(String(value)) => Some(value)
          _ => raise @domain.BadRequest(message="credential must be a string")
        },
        @common.number(@common.field(body, "version"), zero=true),
        delete=@common.bool_field(body, "delete", false),
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/environments",
    api_handler(req => @v1.ListResponse::{
      items: @runtime.list_deployment_environments(
        pool,
        api_actor(pool, req, "read"),
        @web_context.repo_param(req),
      ).map(env => {
        let secrets = Map([])
        for name, version in env.secrets {
          secrets[name] = @v1.Version::new(version)
        }
        let variables : Array[@v1.EnvironmentVariable] = []
        for name, value in env.variables {
          variables.push({
            name,
            value,
            version: @v1.Version::new(env.variable_versions[name]),
          })
        }
        (
          {
            id: @v1.ResourceId::new(env.id),
            name: env.name,
            version: @v1.Version::new(env.version),
            reviewers: env.reviewer_users.map(user => {
              (
                { id: @v1.ResourceId::new(user.0), display_name: user.1, } :
                @v1.UserSummary)
            }),
            variables,
            secrets,
          } : @v1.DeploymentEnvironment)
      }),
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/environments/:environment",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let body = api_body(req, ["environment_id", "version", "reviewers"])
      let version = @common.number(@common.field(body, "version"), zero=true)
      let environment_id = if version == 0L && !body.contains("environment_id") {
        None
      } else {
        Some(@common.number(@common.field(body, "environment_id")))
      }
      let reviewers : Array[Int64] = match body.get("reviewers") {
        Some(Array(values)) =>
          values.map(value => {
            match value {
              String(value) => @common.number(value)
              Number(value, ..) if value > 0 &&
                value <= 9007199254740991.0 &&
                value.floor() == value => value.to_int64()
              _ =>
                raise @domain.BadRequest(
                  message="Reviewer IDs must be positive integers.",
                )
            }
          })
        _ =>
          raise @domain.BadRequest(
            message="reviewers must be an array of user IDs.",
          )
      }
      coordinator.save_deployment_environment(
        actor,
        @web_context.repo_param(req),
        @web_context.required_param(req, "environment", "environment"),
        version,
        reviewers,
        expected_environment_id?=environment_id,
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/environments/:environment/delete",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let body = api_body(req, ["environment_id", "version"])
      coordinator.delete_deployment_environment(
        actor,
        @web_context.repo_param(req),
        @web_context.required_param(req, "environment", "environment"),
        @common.number(@common.field(body, "version")),
        expected_environment_id=@common.number(
          @common.field(body, "environment_id"),
        ),
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  for kind in ["variables", "secrets"] {
    ctx.post(
      "/repos/:owner/:repo/environments/:environment/" + kind + "/:name",
      api_handler(req => {
        let actor = api_actor(pool, req, "write")
        let body = api_body(
          req,
          ["environment_id", "version", "value"],
          body_limit=327680,
        )
        @runtime.save_deployment_value(
          pool,
          actor,
          @web_context.repo_param(req),
          @web_context.required_param(req, "environment", "environment"),
          @web_context.required_param(req, "name", "name"),
          match body.get("value") {
            Some(Null) => None
            Some(String(value)) => Some(value)
            _ =>
              raise @domain.BadRequest(
                message="value must be a string, or null to delete.",
              )
          },
          @common.number(@common.field(body, "version"), zero=true),
          secret=kind == "secrets",
          expected_environment_id=@common.number(
            @common.field(body, "environment_id"),
          ),
        )
        @v1.Acknowledgement::{ ok: true, }
      }),
    )
  }
  ctx.post(
    "/repos/:owner/:repo/runs/:number/deployments/:job",
    api_handler(req => {
      let actor = api_actor(pool, req, "execute")
      let body = api_body(req, ["environment_id", "policy_version", "decision"])
      coordinator.review_deployment(
        actor,
        @web_context.repo_param(req),
        @common.number(@web_context.required_param(req, "number", "run")),
        @common.number(@web_context.required_param(req, "job", "job")),
        @common.number(@common.field(body, "environment_id")),
        @common.number(@common.field(body, "policy_version")),
        @common.field(body, "decision"),
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/dispatches",
    api_handler(req => {
      let actor = api_actor(pool, req, "execute")
      let body = api_body(
        req,
        ["event_type", "client_payload", "request_id"],
        body_limit=73728,
      )
      let payload = match body.get("client_payload") {
        None => Map([])
        Some(Object(values)) => values
        _ =>
          raise @domain.BadRequest(message="client_payload must be an object")
      }
      @v1.EventResult::{
        event_id: @v1.ResourceId::new(
          @pipeline.dispatch_repository_event(
            pool,
            root,
            actor,
            @web_context.repo_param(req),
            @common.field(body, "event_type"),
            payload,
            request_id=match body.get("request_id") {
              None => ""
              Some(String(value)) => value
              _ =>
                raise @domain.BadRequest(message="request_id must be a string")
            },
          ),
        ),
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/variables",
    api_handler(req => {
      let variables = @runtime.list_variables(
        pool,
        api_actor(pool, req, "read"),
        @web_context.repo_param(req),
      )
      @v1.ListResponse::{ items: variables.map(@dto.variable_response), }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/variables/:variable",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let repo = @web_context.repo_param(req)
      let name = @web_context.required_param(req, "variable", "variable").to_upper()
      let body = api_body(req, ["value", "version"], body_limit=327680)
      @runtime.save_variable(
        pool,
        actor,
        repo,
        name,
        @common.field(body, "value"),
        @common.number(@common.field(body, "version"), zero=true),
      )
      let variable = @runtime.list_variables(pool, actor, repo)
        .iter()
        .find_first(variable => variable.name == name)
      guard variable is Some(variable) else {
        raise @domain.NotFound(message="Variable changed. Reload its value.")
      }
      @dto.variable_response(variable)
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/variables/:variable/delete",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let body = api_body(req, ["version"])
      @runtime.delete_variable(
        pool,
        actor,
        @web_context.repo_param(req),
        @web_context.required_param(req, "variable", "variable"),
        @common.number(@common.field(body, "version")),
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/secrets",
    api_handler(req => {
      let secrets = @runtime.list_secrets(
        pool,
        api_actor(pool, req, "read"),
        @web_context.repo_param(req),
      )
      @v1.ListResponse::{ items: secrets.map(@dto.secret_response), }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/secrets/:secret",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let repo = @web_context.repo_param(req)
      let name = @web_context.required_param(req, "secret", "secret").to_upper()
      let scope = @repository.repository_scope(pool, actor, repo)
      let body = api_body(req, ["value", "branch", "workflow", "version"])
      @runtime.save_secret(
        pool,
        root,
        actor,
        scope,
        name,
        if body.contains("value") {
          Some(@common.field(body, "value"))
        } else {
          None
        },
        @common.field(body, "branch"),
        @common.field(body, "workflow"),
        @common.number(@common.field(body, "version"), zero=true),
      )
      let secret = @runtime.list_secrets(pool, actor, repo)
        .iter()
        .find_first(secret => secret.name == name)
      guard secret is Some(secret) else {
        raise @domain.NotFound(message="Secret changed. Reload its metadata.")
      }
      @dto.secret_response(secret)
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/secrets/:secret/delete",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let body = api_body(req, ["version"])
      @runtime.delete_secret(
        pool,
        actor,
        @web_context.repo_param(req),
        @web_context.required_param(req, "secret", "secret"),
        @common.number(@common.field(body, "version")),
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/attachments",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let scope = @repository.repository_scope(
        pool,
        actor,
        @web_context.repo_param(req),
      )
      @repository.authorize_repository(pool, actor, scope.repo, Write)
      let bytes = @web_context.read_bounded_body(
        req, @attachments.maximum_attachment_bytes,
      )
      let image = @attachments.upload(
        pool,
        root,
        scope,
        actor,
        req.query().get("filename").unwrap_or("attachment"),
        bytes,
      )
      @v1.Attachment::{
        id: image.id,
        url: image.url,
        filename: image.filename,
        markdown: @attachments.markdown(image),
        media_type: image.media_type,
        byte_size: @v1.Count::new(image.byte_size),
      }
    }),
  )
  ctx.get(
    "/user",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      @v1.CurrentUserResponse::{
        id: @v1.ResourceId::new(actor.id),
        username: actor.name_key,
        display_name: actor.display_name,
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/mrs",
    api_handler(req => {
      let (_, scope, _) = repository_api_actor(pool, req, "read")
      let status = req.query().get("status").unwrap_or("open")
      guard ["open", "closed", "merged"].contains(status) else {
        raise @domain.BadRequest(message="invalid MR status")
      }
      let rows = @collaboration.list_merge_requests(
        pool,
        scope,
        status,
        @common.page(req),
      )
      @dto.page(rows, @dto.mr_response)
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/mrs",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let scope = @repository.repository_scope(
        pool,
        actor,
        @web_context.repo_param(req),
      )
      let body = api_body(
        req,
        ["title", "description", "source", "target", "draft", "issue"],
        body_limit=@attachments.maximum_body_bytes,
      )
      @dto.mr_response(
        @commands.create_mr(
          pool,
          root,
          scope,
          actor,
          api_bearer_token(req),
          @commands.decode(body),
        ),
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/mrs/:number",
    api_handler(req => {
      let (actor, scope, _) = repository_api_actor(pool, req, "read")
      let mr = @collaboration.require_merge_request(
        pool,
        scope,
        @common.number(@web_context.required_param(req, "number", "MR")),
      )
      let source_sha = if mr.version == 0L {
        None
      } else {
        Some(
          @v1.CommitId::parse(
            @collaboration.merge_revision(pool, mr).source_sha,
          ),
        )
      }
      let rows = @collaboration.list_merge_activity(pool, mr, @common.page(req))
      let compact = @dto.compact_mr(
        mr,
        rows,
        @collaboration.merge_checks(pool, mr),
      )
      @v1.MergeRequestDetail::{
        mr: compact.mr,
        source_sha: Nullable(source_sha),
        reviewers: @collaboration.review_requests(pool, actor, scope, mr).map(person => {
          (
            {
              id: @v1.ResourceId::new(person.user_id),
              display_name: person.display_name,
              pending: person.pending,
              version: @v1.RevisionVersion::new(person.version),
            } : @v1.Reviewer)
        }),
        review_candidates: @collaboration.review_candidates(
          pool, actor, scope, mr,
        ).map(person => {
          (
            {
              id: @v1.ResourceId::new(person.id),
              username: person.name_key,
              display_name: person.display_name,
            } : @v1.CurrentUserResponse)
        }),
        checks: compact.checks,
        activity: compact.activity,
        has_more: compact.has_more,
        unresolved_discussions: @v1.Count::new(
          @collaboration.unresolved_merge_discussions(pool, scope, actor, mr),
        ),
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/mrs/:number/discussions",
    api_handler(req => {
      let (actor, scope, _) = repository_api_actor(pool, req, "read")
      let mr = @collaboration.require_merge_request(
        pool,
        scope,
        @common.number(@web_context.required_param(req, "number", "MR")),
      )
      let current_page = @common.page(req)
      if req.query().get("discussion") is Some(id) {
        let discussion = @collaboration.merge_discussion(
          pool,
          scope,
          actor,
          mr,
          @common.number(id),
          page=current_page,
        )
        (@dto.discussion_page(discussion, current_page) : &ToJson)
      } else {
        let rows = @collaboration.list_merge_discussions(
          pool,
          scope,
          actor,
          mr,
          current_page,
          filter=req.query().get("filter").unwrap_or("all"),
        )
        let result = @dto.page(rows, d => {
          @dto.discussion_response(d, preview=true)
        })
        (
          @v1.DiscussionList::{
            items: result.items,
            has_more: result.has_more,
            unresolved_count: @v1.Count::new(
              @collaboration.unresolved_merge_discussions(
                pool, scope, actor, mr,
              ),
            ),
          } : &ToJson)
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/mrs/:number/diff",
    api_handler(req => {
      let (actor, scope, _) = repository_api_actor(pool, req, "read")
      let mr = @collaboration.require_merge_request(
        pool,
        scope,
        @common.number(@web_context.required_param(req, "number", "MR")),
      )
      let selected = @common.number(
        req.query().get("version").unwrap_or(mr.version.to_string()),
      )
      let revision = @collaboration.merge_revision(pool, mr, version=selected)
      let (reader, git_dir) = @repository.open_repository_read(
        pool,
        root,
        Some(actor),
        scope,
      )
      defer reader.close()
      let comparison = @gitops.revision_comparison(
        git_dir,
        revision,
        req.query().get("commit").filter(value => !value.is_empty()),
      )
      let format = req.query().get("format").unwrap_or("patch")
      guard format == "patch" || format == "structured" else {
        raise @domain.BadRequest(message="invalid diff format")
      }
      let metadata = @dto.diff_metadata(
        revision.version,
        source_sha=revision.source_sha,
        target_sha=revision.target_sha,
        target=revision.target_branch,
        base_sha=comparison.base_sha,
        head_sha=comparison.head_sha,
        commit=comparison.commit.map(c => c.hash),
        parent_count=comparison.parent_count,
      )
      if format == "structured" {
        let result = diff_executor.structured(
          git_dir,
          comparison.base_sha,
          comparison.head_sha,
          @web_context.structured_diff_options(req),
          page=@web_context.diff_page(req),
          file_id=req.query().get("file_id").unwrap_or(""),
        )
        ignore(repository_api_actor(pool, req, "read"))
        @repository.require_repository_read(pool, Some(actor), scope)
        return (@v1.DiffResponse::{ metadata, content: result, } : &ToJson)
      }
      let patch = @gitops.merge_git(git_dir, [
        "diff",
        "--no-ext-diff",
        "--no-textconv",
        "--find-renames",
        "--unified=3",
        "--no-color",
        comparison.base_sha,
        comparison.head_sha,
        "--",
      ])
      @repository.require_repository_read(pool, Some(actor), scope)
      (
        @v1.DiffResponse::{ metadata, content: @v1.PatchContent::{ patch, }, } :
        &ToJson)
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/mrs/:number/checks",
    api_handler(req => {
      let (actor, scope, _) = repository_api_actor(pool, req, "read")
      let (version, checks, readiness) = @collaboration.observe_merge_checks(
        pool,
        actor,
        scope,
        @common.number(@web_context.required_param(req, "number", "MR")),
      )
      @dto.merge_checks_response(version, checks, readiness)
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/mrs/:number/:action",
    api_handler(req => {
      let action = @web_context.required_param(req, "action", "action")
      let permission = if action == "merge" || action == "jump-queue" {
        "merge"
      } else if action == "approve-checks" {
        "execute"
      } else {
        "write"
      }
      let actor = api_actor(pool, req, permission)
      let scope = @repository.repository_scope(
        pool,
        actor,
        @web_context.repo_param(req),
      )
      let body = api_body(
        req,
        match action {
          "inline-comment" =>
            [
              "version", "commit", "path", "side", "start_line", "end_line", "body",
              "document_id", "file_id", "hunk_id", "diff_page", "mode", "ignore_comments",
              "ignore_tests", "context_lines",
            ]
          "reply" => ["discussion", "body"]
          "resolve-discussion" | "reopen-discussion" =>
            ["discussion", "state_version"]
          "edit" => ["edit_version", "title", "description", "target"]
          "dequeue" => ["queue_entry"]
          "delete-comment" | "restore-comment" => ["version", "comment"]
          "review" => ["version", "decision", "body"]
          "comment" => ["version", "body"]
          "request-review" => ["version", "reviewer"]
          "merge" | "jump-queue" => ["version", "edit_version"]
          "approve-checks" => ["version"]
          "close" | "reopen" | "ready" | "draft" => ["edit_version"]
          _ => raise @domain.BadRequest(message="unsupported MR action")
        },
        body_limit=@attachments.maximum_body_bytes,
      )
      let id = @common.number(@web_context.required_param(req, "number", "MR"))
      let op : @commands.MergeAction = match action {
        "inline-comment" => Inline(@commands.decode(body))
        "reply" => Reply(@commands.decode(body))
        "resolve-discussion" => Resolve(@commands.decode(body))
        "reopen-discussion" => ReopenDiscussion(@commands.decode(body))
        "edit" => Edit(@commands.decode(body))
        "dequeue" => Dequeue(@commands.decode(body))
        "delete-comment" => DeleteComment(@commands.decode(body))
        "restore-comment" => RestoreComment(@commands.decode(body))
        "review" => Review(@commands.decode(body))
        "comment" => Comment(@commands.decode(body))
        "request-review" => Invite(@commands.decode(body))
        "merge" => Merge(@commands.decode(body))
        "jump-queue" => Jump(@commands.decode(body))
        "approve-checks" => ApproveChecks(@commands.decode(body))
        "close" => Close(@commands.decode(body))
        "reopen" => Reopen(@commands.decode(body))
        "ready" => Ready(@commands.decode(body))
        "draft" => Draft(@commands.decode(body))
        _ => raise @domain.BadRequest(message="unsupported MR action")
      }
      match
        @commands.change_mr(
          pool,
          root,
          scope,
          actor,
          api_bearer_token(req),
          id,
          diff_executor,
          op,
        ) {
        Updated(mr) => (@dto.mr_response(mr) : &ToJson)
        Created(d) =>
          (
            @v1.DiscussionCreated::{ discussion: @dto.discussion_response(d), } :
            &ToJson)
        Changed(d, reply_id) =>
          (
            @v1.DiscussionChanged::{
              discussion: @dto.discussion_response(d),
              reply_id: @dto.optional_id(reply_id),
            } : &ToJson)
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/issues",
    api_handler(req => {
      let (actor, scope, _) = repository_api_actor(pool, req, "read")
      let status = req.query().get("status").unwrap_or("open")
      guard ["open", "closed"].contains(status) else {
        raise @domain.BadRequest(message="invalid Issue status")
      }
      let rows = @collaboration.list_issues(
        pool,
        scope,
        status,
        @common.page(req),
        assigned(req.query().get("assigned").unwrap_or("")),
        actor.id,
        req.query().get("q").unwrap_or(""),
      )
      @dto.page(rows, @dto.issue_response)
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/issues",
    api_handler(req => {
      let (actor, scope, bound) = repository_api_actor(pool, req, "write")
      let delegated_token = bound.map(_ => api_bearer_token(req))
      let body = api_body(
        req,
        ["title", "description", "assignee"],
        body_limit=if bound is None {
          @attachments.maximum_body_bytes
        } else {
          65536
        },
      )
      @dto.issue_response(
        @commands.create_issue(
          pool,
          root,
          scope,
          actor,
          @commands.decode(body),
          delegated_token?,
        ),
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/issues/:number",
    api_handler(req => {
      let (_, scope, _) = repository_api_actor(pool, req, "read")
      let issue = @collaboration.require_issue(
        pool,
        scope,
        @common.number(@web_context.required_param(req, "number", "Issue")),
      )
      let rows = @collaboration.list_issue_activity(
        pool,
        issue,
        @common.page(req),
      )
      @dto.issue_detail(issue, rows)
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/issues/:number/:action",
    api_handler(req => {
      let (actor, scope, bound) = repository_api_actor(pool, req, "write")
      let delegated_token = bound.map(_ => api_bearer_token(req))
      let id = @common.number(
        @web_context.required_param(req, "number", "Issue"),
      )
      let action = @web_context.required_param(req, "action", "action")
      let body = api_body(
        req,
        match action {
          "edit" => ["edit_version", "title", "description", "assignee"]
          "comment" => ["body"]
          "close" | "reopen" => ["edit_version"]
          _ => raise @domain.BadRequest(message="unsupported Issue action")
        },
        body_limit=if bound is None {
          @attachments.maximum_body_bytes
        } else {
          65536
        },
      )
      let op : @commands.IssueAction = match action {
        "edit" => Edit(@commands.decode(body))
        "comment" => Comment(@commands.decode(body))
        "close" => Close(@commands.decode(body))
        "reopen" => Reopen(@commands.decode(body))
        _ => raise @domain.BadRequest(message="unsupported Issue action")
      }
      @dto.issue_response(
        @commands.change_issue(
          pool,
          root,
          scope,
          actor,
          id,
          op,
          delegated_token?,
        ),
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/runs",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      @dto.page(
        @runtime.list_runs(
          pool,
          actor,
          @web_context.repo_param(req),
          page=@common.page(req),
        ),
        @dto.run_response,
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/runs/:number",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let repo = @web_context.repo_param(req)
      let id = @common.number(@web_context.required_param(req, "number", "run"))
      let environments = coordinator.job_environments(actor, repo, id)
      @v1.RunDetail::{
        run: @dto.run_response(@runtime.get_run(pool, actor, repo, id)),
        deployments: @runtime.job_deployments(pool, actor, repo, id).map(
          @dto.deployment,
        ),
        attempts: @runtime.run_attempts(pool, actor, repo, id).map(
          @dto.run_response,
        ),
        jobs: @runtime.list_jobs(pool, actor, repo, id).map(job => {
          let j = @dto.job_response(job)
          @v1.JobDetail::{
            key: j.key,
            status: j.status,
            conclusion: j.conclusion,
            actual_conclusion: j.actual_conclusion,
            attempt_id: j.attempt_id,
            reused_from: j.reused_from,
            environment: Nullable(
              environments
              .get(job.job_key)
              .map(e => @v1.JobEnvironment::{
                name: e.name,
                selector: e.selector,
                architecture: e.architecture,
                image: e.image,
                labels: e.labels,
              }),
            ),
            scheduling_error: Nullable(
              if job.scheduling_error.is_empty() {
                None
              } else {
                Some(job.scheduling_error)
              },
            ),
          }
        }),
      }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/runs",
    api_handler(req => {
      let actor = api_actor(pool, req, "execute")
      // The inputs object may use 65535 bytes before the request wrapper.
      let body = api_body(
        req,
        @dispatch.CreateRunRequest::fields(),
        preserve_number_repr=true,
        body_limit=73728,
      )
      let run = @dispatch.CreateRunRequest::decode(Json(body)) catch {
        @dispatch.InvalidDispatch(message) => raise @domain.BadRequest(message~)
      }
      @dto.run_response(
        @pipeline.create_run(
          pool,
          root,
          actor,
          @web_context.repo_param(req),
          run.branch,
          run.workflow,
          inputs=run.inputs,
          jobs=run.jobs,
          runner_group=run.runner_group,
        ),
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/runs/:number/:action",
    api_handler(req => {
      let actor = api_actor(pool, req, "execute")
      let action = @web_context.required_param(req, "action", "action")
      let body = api_body(
        req,
        if action == "rerun" {
          ["failed_only"]
        } else {
          []
        },
      )
      let failed_only = match body.get("failed_only") {
        None => false
        Some(True) => true
        Some(False) => false
        _ => raise @domain.BadRequest(message="failed_only must be a boolean")
      }
      let repo = @web_context.repo_param(req)
      let id = @common.number(@web_context.required_param(req, "number", "run"))
      match @web_context.required_param(req, "action", "action") {
        "rerun" =>
          @dto.run_response(
            @pipeline.rerun_run(pool, root, actor, repo, id, failed_only~),
          )
        "cancel" => {
          coordinator.cancel_run(actor, repo, id)
          @dto.run_response(@runtime.get_run(pool, actor, repo, id))
        }
        _ => raise @domain.BadRequest(message="unsupported CI action")
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/runs/:number/logs/:attempt",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let logs = coordinator.read_log_page(
        actor,
        @web_context.repo_param(req),
        @common.number(@web_context.required_param(req, "number", "run")),
        @common.number(@web_context.required_param(req, "attempt", "attempt")),
        after=@common.number(req.query().get("after").unwrap_or("0"), zero=true),
      )
      @dto.log_page(logs)
    }),
  )
  ctx.get(
    "/inbox",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let rows = @collaboration.inbox_items(
        pool,
        actor,
        req.query().get("filter").unwrap_or("unread"),
        @common.page(req),
      )
      @dto.inbox_page(
        rows,
        @collaboration.unread_notification_count(pool, actor),
      )
    }),
  )
  ctx.post(
    "/inbox/:number/read",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      ignore(api_body(req, []))
      let item = @collaboration.mark_notification_read(
        pool,
        actor,
        @common.number(
          @web_context.required_param(req, "number", "notification"),
        ),
      )
      @v1.NotificationLink::{ url: item.url(), }
    }),
  )
})

///|
fn assigned(value : String) -> Bool raise {
  guard ["", "me"].contains(value) else {
    raise @domain.BadRequest(message="assigned must be me")
  }
  value == "me"
}
