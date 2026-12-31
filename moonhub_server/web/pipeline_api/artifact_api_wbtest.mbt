///|
let artifact_http_workflow : String =
  #|name: Artifact acceptance
  #|on: workflow_dispatch
  #|jobs:
  #|  produce:
  #|    runs-on: self-hosted
  #|    steps:
  #|      - id: produce
  #|        run: echo produce
  #|  consume:
  #|    needs: produce
  #|    runs-on: self-hosted
  #|    steps:
  #|      - id: consume
  #|        run: echo consume

///|
async fn with_artifact_http(
  f : async (
    Int32,
    MachineServices,
    @database.Database,
    String,
    @protocol.Assignment,
    String,
  ) -> Unit,
  clock~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
  oidc~ : Bool = false,
  workflow~ : String = artifact_http_workflow,
  inputs~ : Map[String, Json] = Map([]),
  variables~ : Map[String, String] = Map([]),
) -> Unit {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    ignore(@test_support.workflow_commit(repo.git_dir(root), workflow))
    let listener = @moonback.listen(port=0)
    let oidc = if oidc {
      let path = root + "/oidc.json"
      @test_support.create_oidc_config(
        path,
        "http://127.0.0.1:" + listener.local_addr().port.to_int().to_string(),
      )
      Some(@oidc.OidcIssuer::load(path, allow_http=true))
    } else {
      None
    }
    let storage = @env.get_env_var("MOONHUB_TEST_S3_CONFIG").map(text => {
      @storage.Config::parse(@json.parse(text))
    })
    let c = test_services(pool, oidc?, storage?, clock~)
    let token = "a".repeat(64)
    ignore(
      c.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "artifacts",
        token,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    for name, value in variables {
      let _ = @runtime.save_variable(
        pool,
        @identity.active_user_by_name(pool, "alice"),
        repo,
        name,
        value,
        0L,
      )
    }
    ignore(
      @pipeline.create_run(
        pool,
        root,
        @identity.active_user_by_name(pool, "alice"),
        repo,
        "pipeline",
        ".github/workflows/build.yml",
        inputs=Some(@dispatch.DispatchInputs::decode(Json(inputs))),
      ),
    )
    let lease = "b".repeat(64)
    let assignment = c.runtime
      .claim(token, {
        environments: None,
        version: 1,
        runner_os: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "1".repeat(32),
        attempt_token: lease,
      })
      .unwrap()
    let dependencies : @moonback.Module = Module(ctx => {
      ctx.provide(@web_context.pipeline_coordinator_key, c.runtime)
      ctx.provide(@web_context.pipeline_results_key, c.results)
      ctx.provide(@web_context.pipeline_oidc_key, c.oidc)
      ctx.provide(@web_context.config_root, root)
    })
    let app = @moonback.App(
      Module(ctx => {
        ctx.use_(dependencies)
        ctx.use_(oidc_module)
        ctx.mount(
          "/-/runner-api/v1",
          App(
            Module(child => {
              child.use_(dependencies)
              child.use_(runner_api_module)
            }),
          ),
        )
        ctx.mount(
          "/twirp/github.actions.results.api.v1.ArtifactService",
          App(
            Module(child => {
              child.use_(dependencies)
              child.use_(artifact_rpc_module)
            }),
          ),
        )
        ctx.mount(
          "/twirp/github.actions.results.api.v1.CacheService",
          App(
            Module(child => {
              child.use_(dependencies)
              child.use_(cache_rpc_module)
            }),
          ),
        )
        ctx.mount(
          "/-/artifact-blobs",
          App(
            Module(child => {
              child.use_(dependencies)
              child.use_(artifact_blob_module)
            }),
          ),
        )
      }),
    )
    defer app.close()
    @async.with_task_group(group => {
      let server = group.spawn(() => app.serve(listener))
      defer server.cancel()
      f(listener.local_addr().port.to_int(), c, pool, root, assignment, lease)
    })
  })
}

