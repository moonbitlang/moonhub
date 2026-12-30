///|
let merge_pages : @moonback.Module = Module(ctx => {
  ctx.use_(@repo_test.diff_services)
  ctx.use_(merge_requests_module)
})
