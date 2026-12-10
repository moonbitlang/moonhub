///|
/// Native credentials never fall back to live job credentials.
async fn native_release_access(
  pool : @database.Database,
  req : @moonback.Request,
  repo : @domain.RepoId,
) -> @releases.Access {
  let actor = api_actor(pool, req, "read")
  @releases.access(
    repo,
    Some(actor),
    recheck=write => {
      ignore(api_actor(pool, req, if write { "write" } else { "read" }))
    },
    can_trigger_workflows=() => {
      ignore(api_actor(pool, req, "execute")) catch {
        @domain.Forbidden(_) | @domain.Unauthorized(_) => return false
        err => raise err
      }
      true
    },
  )
}

///|
fn native_asset_json(asset : @releases.Asset) -> Json {
  {
    "id": asset.id.to_string(),
    "release_id": asset.release_id.to_string(),
    "name": asset.name,
    "label": asset.label,
    "size": asset.size.to_string(),
    "media_type": asset.media_type,
    "digest": asset.digest,
    "created_at": asset.created_at,
  }
}

///|
fn native_release_json(
  repo : @domain.RepoId,
  release : @releases.Release,
) -> Json {
  {
    "id": release.id.to_string(),
    "tag": release.tag,
    "commit_sha": release.commit_sha,
    "title": release.title,
    "body": release.body,
    "draft": release.draft,
    "prerelease": release.prerelease,
    "revision": release.revision.to_string(),
    "author": release.author,
    "created_at": release.created_at,
    "published_at": release.published_at
    .map(Json::string)
    .unwrap_or(Json::null()),
    "web_url": "/" + repo.path() + "/releases/" + release.id.to_string(),
    "assets": release.assets.map(native_asset_json),
  }
}

///|
fn native_response_handler(
  handler : async (@moonback.Request, @moonback.Responder) -> Unit,
) -> @moonback.Handler {
  (req, res) => {
    let committed = Ref(false)
    let tracked = @moonback.Responder((status, headers) => {
      let writer = res.respond(status~, headers~)
      committed.val = true
      writer
    })
    handler(req, tracked) catch {
      err => {
        guard !committed.val else { raise err }
        let (status, json) = api_error(err)
        res.send_json(json, status~, headers={
          "Cache-Control": "no-store",
          "Connection": "close",
        })
      }
    }
  }
}

///|
pub let native_releases_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let service = ctx.require(@web_context.release_service_key)
  let transfers = @async.Semaphore(2)
  ctx.get(
    "/repos/:owner/:repo/releases",
    api_handler(req => {
      let repo = @web_context.repo_param(req)
      let items = service.list(
        native_release_access(pool, req, repo),
        page=page(req).to_int(),
        per_page=number(req.query().get("per_page").unwrap_or("30")).to_int(),
      )
      { "items": items.map(r => native_release_json(repo, r)) }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/releases/:id",
    api_handler(req => {
      let repo = @web_context.repo_param(req)
      native_release_json(
        repo,
        service.get(native_release_access(pool, req, repo), release_id(req)),
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/releases",
    api_handler(req => {
      let repo = @web_context.repo_param(req)
      let access = native_release_access(pool, req, repo)
      let body = api_body(req, [
        "tag", "target", "title", "body", "draft", "prerelease", "latest",
      ])
      let tag = field(body, "tag")
      native_release_json(
        repo,
        service.create(
          access,
          tag,
          field(body, "target", fallback="HEAD"),
          field(body, "title", fallback=tag),
          field(body, "body", fallback=""),
          draft=release_bool(body, "draft", true),
          prerelease=release_bool(body, "prerelease", false),
          latest=release_bool(body, "latest", true),
        ),
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/releases/:id/publish",
    api_handler(req => {
      let repo = @web_context.repo_param(req)
      let access = native_release_access(pool, req, repo)
      let body = api_body(req, ["latest"])
      native_release_json(
        repo,
        service.edit(
          access,
          release_id(req),
          draft=false,
          latest=release_bool(body, "latest", true),
        ),
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/releases/:id/assets",
    native_response_handler((req, res) => {
      let repo = @web_context.repo_param(req)
      let access = native_release_access(pool, req, repo)
      let reader = req.body.reader(no_buffer=true)
      @async.with_timeout(30000, () => transfers.acquire())
      defer transfers.release()
      let asset = service.upload(
        access,
        release_id(req),
        req.query().get("name").unwrap_or(""),
        req.query().get("label").unwrap_or(""),
        req.headers
        .get("content-type")
        .map(v => v.to_owned())
        .unwrap_or("application/octet-stream"),
        () => reader.read_some(max_len=65536),
      )
      res.send_json(native_asset_json(asset), headers={
        "Cache-Control": "no-store",
      })
    }),
  )
})