///|
async test "artifact HTTP mounts validate credentials Twirp fields and Azure block operations" {
  with_artifact_http((port, c, pool, _, a, lease) => {
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let execution = "e".repeat(32)
    ignore(c.runtime.start(id, lease, 1, execution_id=execution))
    @async.with_task_group(group => {
      let heartbeat : @async.Task[Unit] = group.spawn(() => {
        for ;; {
          @async.sleep(5000)
          ignore(c.runtime.heartbeat(id, lease, 1))
        }
      })
      defer heartbeat.cancel()
      let origin = "http://127.0.0.1:\{port}"
      let (status, granted) = @http_test.runner_post_json(
        port,
        "/attempts/" + a.attempt_id + "/artifact-runtime",
        ToJson::to_json(@protocol.ArtifactRuntimeRequest::{
          version: 1,
          execution_id: execution,
          origin,
        }).stringify(),
        token=lease,
      )
      assert_eq(status, 200)
      let grant : @protocol.ArtifactRuntime = @json.from_json(granted)
      let client = @http.ClientConnection(origin)
      defer client.close()
      let endpoint = "/twirp/github.actions.results.api.v1.ArtifactService/"
      let request : Json = {
        "workflow_run_backend_id": a.run_id,
        "workflow_job_run_backend_id": a.attempt_id,
        "name": "http",
        "version": 4,
      }
      let bad = client
        ..request(Post, endpoint + "CreateArtifact", extra_headers={
          "Content-Type": "application/json",
          "Authorization": "Bearer " + lease,
        })
        ..write(@utf8.encode(request.stringify()))
        .end_request()
      assert_eq(bad.code, 401)
      assert_true(
        @json.parse(client.text.read_all()) is { "code": "unauthenticated", .. },
      )
      let response = client
        ..request(Post, endpoint + "CreateArtifact", extra_headers={
          "Content-Type": "application/json",
          "Authorization": "Bearer " + grant.token,
        })
        ..write(@utf8.encode(request.stringify()))
        .end_request()
      assert_eq(response.code, 200)
      guard @json.parse(client.text.read_all())
        is { "signed_upload_url": String(url), .. } else {
        fail("missing upload URL")
      }
      let path = url.strip_prefix(origin).unwrap().to_owned()
      let metrics = @db_test.measure_transfer(pool, archive=false, chunks => {
        let upload = client
          ..request(Put, path + "&comp=block&blockid=YQ%3D%3D")
          ..write(b"archive")
          .end_request()
        assert_eq(upload.code, 201)
        ignore(client.read_all())
        chunks.val += 1L
        let entries : Array[String] = ["<Latest>YQ==</Latest>"]
        for i = 1; i < 256; i = i + 1 {
          let block = "part" + i.to_string()
          let staged = client
            ..request(Put, path + "&comp=block&blockid=" + block)
            ..write(b"x")
            .end_request()
          assert_eq(staged.code, 201)
          ignore(client.read_all())
          chunks.val += 1L
          entries.push("<Latest>" + block + "</Latest>")
        }
        let commit = client
          ..request(Put, path + "&comp=blocklist")
          ..write(
            @utf8.encode(
              "<?xml version=\"1.0\" encoding=\"utf-8\"?><BlockList>" +
              entries.join("") +
              "</BlockList>",
            ),
          )
          .end_request()
        assert_eq(commit.code, 201)
        assert_true(commit.headers.get("etag") is Some(_))
        ignore(client.read_all())
      })
      if metrics is Some(m) {
        // Include the final block-list PUT. A heartbeat can be in flight at
        // either sample boundary, between the lock query and renewal.
        assert_eq(m.chunks, 256L)
        assert_eq(m.checks, 4L * (m.chunks + 1L))
        assert_true(m.locks <= 2L * (m.chunks + 1L) + m.renewals + 1L)
      }
      let oversized = client
        ..request(Put, path + "&comp=blocklist")
        ..write(@utf8.encode(" ".repeat(65537)))
        .end_request()
      assert_eq(oversized.code, 413)
      ignore(client.read_all())
    })
  })
}

