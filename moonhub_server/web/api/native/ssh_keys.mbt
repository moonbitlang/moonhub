///|
let ssh_keys_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  ctx.get(
    "/user/ssh-keys",
    api_handler(req => {
      let actor = api_actor(pool, req, "ssh")
      @v1.ListResponse::{
        items: @ssh.user_ssh_keys(pool, actor).map(@dto.ssh_key_response),
      }
    }),
  )
  ctx.post(
    "/user/ssh-keys",
    api_handler(req => {
      ignore(api_actor(pool, req, "ssh"))
      let body = api_body(req, ["title", "public_key"])
      let title = @common.field(body, "title").trim().to_owned()
      let key = @ssh.parse_ssh_public_key(@common.field(body, "public_key"))
      // Body reads can suspend while the caller's credential is revoked.
      let actor = api_actor(pool, req, "ssh")
      let id = @ssh.add_ssh_key(pool, actor, title, key)
      @v1.KeyCreated::{
        id: @v1.ResourceId::new(id),
        title,
        fingerprint: key.fingerprint,
      }
    }),
  )
  ctx.post(
    "/user/ssh-keys/:id/revoke",
    api_handler(req => {
      ignore(api_actor(pool, req, "ssh"))
      let id = @common.number(@web_context.required_param(req, "id", "SSH key"))
      ignore(api_body(req, [], body_limit=1024))
      let actor = api_actor(pool, req, "ssh")
      @ssh.revoke_own_ssh_key(pool, actor, id)
      @v1.KeyRevoked::{ id: @v1.ResourceId::new(id), revoked: true, }
    }),
  )
})
