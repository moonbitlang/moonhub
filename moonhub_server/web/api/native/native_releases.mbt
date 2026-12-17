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
fn native_asset_response(asset : @releases.Asset) -> @v1.ReleaseAsset raise {
  {
    id: @v1.ResourceId::new(asset.id),
    release_id: @v1.ResourceId::new(asset.release_id),
    name: asset.name,
    label: asset.label,
    size: @v1.Count::new(asset.size),
    media_type: asset.media_type,
    digest: asset.digest,
    created_at: @dto.timestamp(asset.created_at),
  }
}

///|
fn native_release_response(
  repo : @domain.RepoId,
  release : @releases.Release,
) -> @v1.Release raise {
  {
    id: @v1.ResourceId::new(release.id),
    tag: release.tag,
    commit_sha: @v1.CommitId::parse(release.commit_sha),
    title: release.title,
    body: release.body,
    draft: release.draft,
    prerelease: release.prerelease,
    revision: @v1.Version::new(release.revision),
    author: release.author,
    created_at: @dto.timestamp(release.created_at),
    published_at: Nullable(release.published_at.map(@dto.timestamp)),
    web_url: "/" + repo.path() + "/releases/" + release.id.to_string(),
    assets: release.assets.map(native_asset_response),
  }
}

///|
fn native_response_handler(
  handler : async (@moonback.Request, @moonback.Responder) -> Unit,
) -> @moonback.Handler {
  @common.response_handler(handler, api_error)
}

///|
let native_releases_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let service = ctx.require(@web_context.release_service_key)
  let transfers = @async.Semaphore(2)
  ctx.get(
    "/repos/:owner/:repo/releases",
    api_handler(req => {
      let repo = @web_context.repo_param(req)
      let access = native_release_access(pool, req, repo)
      let (page, per_page) = @common.pagination(req)
      let items = service.list(access, page~, per_page~, lookahead=true)
      @v1.PageResponse::{
        items: items[:Int32::min(per_page, items.length())].map(r => {
          native_release_response(repo, r)
        }),
        has_more: items.length() > per_page,
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/releases/:id",
    api_handler(req => {
      let repo = @web_context.repo_param(req)
      native_release_response(
        repo,
        service.get(
          native_release_access(pool, req, repo),
          @common.resource_id(req, "release"),
        ),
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
      let tag = @common.field(body, "tag")
      native_release_response(
        repo,
        service.create(
          access,
          tag,
          @common.field(body, "target", fallback="HEAD"),
          @common.field(body, "title", fallback=tag),
          @common.field(body, "body", fallback=""),
          draft=@common.bool_field(body, "draft", true),
          prerelease=@common.bool_field(body, "prerelease", false),
          latest=@common.bool_field(body, "latest", true),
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
      native_release_response(
        repo,
        service.edit(
          access,
          @common.resource_id(req, "release"),
          draft=false,
          latest=@common.bool_field(body, "latest", true),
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
        @common.resource_id(req, "release"),
        req.query().get("name").unwrap_or(""),
        req.query().get("label").unwrap_or(""),
        req.headers
        .get("content-type")
        .map(v => v.to_owned())
        .unwrap_or("application/octet-stream"),
        () => reader.read_some(max_len=65536),
      )
      res.send_json(ToJson::to_json(native_asset_response(asset)), headers={
        "Cache-Control": "no-store",
      })
    }),
  )
})
