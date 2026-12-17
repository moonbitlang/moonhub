///|
fn mirror_response(mirror : @repository.PushMirror) -> @v1.Mirror raise {
  {
    id: @v1.ResourceId::new(mirror.id),
    version: @v1.Version::new(mirror.version),
    url: mirror.url,
    branch: Nullable(mirror.branch),
    active: mirror.active,
    force_push: mirror.force_push,
    prune: mirror.prune,
    public_key: mirror.public_key,
    fingerprints: @repository.mirror_host_fingerprints(mirror.host_keys),
    host_check: Nullable(
      mirror.host_check.map(check => {
        (
          { challenge: check.challenge, fingerprints: check.fingerprints, } :
          @v1.HostCheck)
      }),
    ),
    status: mirror.status,
    attempts: @v1.Count::new(mirror.attempts),
    error: mirror.error,
    last_success_at: Nullable(mirror.last_success_at.map(@dto.timestamp)),
    next_attempt_at: @dto.timestamp(mirror.next_attempt_at),
  }
}

///|
let mirrors_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let config = ctx.require(@web_context.config_mirror)
  let collection = "/repos/:owner/:repo/mirrors"
  let item = collection + "/:mirror"
  ctx.get(
    collection,
    api_handler(async fn(req) -> &ToJson {
      let (actor, can_write) = @identity.authenticate_account_reader(
        pool,
        api_bearer_token(req),
      )
      let mirrors = @repository.push_mirrors(
        pool,
        actor,
        @web_context.repo_param(req),
      )
      @v1.MirrorList::{ items: mirrors.map(mirror_response), can_write, }
    }),
  )
  for history in [false, true] {
    ctx.get(
      if history {
        item + "/history"
      } else {
        item
      },
      api_handler(async fn(req) -> &ToJson {
        let actor = api_actor(pool, req, "read")
        let repo = @web_context.repo_param(req)
        let id = @common.number(
          @web_context.required_param(req, "mirror", "mirror"),
        )
        let mirror = @repository.push_mirror(pool, actor, repo, id)
        if !history {
          return (mirror_response(mirror) : &ToJson)
        }
        let attempts = @repository.mirror_history(pool, actor, repo, id)
        @v1.ListResponse::{
          items: attempts.map(attempt => {
            (
              {
                status: attempt.status,
                error: attempt.error,
                started_at: @dto.timestamp(attempt.started_at),
                completed_at: Nullable(attempt.completed_at.map(@dto.timestamp)),
              } : @v1.MirrorAttempt)
          }),
        }
      }),
    )
  }
  for updating in [false, true] {
    ctx.post(
      if updating {
        item
      } else {
        collection
      },
      api_handler(async fn(req) -> &ToJson {
        let write_token = api_bearer_token(req)
        let actor = @identity.authenticate_access_token(
          pool, write_token, "write",
        )
        let repo = @web_context.repo_param(req)
        let allowed = ["url", "branch", "active", "force_push", "prune"]
        let current = if updating {
          allowed.push("version")
          let id = @common.number(
            @web_context.required_param(req, "mirror", "mirror"),
          )
          Some(@repository.push_mirror(pool, actor, repo, id))
        } else {
          ignore(@repository.require_mirror_manager(pool, actor, repo))
          None
        }
        let fields = api_body(req, allowed)
        // Partial updates must inherit fields from the client's exact version.
        // The save repeats this check under the mirror lock.
        if current is Some(saved) {
          guard @common.number(@common.field(fields, "version")) ==
            saved.version else {
            raise @domain.BadRequest(
              message="mirror changed or was removed; reload before saving",
            )
          }
          guard fields.length() > 1 else {
            raise @domain.BadRequest(
              message="at least one mirror setting required",
            )
          }
        }
        let change : @v1.Patch[String] = @v1.Patch::read(fields, "branch") catch {
          _ =>
            raise @domain.BadRequest(message="branch must be a string or null")
        }
        let branch = match change {
          Unchanged => current.bind(m => m.branch)
          Clear => None
          Set(name) => Some(name)
        }
        let id = @repository.save_push_mirror(
          pool,
          root,
          actor,
          repo,
          current.map(m => m.id).unwrap_or(0L),
          current.map(m => m.version).unwrap_or(0L),
          @common.field(fields, "url", fallback?=current.map(m => m.url)),
          @common.bool_field(
            fields,
            "active",
            current.map(m => m.active).unwrap_or(false),
          ),
          @common.bool_field(
            fields,
            "force_push",
            current.map(m => m.force_push).unwrap_or(false),
          ),
          @common.bool_field(
            fields,
            "prune",
            current.map(m => m.prune).unwrap_or(false),
          ),
          branch?,
          write_token~,
        )
        mirror_response(@repository.push_mirror(pool, actor, repo, id))
      }),
    )
  }
  for action in ["initialize-host", "confirm-host", "sync", "delete"] {
    ctx.post(
      item + "/" + action,
      api_handler(async fn(req) -> &ToJson {
        let write_token = api_bearer_token(req)
        let actor = @identity.authenticate_access_token(
          pool, write_token, "write",
        )
        let repo = @web_context.repo_param(req)
        ignore(@repository.require_mirror_manager(pool, actor, repo))
        let id = @common.number(
          @web_context.required_param(req, "mirror", "mirror"),
        )
        let body = api_body(
          req,
          if action == "confirm-host" {
            ["version", "challenge"]
          } else {
            ["version"]
          },
        )
        let version = @common.number(@common.field(body, "version"))
        match action {
          "initialize-host" =>
            @repository.initialize_mirror_host(
              pool,
              root,
              actor,
              repo,
              id,
              version,
              config,
              write_token~,
            )
          "confirm-host" =>
            @repository.confirm_mirror_host(
              pool,
              root,
              actor,
              repo,
              id,
              version,
              @common.field(body, "challenge"),
              write_token~,
            )
          _ =>
            @repository.push_mirror_action(
              pool,
              root,
              actor,
              repo,
              id,
              version,
              action,
              write_token~,
            )
        }
        if action == "delete" {
          (@v1.Acknowledgement::{ ok: true, } : &ToJson)
        } else {
          mirror_response(@repository.push_mirror(pool, actor, repo, id))
        }
      }),
    )
  }
})