///|
test "Azure block list parser rejects arbitrary XML and preserves block order" {
  assert_eq(
    artifact_block_list(
      "<BlockList>" + "<Latest>YQ==</Latest>".repeat(256) + "</BlockList>",
    ).length(),
    256,
  )
  assert_eq(
    artifact_block_list(
      "<?xml version=\"1.0\"?><BlockList><Latest>Yg==</Latest><Latest>YQ==</Latest></BlockList>",
    ),
    ["Yg==", "YQ=="],
  )
  for
    text in [
      "<BlockList><Latest>YQ==</Latest><Other/></BlockList>",
      "<!DOCTYPE x><BlockList></BlockList>",
      "<BlockList><Latest>&x;</Latest></BlockList>",
      "<BlockList><Latest>../bad</Latest></BlockList>",
      "<BlockList></BlockList>tail",
      "<BlockList>" + "<Latest>YQ==</Latest>".repeat(257) + "</BlockList>",
    ] {
    try ignore(artifact_block_list(text)) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid block list")
    }
  }
}

///|
// Network opt-in: run unmodified, pinned upstream v4 Actions against the actual
// HTTP service, with producer and consumer credentials from separate attempts.
async fn upstream_service_smoke(
  enabled : String,
  script_name : String,
  rerun~ : Bool = false,
) -> Unit {
  guard @env.get_env_vars().get(enabled) == Some("1") else { return }
  with_artifact_http((port, c, pool, repository_root, first, lease) => {
    let root = @fs.tmpdir(prefix="moonhub-artifact-upstream-")
    defer @fs.remove(root, recursive=true)
    let origin = "http://127.0.0.1:\{port}"
    let script = @fs.realpath("../scripts/" + script_name)
    let phases = if rerun {
      ["produce", "consume", "rerun"]
    } else {
      ["produce", "consume"]
    }
    for index, phase in phases {
      let token = match phase {
        "produce" => lease
        "consume" => "d".repeat(64)
        _ => "e".repeat(64)
      }
      let a = if phase == "produce" {
        first
      } else {
        c.runtime
        .claim("a".repeat(64), {
          environments: None,
          version: 1,
          runner_os: None,
          assignment_version: 20,
          capabilities: [
            "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
            "secrets", "reports", "containers",
          ],
          request_id: (index + 1).to_string().repeat(32),
          attempt_token: token,
        })
        .unwrap()
      }
      assert_eq(
        a.job.id,
        if phase == "produce" {
          "produce"
        } else {
          "consume"
        },
      )
      let attempt = @runtime.parse_attempt_id(a.attempt_id)
      let execution = @identity.random_hex(16)
      ignore(c.runtime.start(attempt, token, 1, execution_id=execution))
      let grant = c.results.artifact_runtime(attempt, token, {
        version: 1,
        execution_id: execution,
        origin,
      })
      let directory = root + "/" + phase
      @fs.mkdir(directory)
      @fs.mkdir(directory + "/workspace")
      @fs.mkdir(directory + "/temp")
      let config : Json = {
        "phase": phase,
        "token": grant.token,
        "workspace": directory + "/workspace",
        "temp": directory + "/temp",
        "repository": "alice/demo",
        "sha": a.commit_sha,
        "run_id": a.run_id,
        "attempt_id": a.attempt_id,
        "server": origin,
      }
      @fs.write_text(
        directory + "/config.json",
        config.stringify(),
        permission=0o600,
      )
      @async.with_task_group(group => {
        let heartbeat : @async.Task[Unit] = group.spawn(() => {
          for ;; {
            @async.sleep(5000)
            ignore(c.runtime.heartbeat(attempt, token, 1))
          }
        })
        defer heartbeat.cancel()
        let result = @async.with_timeout(180000, () => {
          @process.run(
            "node",
            [script, directory + "/config.json"],
            stdout=Collect,
            stderr=DuplicateStdout,
          )
        })
        let output = result.stdout_text()
        assert_eq(result.exit_code, 0, msg=output)
        assert_false(output.contains(grant.token))
        assert_false(output.contains("http://moonhub.localhost/"))
      })
      let failed = rerun && phase == "consume"
      let request : @protocol.StepRequest = {
        version: 1,
        step_id: a.job.id,
        report: Running,
      }
      ignore(c.runtime.update_step(attempt, token, request))
      ignore(
        c.runtime.update_step(attempt, token, {
          ..request,
          report: if failed {
            Finished(Failure(@protocol.StepExitCode::new(1)))
          } else {
            Finished(Success)
          },
        }),
      )
      ignore(
        c.runtime.complete(attempt, token, {
          version: 1,
          conclusion: if failed {
            "failure"
          } else {
            "success"
          },
          last_log_sequence: "0",
          outputs: Map([]),
        }),
      )
      if failed {
        let rerun = @pipeline.rerun_run(
          pool,
          repository_root,
          @identity.active_user_by_name(pool, "alice"),
          { owner: "alice", name: "demo", },
          @ids.RunNumber::parse(first.job.context.run_number.unwrap()),
          selection=FailedJobs,
        )
        assert_eq(rerun.run_attempt.to_string(), "2")
      }
    }
    let row = @db_test.ready_artifact_count(pool)
    assert_eq((row.count : Int64), 2L)
  })
}

