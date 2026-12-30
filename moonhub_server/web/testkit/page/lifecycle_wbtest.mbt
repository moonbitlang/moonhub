///|
async test "page fixtures isolate session cookies, metrics and configuration and close on success" {
  let closed = Ref(0)
  let previous : Ref[@http.Cookie?] = Ref(None)
  for root in ["first", "second"] {
    let feature = @moonback.Module(ctx => {
      assert_eq(ctx.require(@web_context.config_root), root)
      let metrics = ctx.require(@web_context.http_metrics_key)
      assert_eq(metrics.snapshot().total_requests, 0L)
      ctx.on_close(() => closed.val += 1)
      ctx.get("/-/private", (_, res) => res.send_void(status=204))
    })
    with_test_app(feature, repo_root=root, (port, _, sessions) => {
      if previous.val is Some(cookie) {
        let (response, _) = @http_test.http_get_path_with_cookie(
          port, "/-/private", cookie,
        )
        assert_eq(response.code, 303)
      }
      let (response, _) = @http_test.http_get_path_with_cookie(
        port,
        "/-/private",
        sessions.alice,
      )
      assert_eq(response.code, 204)
      previous.val = Some(sessions.alice)
    })
  }
  assert_eq(closed.val, 2)
}

///|
priv suberror FixtureFailure {
  ExpectedFailure
}

///|
async test "page fixtures close on callback failure and propagate the original error" {
  let closed = Ref(false)
  let feature = @moonback.Module(ctx => ctx.on_close(() => closed.val = true))
  try with_test_app(feature, (_, _, _) => raise ExpectedFailure) catch {
    ExpectedFailure => ()
    err => raise err
  } noraise {
    _ => fail("fixture swallowed callback error")
  }
  assert_true(closed.val)
}

///|
async test "page fixtures close when a running test is cancelled" {
  let closed = Ref(false)
  let ready = @async.Semaphore(1, initial_value=0)
  let blocked = @async.Semaphore(1, initial_value=0)
  let feature = @moonback.Module(ctx => ctx.on_close(() => closed.val = true))
  @async.with_task_group(group => {
    let task = group.spawn(() => {
      with_test_app(feature, (_, _, _) => {
        ready.release()
        blocked.acquire()
      })
    })
    ready.acquire()
    task.cancel()
  })
  assert_true(closed.val)
}

///|
async test "a page requesting an uninstalled service fails during initialization" {
  let feature = @moonback.Module(ctx => {
    ignore(ctx.require(@web_context.pipeline_coordinator_key))
  })
  try with_test_app(feature, (_, _, _) => fail("unexpected callback")) catch {
    @moonback.MissingDependency(name~) =>
      assert_eq(name, "moonhub.pipeline_coordinator")
    err => raise err
  } noraise {
    _ => fail("missing service accepted")
  }
}
