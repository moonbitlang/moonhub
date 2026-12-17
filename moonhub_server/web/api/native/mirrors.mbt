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
        let (id, version, url, branch, active, force_push, prune) = if updating {
          let id = @common.number(
            @web_context.required_param(req, "mirror", "mirror"),
          )
          let saved = @repository.push_mirror(pool, actor, repo, id)
          let input : @v1.EditMirror = read_request(req)
          // Inherit settings from the observed version. Save checks it again under lock.
          guard input.version.0 == saved.version else {
            raise @domain.BadRequest(
              message="mirror changed or was removed; reload before saving",
            )
          }
          (
            saved.id,
            saved.version,
            input.url.unwrap_or(saved.url),
            input.branch.unwrap_or(Nullable(saved.branch)).0,
            input.active.unwrap_or(saved.active),
            input.force_push.unwrap_or(saved.force_push),
            input.prune.unwrap_or(saved.prune),
          )
        } else {
          ignore(@repository.require_mirror_manager(pool, actor, repo))
          let input : @v1.CreateMirror = read_request(req)
          (
            0L,
            0L,
            input.url,
            input.branch.bind(b => b.0),
            input.active.unwrap_or(false),
            input.force_push.unwrap_or(false),
            input.prune.unwrap_or(false),
          )
        }
        let id = @repository.save_push_mirror(
          pool,
          root,
          actor,
          repo,
          id,
          version,
          url,
          active,
          force_push,
          prune,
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
        let (version, challenge) = if action == "confirm-host" {
          let body : @v1.ConfirmMirrorHost = read_request(req)
          (body.version.0, body.challenge)
        } else {
          let body : @v1.VersionRequest = read_request(req)
          (body.version.0, "")
        }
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
              challenge,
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
