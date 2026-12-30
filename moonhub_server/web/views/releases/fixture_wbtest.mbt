///|
let release_pages : @moonback.Module = Module(ctx => {
  ctx.use_(@repo_test.release_service)
  ctx.use_(releases_module)
})