///|
priv struct ArtifactTestWriter {
  controller : @io.BinaryWriterController
  blocked : @async.Semaphore
  bytes : @buffer.Buffer
  stall : Bool
}

///|
impl @io.BinaryWriter for ArtifactTestWriter

///|
impl @io.BinaryWriterImpl for ArtifactTestWriter with fn name(_) {
  "ArtifactTestWriter"
}

///|
impl @io.BinaryWriterImpl for ArtifactTestWriter with fn get_controller(self) {
  self.controller
}

///|
impl @io.BinaryWriterImpl for ArtifactTestWriter with fn flush_partial_data(_) {
  ()
}

///|
impl @io.BinaryWriterImpl for ArtifactTestWriter with fn raw_write_impl(
  self,
  data,
  offset~,
  len~,
) {
  if self.stall {
    self.blocked.acquire()
  }
  self.bytes.write_bytesview(data[offset:offset + len])
  len
}

///|
async test "artifact streams time out stalled writers and release transfer capacity" {
  let root = @fs.tmpdir(prefix="moonhub-artifact-stream-")
  defer @fs.remove(root, recursive=true)
  @fs.write_binary(root + "/zip", b"archive")
  let file = @fs.open(root + "/zip", mode=ReadOnly)
  defer file.close()
  let transfers = @async.Semaphore(1)
  let writer : ArtifactTestWriter = {
    controller: @io.BinaryWriterController(),
    blocked: @async.Semaphore(1, initial_value=0),
    bytes: @buffer.Buffer(),
    stall: true,
  }
  try
    with_artifact_transfer(transfers, () => (), _ => {
      @web_context.stream_artifact(
        () => file.read(),
        writer,
        () => (),
        timeout_ms=10,
      )
    })
  catch {
    @async.TimeoutError => ()
    err => raise err
  } noraise {
    _ => fail("stalled writer retained transfer capacity")
  }
  assert_true(transfers.try_acquire())
  transfers.release()
  assert_true(writer.bytes.is_empty())
}

///|
async test "artifact transfers bound queue waits and reauthorize before sending bytes" {
  let transfers = @async.Semaphore(1)
  transfers.acquire()
  let entered = Ref(false)
  try
    with_artifact_transfer(
      transfers,
      () => (),
      _ => entered.val = true,
      timeout_ms=10,
    )
  catch {
    @async.TimeoutError => ()
    err => raise err
  } noraise {
    _ => fail("unbounded transfer queue")
  }
  assert_false(entered.val)
  transfers.release()
  @async.with_task_group(group => {
    let started = @async.Semaphore(1, initial_value=0)
    let authorized = Ref(true)
    transfers.acquire()
    let waiter = group.spawn(async fn() -> Unit {
      started.release()
      try
        with_artifact_transfer(
          transfers,
          () => {
            if !authorized.val {
              raise @domain.Unauthorized(message="expired while queued")
            }
          },
          _ => entered.val = true,
        )
      catch {
        @domain.Unauthorized(_) => ()
        err => raise err
      } noraise {
        _ => fail("queued capability was not rechecked")
      }
    })
    // Hold the only slot until the request is waiting; then revoke it.
    started.acquire()
    @async.sleep(1)
    authorized.val = false
    transfers.release()
    waiter.wait()
  })
  assert_false(entered.val)
  assert_true(transfers.try_acquire())
  transfers.release()
}

