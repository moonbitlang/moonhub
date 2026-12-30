///|
let namespace_module : @moonback.Module = Module(ctx => {
  ctx.use_(teams_module)
  ctx.use_(namespaces_module)
})
