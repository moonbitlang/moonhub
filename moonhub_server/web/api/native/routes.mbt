///|
/// Bound the entire JSON envelope before decoding any Markdown fields.
let markdown_request_limit : Int32 = @domain.MAX_MARKDOWN_SOURCE_BYTES

///|
let routes_module : @moonback.Module = Module(ctx => {
  ctx.add_middleware(@common.rest_error_middleware(native_response_handler))
  let diff_executor = ctx.require(@web_context.diff_executor_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let cas_service = ctx
    .resolve(@web_context.cas_service_key)
    .unwrap_or_else(() => @cas.Service::new(pool, root))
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
            GitWrite,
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
      let body : @v1.SetDependencyGrant = read_request(req)
      @runtime.save_dependency_grant(
        pool,
        actor,
        @web_context.repo_param(req),
        body.kind,
        body.target,
        body.reference,
        body.credential.unwrap_or(Nullable(None)).0,
        body.version.0,
        delete=body.delete.unwrap_or(false),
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
      let body : @v1.SetEnvironment = read_request(req)
      coordinator.save_deployment_environment(
        actor,
        @web_context.repo_param(req),
        @web_context.required_param(req, "environment", "environment"),
        body.version.0,
        body.reviewers.map(id => id.0),
        expected_environment_id?=body.environment_id.map(id => id.0),
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/environments/:environment/delete",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let body : @v1.DeleteEnvironment = read_request(req)
      coordinator.delete_deployment_environment(
        actor,
        @web_context.repo_param(req),
        @web_context.required_param(req, "environment", "environment"),
        body.version.0,
        expected_environment_id=body.environment_id.0,
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  for kind in ["variables", "secrets"] {
    ctx.post(
      "/repos/:owner/:repo/environments/:environment/" + kind + "/:name",
      api_handler(req => {
        let actor = api_actor(pool, req, "write")
        let body : @v1.SetEnvironmentValue = read_request(
          req,
          body_limit=327680,
        )
        @runtime.save_deployment_value(
          pool,
          actor,
          @web_context.repo_param(req),
          @web_context.required_param(req, "environment", "environment"),
          @web_context.required_param(req, "name", "name"),
          body.value.0,
          body.version.0,
          secret=kind == "secrets",
          expected_environment_id=body.environment_id.0,
        )
        @v1.Acknowledgement::{ ok: true, }
      }),
    )
  }
  ctx.post(
    "/repos/:owner/:repo/runs/:number/deployments/:job",
    api_handler(req => {
      let actor = api_actor(pool, req, "execute")
      let body : @v1.DeploymentReviewRequest = read_request(req)
      coordinator.review_deployment(
        actor,
        @web_context.repo_param(req),
        @v1.RunNumber::new(
          @common.number(@web_context.required_param(req, "number", "run")),
        ),
        @runtime.JobId::new(
          @common.number(@web_context.required_param(req, "job", "job")),
        ),
        body.environment_id.0,
        body.policy_version.0,
        body.decision,
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/dispatches",
    api_handler(req => {
      let actor = api_actor(pool, req, "execute")
      let body : @v1.RepositoryDispatch = read_request(req, body_limit=73728)
      @v1.EventResult::{
        event_id: @v1.ResourceId::new(
          @pipeline.dispatch_repository_event(
            pool,
            root,
            actor,
            @web_context.repo_param(req),
            body.event_type,
            body.client_payload.unwrap_or(Map([])),
            request_id=body.request_id.unwrap_or(""),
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
      let body : @v1.SetVariable = read_request(req, body_limit=327680)
      let variable = @runtime.save_variable(
        pool,
        actor,
        repo,
        name,
        body.value,
        body.version.0,
      )
      @dto.variable_response(variable)
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/variables/:variable/delete",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let body : @v1.VersionRequest = read_request(req)
      @runtime.delete_variable(
        pool,
        actor,
        @web_context.repo_param(req),
        @web_context.required_param(req, "variable", "variable"),
        body.version.0,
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
      let body : @v1.SetSecret = read_request(req, body_limit=128 * 1024)
      let secret = @runtime.save_secret(
        pool,
        root,
        actor,
        scope,
        name,
        body.value,
        body.branch,
        body.workflow,
        body.version.0,
      )
      @dto.secret_response(secret)
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/secrets/:secret/delete",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let body : @v1.VersionRequest = read_request(req)
      @runtime.delete_secret(
        pool,
        actor,
        @web_context.repo_param(req),
        @web_context.required_param(req, "secret", "secret"),
        body.version.0,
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
        req,
        @domain.MAX_ATTACHMENT_BYTES,
      )
      let image = @attachments.upload(
        pool,
        root,
        scope,
        actor,
        req.query().get("filename").unwrap_or("attachment"),
        bytes,
        cas=cas_service,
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
      let info = @identity.authenticate_access_token_summary(
        pool,
        api_bearer_token(req),
        "read",
      )
      @v1.CurrentUserResponse::{
        id: info.actor.id,
        username: info.actor.name_key,
        display_name: info.actor.display_name,
        token: Some({
          permissions: info.permissions,
          expires_at: @dto.timestamp(info.expires_at),
          repository: Nullable(None),
        }),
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
      let assignee = match req.query().get("assignee") {
        Some(value) if !value.trim().is_empty() => @common.number(value)
        _ => 0L
      }
      let rows = @collaboration.list_merge_requests(
        pool,
        scope,
        status,
        @common.page(req),
        assignee~,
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
      let body : @v1.CreateMergeRequest = read_request(
        req,
        reject_code_version=true,
        body_limit=markdown_request_limit,
      )
      @dto.mr_response(
        @commands.create_mr(
          pool,
          root,
          scope,
          actor,
          api_bearer_token(req),
          body,
          cas=cas_service,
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
      let rows = @collaboration.list_merge_activity(pool, mr, @common.page(req))
      let compact = @dto.compact_mr(
        mr,
        rows,
        @collaboration.merge_checks(pool, mr),
      )
      @v1.MergeRequestDetail::{
        mr: compact.mr,
        reviewers: @collaboration.review_requests(pool, actor, scope, mr),
        review_candidates: @collaboration.review_candidates(
          pool, actor, scope, mr,
        ).map(person => {
          (
            {
              id: @v1.ResourceId::new(person.id),
              username: person.name_key,
              display_name: person.display_name,
              token: None,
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
  for operation in ["diff", "commits"] {
    ctx.get(
      "/repos/:owner/:repo/mrs/:number/" + operation,
      api_handler(req => {
        let (actor, scope, _) = repository_api_actor(pool, req, "read")
        let mr = @collaboration.require_merge_request(
          pool,
          scope,
          @common.number(@web_context.required_param(req, "number", "MR")),
        )
        let query = req.query()
        let (reader, git_dir) = @repository.open_repository_read(
          pool,
          root,
          Some(actor),
          scope,
        )
        defer reader.close()
        let revision = if query.get("version") is Some(legacy) {
          guard ["base_sha", "head_sha", "target", "target_sha"].all(key => {
            query.get(key) is None
          }) else {
            raise @domain.BadRequest(message="ambiguous comparison coordinates")
          }
          @collaboration.legacy_merge_range(pool, mr, @common.number(legacy))
        } else {
          @commands.mr_range(
            git_dir,
            pool,
            mr,
            query.get("base_sha"),
            query.get("head_sha"),
            query.get("target"),
            query.get("target_sha"),
          )
        }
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
          source_sha=revision.source_sha,
          target_sha=revision.target_sha,
          target=revision.target_branch,
          base_sha=comparison.base_sha,
          head_sha=comparison.head_sha,
          commit=comparison.commit.map(c => c.hash),
          parent_count=comparison.parent_count,
        )
        if operation == "commits" {
          let content = @commands.mr_commits(
            git_dir,
            revision,
            comparison,
            @common.page(req),
          )
          ignore(repository_api_actor(pool, req, "read"))
          @repository.require_repository_read(pool, Some(actor), scope)
          return (@v1.DiffResponse::{ metadata, content, } : &ToJson)
        }
        if format == "structured" {
          let result = diff_executor.structured(
            git_dir,
            comparison.base_sha,
            comparison.head_sha,
            @web_context.structured_diff_options(req),
            page=@web_context.diff_page(req),
            file_id=req.query().get("file_id").unwrap_or(""),
            object_mode=RawObjects,
          )
          ignore(repository_api_actor(pool, req, "read"))
          @repository.require_repository_read(pool, Some(actor), scope)
          return (@v1.DiffResponse::{ metadata, content: result, } : &ToJson)
        }
        let patch = @gitops.merge_git(
          git_dir,
          [
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--find-renames",
            "--unified=3",
            "--no-color",
            comparison.base_sha,
            comparison.head_sha,
            "--",
          ],
          object_mode=RawObjects,
        )
        @repository.require_repository_read(pool, Some(actor), scope)
        (
          @v1.DiffResponse::{ metadata, content: @v1.PatchContent::{ patch, }, } :
          &ToJson)
      }),
    )
  }
  ctx.get(
    "/repos/:owner/:repo/mrs/:number/checks",
    api_handler(req => {
      let (actor, scope, _) = repository_api_actor(pool, req, "read")
      let (mr, checks, readiness) = @collaboration.observe_merge_checks(
        pool,
        actor,
        scope,
        @common.number(@web_context.required_param(req, "number", "MR")),
      )
      let annotations = @collaboration.current_merge_check_annotations(
        pool, scope, mr,
      )
      let deployments = @collaboration.current_merge_check_deployment_links(
        pool, scope, mr,
      )
      @dto.merge_checks_response(
        mr,
        checks,
        readiness,
        annotations~,
        deployments~,
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/mrs/:number/stack",
    api_handler(req => {
      let (_, scope, _) = repository_api_actor(pool, req, "read")
      let mr = @collaboration.require_merge_request(
        pool,
        scope,
        @common.number(@web_context.required_param(req, "number", "MR")),
      )
      @dto.merge_stack_response(@collaboration.merge_stack(pool, scope, mr))
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/mrs/:number/enqueue-stack",
    api_handler(req => {
      let actor = api_actor(pool, req, "merge")
      let scope = @repository.repository_scope(
        pool,
        actor,
        @web_context.repo_param(req),
      )
      let number = @common.number(
        @web_context.required_param(req, "number", "MR"),
      )
      let body : @v1.EnqueueMergeStack = read_request(req)
      let observed : Map[Int64, @collaboration.ObservedMerge] = Map([])
      for layer in body.layers {
        observed[layer.number.0] = {
          range: {
            head_sha: layer.sha.0.0,
            target: layer.target,
            merge_base_sha: layer.merge_base_sha.0.0,
            check_generation: layer.check_generation.0,
          },
          edit_version: layer.edit_version,
        }
      }
      let token = api_bearer_token(req)
      let queued = @repository.with_repository_write(pool, root, actor, scope, (
        scope,
        git_dir,
      ) => {
        @collaboration.enqueue_merge_stack(
          pool,
          scope,
          git_dir,
          actor,
          number,
          observed,
          merge_token=token,
          jump_queue=body.jump_queue.unwrap_or(false),
        )
      })
      @v1.ListResponse::{ items: queued.map(@dto.mr_response), }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/mrs/:number/:action",
    api_handler(req => {
      let action = @web_context.required_param(req, "action", "action")
      let permission = @commands.merge_action_permission(action)
      let actor = api_actor(pool, req, permission)
      let scope = @repository.repository_scope(
        pool,
        actor,
        @web_context.repo_param(req),
      )
      let body_limit = markdown_request_limit
      let id = @common.number(@web_context.required_param(req, "number", "MR"))
      let op : @commands.MergeAction = match action {
        "inline-comment" =>
          Inline(read_request(req, body_limit~, reject_code_version=true))
        "reply" =>
          Reply(read_request(req, body_limit~, reject_code_version=true))
        "resolve-discussion" =>
          Resolve(read_request(req, body_limit~, reject_code_version=true))
        "reopen-discussion" =>
          ReopenDiscussion(
            read_request(req, body_limit~, reject_code_version=true),
          )
        "edit" => Edit(read_request(req, body_limit~, reject_code_version=true))
        "dequeue" =>
          Dequeue(read_request(req, body_limit~, reject_code_version=true))
        "delete-comment" => DeleteComment(read_request(req, body_limit~))
        "restore-comment" => RestoreComment(read_request(req, body_limit~))
        "review" =>
          Review(read_request(req, body_limit~, reject_code_version=true))
        "comment" =>
          Comment(read_request(req, body_limit~, reject_code_version=true))
        "request-review" =>
          Invite(read_request(req, body_limit~, reject_code_version=true))
        "remove-reviewer" =>
          RemoveReviewer(
            read_request(req, body_limit~, reject_code_version=true),
          )
        "merge" =>
          Merge(read_request(req, body_limit~, reject_code_version=true))
        "jump-queue" =>
          Jump(read_request(req, body_limit~, reject_code_version=true))
        "approve-checks" =>
          ApproveChecks(
            read_request(req, body_limit~, reject_code_version=true),
          )
        "close" =>
          Close(read_request(req, body_limit~, reject_code_version=true))
        "reopen" =>
          Reopen(read_request(req, body_limit~, reject_code_version=true))
        "ready" =>
          Ready(read_request(req, body_limit~, reject_code_version=true))
        "draft" =>
          Draft(read_request(req, body_limit~, reject_code_version=true))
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
          cas=cas_service,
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
      let page = @common.page(req)
      let mine = assigned(req.query().get("assigned").unwrap_or(""))
      let query = req.query().get("q").unwrap_or("")
      match req.query().get("view").unwrap_or("full") {
        "compact" =>
          (
            @dto.page(
              @collaboration.list_issue_summaries(
                pool,
                scope,
                status,
                page,
                mine,
                actor.id,
                query,
              ),
              @dto.issue_summary,
            ) : &ToJson)
        "full" =>
          (
            @dto.page(
              @collaboration.list_issues(
                pool,
                scope,
                status,
                page,
                mine,
                actor.id,
                query,
              ),
              @dto.issue_response,
            ) : &ToJson)
        _ => raise @domain.BadRequest(message="invalid Issue view")
      }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/issues",
    api_handler(req => {
      let (actor, scope, bound) = repository_api_actor(pool, req, "write")
      let delegated_token = bound.map(_ => api_bearer_token(req))
      let body : @v1.CreateIssue = read_request(
        req,
        body_limit=if bound is None { markdown_request_limit } else { 65536 },
      )
      @dto.issue_response(
        @commands.create_issue(
          pool,
          root,
          scope,
          actor,
          body,
          delegated_token?,
          cas=cas_service,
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
        @v1.IssueNumber::new(
          @common.number(@web_context.required_param(req, "number", "Issue")),
        ),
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
      let body_limit = if bound is None {
        markdown_request_limit
      } else {
        65536
      }
      let op : @commands.IssueAction = match action {
        "edit" => Edit(read_request(req, body_limit~))
        "comment" => Comment(read_request(req, body_limit~))
        "close" => Close(read_request(req, body_limit~))
        "reopen" => Reopen(read_request(req, body_limit~))
        _ => raise @domain.BadRequest(message="unsupported Issue action")
      }
      @dto.issue_response(
        @commands.change_issue(
          pool,
          root,
          scope,
          actor,
          @v1.IssueNumber::new(id),
          op,
          delegated_token?,
          cas=cas_service,
        ),
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/runs",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let repo = @web_context.repo_param(req)
      let page = @common.page(req)
      match req.query().get("view").unwrap_or("full") {
        "compact" =>
          (
            @dto.page(
              @runtime.list_run_summaries(pool, actor, repo, page),
              @dto.run_summary,
            ) : &ToJson)
        "full" =>
          (
            @dto.page(
              @runtime.list_runs(pool, actor, repo, page~),
              @dto.run_response,
            ) : &ToJson)
        _ => raise @domain.BadRequest(message="invalid run view")
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/runs/:number",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let repo = @web_context.repo_param(req)
      let id = @v1.RunNumber::new(
        @common.number(@web_context.required_param(req, "number", "run")),
      )
      let environments = coordinator.job_environments(actor, repo, id)
      @v1.RunDetail::{
        run: @dto.run_response(@runtime.get_run(pool, actor, repo, id)),
        deployments: @runtime.job_deployments(pool, actor, repo, id),
        attempts: @runtime.run_attempts(pool, actor, repo, id).map(
          @dto.run_response,
        ),
        jobs: @runtime.list_jobs(pool, actor, repo, id).map(job => {
          @dto.job_detail(job, environments.get(job.job_key))
        }),
      }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/runs",
    api_handler(req => {
      let actor = api_actor(pool, req, "execute")
      // The inputs object may use 65535 bytes before the request wrapper.
      let body = @common.json_body(
        req,
        @dispatch.CreateRunRequest::fields(),
        preserve_number_repr=true,
        on_read?=req.ctx.get_userdata(@web_context.body_read_observer),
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
  ctx.get(
    "/repos/:owner/:repo/runs/:number/logs/:attempt",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      coordinator.read_log_page(
        actor,
        @web_context.repo_param(req),
        @v1.RunNumber::new(
          @common.number(@web_context.required_param(req, "number", "run")),
        ),
        @runtime.AttemptId::new(
          @common.number(@web_context.required_param(req, "attempt", "attempt")),
        ),
        after=@common.number(req.query().get("after").unwrap_or("0"), zero=true),
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/runs/:number/acceptance-reports",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let attempt_id = match req.query().get("attempt") {
        Some(raw) if !raw.is_empty() =>
          Some(@runtime.AttemptId::new(@common.number(raw)))
        _ => None
      }
      coordinator.read_acceptance_reports(
        actor,
        @web_context.repo_param(req),
        @v1.RunNumber::new(
          @common.number(@web_context.required_param(req, "number", "run")),
        ),
        attempt_id?,
      )
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/runs/:number/reports",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let attempt_id = match req.query().get("attempt") {
        Some(raw) if !raw.is_empty() =>
          Some(@runtime.AttemptId::new(@common.number(raw)))
        _ => None
      }
      coordinator.read_run_reports(
        actor,
        @web_context.repo_param(req),
        @v1.RunNumber::new(
          @common.number(@web_context.required_param(req, "number", "run")),
        ),
        attempt_id?,
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/runs/:number/:action",
    api_handler(req => {
      let actor = api_actor(pool, req, "execute")
      let action = @web_context.required_param(req, "action", "action")
      let failed_only = if action == "rerun" {
        let body : @v1.RerunRun = read_request(req)
        body.failed_only.unwrap_or(false)
      } else {
        let _ : @v1.EmptyRequest = read_request(req)
        false
      }
      let repo = @web_context.repo_param(req)
      let id = @v1.RunNumber::new(
        @common.number(@web_context.required_param(req, "number", "run")),
      )
      match @web_context.required_param(req, "action", "action") {
        "rerun" =>
          @dto.run_response(
            @pipeline.rerun_run(
              pool,
              root,
              actor,
              repo,
              id,
              selection=if failed_only { FailedJobs } else { AllJobs },
            ),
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
      let _ : @v1.EmptyRequest = read_request(req)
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