///|
async test "artifact streams stop on authorization revocation before the next chunk" {
  let root = @fs.tmpdir(prefix="moonhub-artifact-revoke-stream-")
  defer @fs.remove(root, recursive=true)
  @fs.write_binary(root + "/zip", Bytes::make(65537, 0x61))
  let file = @fs.open(root + "/zip", mode=ReadOnly)
  defer file.close()
  let writer : ArtifactTestWriter = {
    controller: @io.BinaryWriterController(),
    blocked: @async.Semaphore(1),
    bytes: @buffer.Buffer(),
    stall: false,
  }
  let calls = Ref(0)
  try
    @web_context.stream_artifact(() => file.read(), writer, () => {
      calls.val += 1
      if calls.val > 1 {
        raise @domain.Unauthorized(message="revoked")
      }
    })
  catch {
    @domain.Unauthorized(_) => ()
    err => raise err
  } noraise {
    _ => fail("revoked stream continued")
  }
  assert_eq(writer.bytes.length(), 65536)
}

///|
async test "upstream Artifact v4 actions upload overwrite and download across jobs and failed-job reruns" {
  upstream_service_smoke(
    "MOONHUB_ARTIFACT_UPSTREAM",
    "artifact-upstream-smoke.mjs",
    rerun=true,
  )
}

///|
async test "upstream Cache v4 actions save in post and restore exact prefix and lookup hits across jobs" {
  upstream_service_smoke("MOONHUB_CACHE_UPSTREAM", "cache-upstream-smoke.mjs")
}

///|
async test "Cache HTTP authenticates RPCs handles single PUT replay and accepts Azure SDK sized blocks" {
  with_artifact_http((port, c, _, _, a, lease) => {
    let id = @runtime.parse_attempt_id(a.attempt_id)
    ignore(c.runtime.start(id, lease, 1, execution_id="e".repeat(32)))
    let origin = "http://127.0.0.1:\{port}"
    let grant = c.results.artifact_runtime(id, lease, {
      version: 1,
      execution_id: "e".repeat(32),
      origin,
    })
    let client = @http.ClientConnection(origin)
    defer client.close()
    let endpoint = "/twirp/github.actions.results.api.v1.CacheService/"
    let payload : Json = { "key": "http-cache", "version": "v1" }
    assert_eq(
      client
      ..request(Post, endpoint + "CreateCacheEntry", extra_headers={
        "Content-Type": "application/json",
        "Authorization": "Bearer " + lease,
      })
      ..write(@utf8.encode(payload.stringify()))
      .end_request().code,
      401,
    )
    ignore(client.read_all())
    let headers : Map[@http.CaseInsensitiveString, String] = {
      "Content-Type": "application/json",
      "Authorization": "Bearer " + grant.token,
    }
    assert_eq(
      client
      ..request(Post, endpoint + "CreateCacheEntry", extra_headers=headers)
      ..write(@utf8.encode(payload.stringify()))
      .end_request().code,
      200,
    )
    guard @json.parse(client.text.read_all())
      is { "signed_upload_url": String(url), .. } else {
      fail("missing upload capability")
    }
    let path = url.strip_prefix(origin).unwrap().to_owned()
    assert_eq(
      client..request(Put, path)..write(b"single-body").end_request().code,
      201,
    )
    ignore(client.read_all())
    assert_eq(
      client..request(Put, path)..write(b"single-body").end_request().code,
      201,
    )
    ignore(client.read_all())
    assert_eq(
      client
      ..request(
        Post,
        endpoint + "FinalizeCacheEntryUpload",
        extra_headers=headers,
      )
      ..write(
        @utf8.encode(
          "{\"key\":\"http-cache\",\"version\":\"v1\",\"size_bytes\":\"11\"}",
        ),
      )
      .end_request().code,
      200,
    )
    assert_true(@json.parse(client.text.read_all()) is { "ok": true, .. })
    assert_eq(
      client
      ..request(
        Post,
        endpoint + "GetCacheEntryDownloadURL",
        extra_headers=headers,
      )
      ..write(@utf8.encode(payload.stringify()))
      .end_request().code,
      200,
    )
    guard @json.parse(client.text.read_all())
      is { "signed_download_url": String(url), .. } else {
      fail("missing download capability")
    }
    assert_eq(
      client
      ..request(Get, url.strip_prefix(origin).unwrap().to_owned())
      .end_request().code,
      200,
    )
    assert_eq(client.text.read_all(), "single-body")
    let second : Json = { "key": "block-cache", "version": "v1" }
    assert_eq(
      client
      ..request(Post, endpoint + "CreateCacheEntry", extra_headers=headers)
      ..write(@utf8.encode(second.stringify()))
      .end_request().code,
      200,
    )
    guard @json.parse(client.text.read_all())
      is { "signed_upload_url": String(url), .. } else {
      fail("missing block capability")
    }
    let path = url.strip_prefix(origin).unwrap().to_owned()
    let large = Bytes::make(9 * 1024 * 1024, b'z')
    assert_eq(
      client
      ..request(Put, path + "&comp=block&blockid=YQ%3D%3D")
      ..write(large)
      .end_request().code,
      201,
    )
    ignore(client.read_all())
    assert_eq(
      client
      ..request(Put, path + "&comp=block&blockid=Yg%3D%3D")
      ..write(b"tail")
      .end_request().code,
      201,
    )
    ignore(client.read_all())
    assert_eq(
      client
      ..request(Put, path + "&comp=blocklist")
      ..write(
        @utf8.encode(
          "<BlockList><Latest>YQ==</Latest><Latest>Yg==</Latest></BlockList>",
        ),
      )
      .end_request().code,
      201,
    )
    ignore(client.read_all())
    let size = (9 * 1024 * 1024 + 4).to_string()
    let finalize : Json = {
      "key": "block-cache",
      "version": "v1",
      "size_bytes": size,
    }
    assert_eq(
      client
      ..request(
        Post,
        endpoint + "FinalizeCacheEntryUpload",
        extra_headers=headers,
      )
      ..write(@utf8.encode(finalize.stringify()))
      .end_request().code,
      200,
    )
    assert_true(@json.parse(client.text.read_all()) is { "ok": true, .. })
  })
}

///|
async test "artifact upload rejects an expired attempt with an otherwise valid capability" {
  let now = Ref(@env.now().reinterpret_as_int64())
  with_artifact_http(clock=() => now.val, (port, c, _, _, a, lease) => {
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let execution = "e".repeat(32)
    ignore(c.runtime.start(id, lease, 1, execution_id=execution))
    let origin = "http://127.0.0.1:\{port}"
    let grant = c.results.artifact_runtime(id, lease, {
      version: 1,
      execution_id: execution,
      origin,
    })
    let created = c.results.artifact_rpc(grant.token, "CreateArtifact", {
      "workflow_run_backend_id": a.run_id,
      "workflow_job_run_backend_id": a.attempt_id,
      "name": "expiry",
      "version": 4,
    })
    guard created is { "signed_upload_url": String(url), .. } else {
      fail("missing upload URL")
    }
    let client = @http.ClientConnection(origin)
    defer client.close()
    let path = url.strip_prefix(origin).unwrap().to_owned() +
      "&comp=block&blockid=YQ%3D%3D"
    now.val += @protocol.lease_ms - 1L
    assert_eq(client..request(Put, path)..write(b"x").end_request().code, 201)
    ignore(client.read_all())
    now.val += 1L
    assert_eq(client..request(Put, path)..write(b"y").end_request().code, 401)
    assert_true(
      @json.parse(client.text.read_all()) is { "code": "unauthenticated", .. },
    )
  })
}
