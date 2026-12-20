///|
fn artifact_directory(root : String, key : String) -> String {
  root + "/.pipeline-artifacts/" + key
}

///|
async fn artifact_test_text(blob : @results.ArtifactBlob) -> String {
  let bytes : Array[Byte] = []
  blob.with_reader(reader => {
    while reader.read() is Some(chunk) {
      bytes.append(chunk.to_array())
    }
  })
  @utf8.decode(Bytes::from_array(bytes))
}

///|
fn artifact_test_request(
  assignment : @protocol.Assignment,
  fields : Map[String, Json],
) -> Json {
  let request = fields.copy()
  request["workflow_run_backend_id"] = Json::string(assignment.run_id)
  request["workflow_job_run_backend_id"] = Json::string(assignment.attempt_id)
  Json::object(request)
}

///|
fn artifact_test_string(value : Json, name : String) -> String raise {
  guard value is Object(fields) && fields.get(name) is Some(String(value)) else {
    fail("missing artifact response field: " + name)
  }
  value
}

///|
fn artifact_test_url(value : Json, field : String) -> (Int64, String) raise {
  let url = artifact_test_string(value, field)
  let (path, sig) = url.split_once("?sig=").unwrap()
  (
    @protocol.parse_decimal(path.split("/").last().unwrap().to_owned()).unwrap(),
    sig.to_owned(),
  )
}

///|
async fn artifact_test_start(
  c : PipelineFixture,
) -> (@protocol.Assignment, @protocol.ArtifactRuntime) {
  let assignment = c.runtime.claim(provider_secret, claim_request()).unwrap()
  let id = @runtime.parse_attempt_id(assignment.attempt_id)
  ignore(c.runtime.start(id, attempt_secret, 1, execution_id="e".repeat(32)))
  let grant = c.results.artifact_runtime(id, attempt_secret, {
    version: 1,
    execution_id: "e".repeat(32),
    origin: "https://moonhub.example",
  })
  (assignment, grant)
}

///|
async test "artifact blocks retry without leaking files and finalize verifies archive bytes" {
  with_protocol_fixture((c, pool, root, _, _, _) => {
    let (a, grant) = artifact_test_start(c)
    let request = artifact_test_request(a, { "name": "bundle", "version": 4 })
    let created = c.results.artifact_rpc(grant.token, "CreateArtifact", request)
    let (id, sig) = artifact_test_url(created, "signed_upload_url")
    let list = artifact_test_request(a, {})
    assert_eq(c.results.artifact_rpc(grant.token, "ListArtifacts", list), {
      "artifacts": [],
    })
    let key : String = pool.with_client(client => {
      client
      .query_one("SELECT storage_key FROM pipeline_artifact WHERE id=?", params=[
        id,
      ])
      .get_name("storage_key")
    })
    let directory = artifact_directory(root, key)
    c.results.stage_artifact_block(root, id, sig, "YQ==", b"old")
    c.results.stage_artifact_block(root, id, sig, "YQ==", b"abc")
    assert_eq(@fs.readdir(directory).length(), 1)
    c.results.stage_artifact_block(root, id, sig, "Yg==", b"def")
    // Failure to open the assembled archive must not strand the record in assembling.
    @fs.rename(directory, directory + "-offline")
    try
      c.results.commit_artifact_blocks(root, id, sig, ["Yg==", "YQ=="])
    catch {
      _ => ()
    } noraise {
      _ => fail("commit succeeded without its data directory")
    }
    assert_eq(
      pool.with_client(client => {
        (
          client
          .query_one("SELECT state FROM pipeline_artifact WHERE id=?", params=[
            id,
          ])
          .get_name("state") : String)
      }),
      "pending",
    )
    @fs.rename(directory + "-offline", directory)
    c.results.commit_artifact_blocks(root, id, sig, ["Yg==", "YQ=="])
    // A lost response can replay the commit safely; reordered bytes cannot.
    c.results.commit_artifact_blocks(root, id, sig, ["Yg==", "YQ=="])
    try
      c.results.commit_artifact_blocks(root, id, sig, ["YQ==", "Yg=="])
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("changed a committed archive")
    }
    let hash = "sha256:" +
      @crypto.bytes_to_hex_string(@crypto.sha256(b"defabc"))
    let finalize = artifact_test_request(a, {
      "name": "bundle",
      "size": "6",
      "hash": hash,
    })
    try
      ignore(
        c.results.artifact_rpc(
          grant.token,
          "FinalizeArtifact",
          artifact_test_request(a, {
            "name": "bundle",
            "size": "6",
            "hash": "sha256:incorrect",
          }),
        ),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted incorrect digest")
    }
    assert_eq(
      c.results.artifact_rpc(grant.token, "FinalizeArtifact", finalize),
      { "ok": true, "artifact_id": id.to_string() },
    )
    assert_eq(
      c.results.artifact_rpc(grant.token, "FinalizeArtifact", finalize),
      { "ok": true, "artifact_id": id.to_string() },
    )
    let listed = c.results.artifact_rpc(grant.token, "ListArtifacts", list)
    guard listed is { "artifacts": [artifact], .. } else {
      fail("artifact not listed")
    }
    assert_eq(artifact_test_string(artifact, "digest"), hash)
    assert_eq(artifact_test_string(artifact, "database_id"), id.to_string())
    assert_eq(
      c.results.artifact_rpc(
        grant.token,
        "ListArtifacts",
        artifact_test_request(a, { "name_filter": "absent" }),
      ),
      { "artifacts": [] },
    )
    let (_, read_sig) = artifact_test_url(
      c.results.artifact_rpc(
        grant.token,
        "GetSignedArtifactURL",
        artifact_test_request(a, { "name": "bundle" }),
      ),
      "signed_url",
    )
    let blob = c.results.artifact_blob(root, id, read_sig)
    assert_eq(artifact_test_text(blob), "defabc")
    try c.results.authorize_artifact_blob(id, read_sig, "write") catch {
      @domain.Unauthorized(message~) =>
        assert_eq(message, "artifact capability expired or invalid")
      err => raise err
    } noraise {
      _ => fail("download capability permitted upload")
    }
    try c.results.authorize_artifact_blob(id, sig, "read") catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("upload capability permitted download")
    }
    let reader = @identity.active_user_by_name(pool, "alice")
    let user_blob = c.results.user_artifact(
      root,
      reader,
      protocol_repo,
      @ids.RunId::parse(a.run_id),
      id,
    )
    assert_eq(user_blob.id, blob.id)
    assert_eq(user_blob.digest, blob.digest)
    assert_eq(artifact_test_text(user_blob), artifact_test_text(blob))
    try
      ignore(
        c.results.user_artifact(
          root,
          @identity.active_user_by_name(pool, "bob"),
          protocol_repo,
          @ids.RunId::parse(a.run_id),
          id,
        ),
      )
    catch {
      @domain.NotFound(_) => ()
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("unauthorized browser download")
    }
    ignore(
      c.results.artifact_rpc(
        grant.token,
        "DeleteArtifact",
        artifact_test_request(a, { "name": "bundle" }),
      ),
    )
    try ignore(c.results.artifact_blob(root, id, read_sig)) catch {
      @domain.Forbidden(message~) =>
        assert_eq(message, "artifact capability scope mismatch")
      err => raise err
    } noraise {
      _ => fail("deleted artifact remained readable")
    }
    ignore(c.results.artifact_rpc(grant.token, "CreateArtifact", request))
    c.results.cleanup_artifacts(root)
    assert_false(@fs.exists(directory))
  })
}

///|
async test "artifact runtime credentials are execution fenced and separate from lease credentials" {
  with_protocol_fixture((c, pool, _, _, provider, clock) => {
    let (a, grant) = artifact_test_start(c)
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let request = artifact_test_request(a, {})
    for token in [provider_secret, attempt_secret, grant.token + "x"] {
      try
        ignore(c.results.artifact_rpc(token, "ListArtifacts", request))
      catch {
        @domain.Unauthorized(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted invalid runtime credential")
      }
    }
    try
      ignore(
        c.results.artifact_runtime(id, attempt_secret, {
          version: 1,
          execution_id: "f".repeat(32),
          origin: "https://moonhub.example",
        }),
      )
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("another execution minted artifact credential")
    }
    try
      ignore(
        c.results.artifact_rpc(grant.token, "ListArtifacts", {
          "workflow_run_backend_id": "999",
          "workflow_job_run_backend_id": a.attempt_id,
        }),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("cross-run metadata access")
    }
    try
      ignore(
        c.results.artifact_rpc(grant.token, "ListArtifacts", {
          "workflow_run_backend_id": a.run_id,
          "workflow_job_run_backend_id": "999",
        }),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("forged runtime job")
    }
    pool.with_client(client => {
      assert_eq(
        (
          client
          .query_one("SELECT token_hash FROM pipeline_artifact_runtime")
          .get_name("token_hash") : String),
        @identity.hash_token(grant.token),
      )
      assert_false(
        client
        .query_one("SELECT token_hash FROM pipeline_artifact_runtime")
        .get_name("token_hash") ==
        grant.token,
      )
    })
    c.runtime.revoke_provider(
      @identity.active_user_by_name(pool, "admin"),
      provider.id,
    )
    try
      ignore(c.results.artifact_rpc(grant.token, "ListArtifacts", request))
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("revoked provider retained artifact access")
    }
    clock.val += 3600001L
    try
      ignore(c.results.artifact_rpc(grant.token, "ListArtifacts", request))
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("expired artifact runtime")
    }
  })
}

///|
async test "later jobs download same-run artifacts while old credentials and other runs cannot" {
  with_protocol_fixture(workflow=dag_workflow, (c, pool, root, _, _, _) => {
    let (build, grant) = artifact_test_start(c)
    let (id, sig) = artifact_test_url(
      c.results.artifact_rpc(
        grant.token,
        "CreateArtifact",
        artifact_test_request(build, { "name": "cross-job", "version": 4 }),
      ),
      "signed_upload_url",
    )
    c.results.stage_artifact_block(root, id, sig, "YQ==", b"zip")
    c.results.commit_artifact_blocks(root, id, sig, ["YQ=="])
    let hash = "sha256:" + @crypto.bytes_to_hex_string(@crypto.sha256(b"zip"))
    ignore(
      c.results.artifact_rpc(
        grant.token,
        "FinalizeArtifact",
        artifact_test_request(build, {
          "name": "cross-job",
          "size": "3",
          "hash": hash,
        }),
      ),
    )
    let attempt = @runtime.parse_attempt_id(build.attempt_id)
    ignore(
      c.runtime.update_step(attempt, attempt_secret, {
        version: 1,
        step_id: "build",
        report: Running,
      }),
    )
    ignore(
      c.runtime.update_step(attempt, attempt_secret, {
        version: 1,
        step_id: "build",
        report: Finished(Success),
      }),
    )
    ignore(c.runtime.complete(attempt, attempt_secret, completion()))
    try
      ignore(
        c.results.artifact_rpc(
          grant.token,
          "ListArtifacts",
          artifact_test_request(build, {}),
        ),
      )
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("completed producer retained access")
    }
    let next = c.runtime
      .claim(provider_secret, claim_request(id="2", secret="d".repeat(64)))
      .unwrap()
    let next_id = @runtime.parse_attempt_id(next.attempt_id)
    ignore(
      c.runtime.start(next_id, "d".repeat(64), 1, execution_id="f".repeat(32)),
    )
    let consumer = c.results.artifact_runtime(next_id, "d".repeat(64), {
      version: 1,
      execution_id: "f".repeat(32),
      origin: "https://moonhub.example",
    })
    guard c.results.artifact_rpc(
        consumer.token,
        "ListArtifacts",
        artifact_test_request(next, {}),
      )
      is { "artifacts": [_], .. } else {
      fail("cross-job list failed")
    }
    let (_, read_sig) = artifact_test_url(
      c.results.artifact_rpc(
        consumer.token,
        "GetSignedArtifactURL",
        artifact_test_request(build, { "name": "cross-job" }),
      ),
      "signed_url",
    )
    assert_eq(
      artifact_test_text(c.results.artifact_blob(root, id, read_sig)),
      "zip",
    )
    // A second provider can execute an unrelated run concurrently.
    let other_run = create_run(
      pool,
      root,
      @identity.active_user_by_name(pool, "alice"),
      protocol_repo,
      "pipeline",
      ".github/workflows/build.yml",
    )
    let other_provider = "9".repeat(64)
    ignore(
      c.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "other-artifact",
        other_provider,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    let other = c.runtime
      .claim(other_provider, claim_request(id="3", secret="c".repeat(64)))
      .unwrap()
    assert_eq(other.run_id, other_run.id.to_string())
    let other_id = @runtime.parse_attempt_id(other.attempt_id)
    ignore(
      c.runtime.start(other_id, "c".repeat(64), 1, execution_id="1".repeat(32)),
    )
    let unrelated = c.results.artifact_runtime(other_id, "c".repeat(64), {
      version: 1,
      execution_id: "1".repeat(32),
      origin: "https://moonhub.example",
    })
    assert_eq(
      c.results.artifact_rpc(
        unrelated.token,
        "ListArtifacts",
        artifact_test_request(other, {}),
      ),
      { "artifacts": [] },
    )
    try
      ignore(
        c.results.artifact_rpc(
          unrelated.token,
          "GetSignedArtifactURL",
          artifact_test_request(build, { "name": "cross-job" }),
        ),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("unrelated run downloaded artifact")
    }
  })
}

///|
async fn upload_rerun_fixture_artifact(
  c : PipelineFixture,
  root : String,
  assignment : @protocol.Assignment,
  grant : @protocol.ArtifactRuntime,
  name : String,
  contents : Bytes,
) -> Int64 {
  let (id, sig) = artifact_test_url(
    c.results.artifact_rpc(
      grant.token,
      "CreateArtifact",
      artifact_test_request(assignment, { "name": name, "version": 4 }),
    ),
    "signed_upload_url",
  )
  c.results.stage_artifact_block(root, id, sig, "YQ==", contents)
  c.results.commit_artifact_blocks(root, id, sig, ["YQ=="])
  let digest = "sha256:" + @crypto.bytes_to_hex_string(@crypto.sha256(contents))
  assert_eq(
    c.results.artifact_rpc(
      grant.token,
      "FinalizeArtifact",
      artifact_test_request(assignment, {
        "name": name,
        "size": contents.length().to_string(),
        "hash": digest,
      }),
    ),
    { "ok": true, "artifact_id": id.to_string() },
  )
  id
}

///|
async test "failed-only reruns can read artifacts from reused successful jobs" {
  with_protocol_fixture(
    (c, pool, root, run, _, _) => {
      let (build, build_runtime) = artifact_test_start(c)
      let build_id = @runtime.parse_attempt_id(build.attempt_id)
      let artifact_id = upload_rerun_fixture_artifact(
        c, root, build, build_runtime, "goldens", b"goldens",
      )
      for step in build.job.steps {
        ignore(
          c.runtime.update_step(build_id, attempt_secret, {
            version: 1,
            step_id: step.id,
            report: Running,
          }),
        )
        ignore(
          c.runtime.update_step(build_id, attempt_secret, {
            version: 1,
            step_id: step.id,
            report: Finished(Success),
          }),
        )
      }
      ignore(c.runtime.complete(build_id, attempt_secret, completion()))

      let failed = c.runtime
        .claim(provider_secret, claim_request(id="2", secret="c".repeat(64)))
        .unwrap()
      assert_eq(failed.job.id, "test")
      let failed_id = @runtime.parse_attempt_id(failed.attempt_id)
      ignore(
        c.runtime.start(
          failed_id,
          "c".repeat(64),
          1,
          execution_id="1".repeat(32),
        ),
      )
      let failed_runtime = c.results.artifact_runtime(
        failed_id,
        "c".repeat(64),
        {
          version: 1,
          execution_id: "1".repeat(32),
          origin: "https://moonhub.example",
        },
      )
      ignore(
        upload_rerun_fixture_artifact(
          c, root, failed, failed_runtime, "diagnostics", b"failed",
        ),
      )
      ignore(
        complete_output_job(
          c,
          failed,
          "c".repeat(64),
          Map([]),
          conclusion="failure",
        ),
      )
      let actor = @identity.active_user_by_name(pool, "alice")
      let rerun = rerun_run(
        pool,
        root,
        actor,
        protocol_repo,
        run.number,
        selection=FailedJobs,
      )
      let retry = c.runtime
        .claim(provider_secret, claim_request(id="3", secret="d".repeat(64)))
        .unwrap()
      assert_eq(retry.job.id, "test")
      let retry_id = @runtime.parse_attempt_id(retry.attempt_id)
      ignore(
        c.runtime.start(
          retry_id,
          "d".repeat(64),
          1,
          execution_id="1".repeat(32),
        ),
      )
      let runtime = c.results.artifact_runtime(retry_id, "d".repeat(64), {
        version: 1,
        execution_id: "1".repeat(32),
        origin: "https://moonhub.example",
      })
      let listed = c.results.artifact_rpc(
        runtime.token,
        "ListArtifacts",
        artifact_test_request(retry, {}),
      )
      guard listed is { "artifacts": [artifact], .. } else {
        fail("rerun did not list reused artifact")
      }
      assert_eq(
        artifact_test_string(artifact, "database_id"),
        artifact_id.to_string(),
      )
      assert_eq(
        artifact_test_string(artifact, "workflow_run_backend_id"),
        retry.run_id,
      )
      assert_eq(
        artifact_test_string(artifact, "workflow_job_run_backend_id"),
        build.attempt_id,
      )
      let download : Json = {
        "workflow_run_backend_id": retry.run_id,
        "workflow_job_run_backend_id": build.attempt_id,
        "name": "goldens",
      }
      let replacement_id = upload_rerun_fixture_artifact(
        c, root, retry, runtime, "goldens", b"new goldens",
      )
      let replacement = artifact_test_request(retry, { "name": "goldens" })
      for
        (request, id, text) in [
          (download, artifact_id, "goldens"),
          (replacement, replacement_id, "new goldens"),
        ] {
        let (signed_id, sig) = artifact_test_url(
          c.results.artifact_rpc(runtime.token, "GetSignedArtifactURL", request),
          "signed_url",
        )
        assert_eq(signed_id, id)
        assert_eq(
          artifact_test_text(c.results.artifact_blob(root, id, sig)),
          text,
        )
      }
      try
        ignore(
          c.results.artifact_rpc(runtime.token, "DeleteArtifact", download),
        )
      catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("rerun deleted the original artifact")
      }
      assert_eq(
        c.results.artifact_rpc(runtime.token, "DeleteArtifact", replacement),
        { "ok": true, "artifact_id": replacement_id.to_string() },
      )
      let unrelated : Json = {
        "workflow_run_backend_id": retry.run_id,
        "workflow_job_run_backend_id": failed.attempt_id,
        "name": "diagnostics",
      }
      try
        ignore(
          c.results.artifact_rpc(
            runtime.token,
            "GetSignedArtifactURL",
            unrelated,
          ),
        )
      catch {
        @domain.NotFound(_) => ()
        err => raise err
      } noraise {
        _ => fail("rerun accepted the attempt ID of a job it did not reuse")
      }
      let (_, read_sig) = artifact_test_url(
        c.results.artifact_rpc(runtime.token, "GetSignedArtifactURL", download),
        "signed_url",
      )
      assert_eq(
        artifact_test_text(c.results.artifact_blob(root, artifact_id, read_sig)),
        "goldens",
      )
      let api = c.runtime.api_runtime(retry_id, "d".repeat(64), {
        version: 1,
        execution_id: "1".repeat(32),
      })
      let page = c.results.list_run_artifacts(
        c.runtime,
        api.token,
        protocol_repo,
        rerun.public_id,
      )
      assert_eq(page.total_count, 1L)
      assert_eq(page.artifacts[0].name, "goldens")
      assert_eq(page.artifacts[0].id, artifact_id)
    },
    workflow=dag_workflow + "\npermissions: {actions: read}",
  )
}

///|
async test "artifact upload exceeds the old byte and block limits while cache limits remain bounded" {
  with_protocol_fixture((c, pool, root, _, _, _) => {
    let (a, grant) = artifact_test_start(c)
    let (id, sig) = artifact_test_url(
      c.results.artifact_rpc(
        grant.token,
        "CreateArtifact",
        artifact_test_request(a, { "name": "desktop", "version": 4 }),
      ),
      "signed_upload_url",
    )
    c.results.stage_artifact_block(root, id, sig, "first", b"x")
    // Account for a large staged block without allocating a multi-GiB fixture.
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE pipeline_artifact_block SET size=2147483647 WHERE artifact_id=?",
          params=[id],
        ),
      )
    })
    c.results.stage_artifact_block(root, id, sig, "second", b"x")
    try c.results.stage_artifact_block(root, id, sig, "third", b"x") catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("artifact exceeded its 2 GiB limit")
    }
    c.results.stage_artifact_block(root, id, sig, "first", b"x")
    let blocks = ["first", "second"]
    for i = 2; i < 256; i = i + 1 {
      let block = "part" + i.to_string()
      c.results.stage_artifact_block(root, id, sig, block, b"x")
      blocks.push(block)
    }
    try c.results.stage_artifact_block(root, id, sig, "overflow", b"x") catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted a 257th artifact block")
    }
    // Retrying an existing block is legal even at the block-count limit.
    c.results.stage_artifact_block(root, id, sig, "first", b"x")
    c.results.commit_artifact_blocks(root, id, sig, blocks)
    let hash = "sha256:" +
      @crypto.bytes_to_hex_string(@crypto.sha256(@utf8.encode("x".repeat(256))))
    ignore(
      c.results.artifact_rpc(
        grant.token,
        "FinalizeArtifact",
        artifact_test_request(a, {
          "name": "desktop",
          "size": "256",
          "hash": hash,
        }),
      ),
    )
    let (download, read_sig) = artifact_test_url(
      c.results.artifact_rpc(
        grant.token,
        "GetSignedArtifactURL",
        artifact_test_request(a, { "name": "desktop" }),
      ),
      "signed_url",
    )
    assert_eq(
      artifact_test_text(c.results.artifact_blob(root, download, read_sig)),
      "x".repeat(256),
    )
    let (cache, cache_sig) = artifact_test_url(
      c.results.cache_rpc(
        grant.token,
        "CreateCacheEntry",
        cache_test_request("bounded"),
      ),
      "signed_upload_url",
    )
    c.results.stage_artifact_block(root, cache, cache_sig, "first", b"x")
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE pipeline_artifact_block SET size=536870912 WHERE artifact_id=?",
          params=[cache],
        ),
      )
    })
    try
      c.results.stage_artifact_block(root, cache, cache_sig, "second", b"x")
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("cache exceeded its 512 MiB limit")
    }
    c.results.stage_artifact_block(root, cache, cache_sig, "first", b"x")
    for i = 1; i < 64; i = i + 1 {
      c.results.stage_artifact_block(
        root,
        cache,
        cache_sig,
        "part" + i.to_string(),
        b"x",
      )
    }
    try
      c.results.stage_artifact_block(root, cache, cache_sig, "overflow", b"x")
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("cache accepted a 65th block")
    }
    try c.results.commit_artifact_blocks(root, cache, cache_sig, blocks) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("cache accepted an oversized block list")
    }
    assert_true(
      pool.with_client(client => {
        client.query_all(@test_support.unvalidated_foreign_keys).is_empty()
      }),
    )
  })
}

///|
async test "artifact storage enforces limits and reaps expired and cascade-orphaned data" {
  with_protocol_fixture((c, pool, root, _, _, clock) => {
    let (a, grant) = artifact_test_start(c)
    for expiry in ["invalid", "2026-02-29", "Infinity"] {
      let request = artifact_test_request(a, {
        "name": "limits",
        "version": 4,
        "expires_at": Json::string(expiry),
      })
      try
        ignore(c.results.artifact_rpc(grant.token, "CreateArtifact", request))
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("invalid artifact expiry accepted")
      }
    }
    let (id, sig) = artifact_test_url(
      c.results.artifact_rpc(
        grant.token,
        "CreateArtifact",
        artifact_test_request(a, { "name": "limits", "version": 4 }),
      ),
      "signed_upload_url",
    )
    for blocks in [[], ["missing"], ["YQ==", "YQ=="]] {
      try c.results.commit_artifact_blocks(root, id, sig, blocks) catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("invalid block list")
      }
    }
    try c.results.stage_artifact_block(root, id, sig, "../bad", b"data") catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("block traversal")
    }
    try
      c.results.stage_artifact_block(
        root,
        id,
        sig,
        "YQ==",
        Bytes::make(@results.maximum_artifact_block_bytes + 1, b'\x00'),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("oversized block accepted")
    }
    c.results.stage_artifact_block(root, id, sig, "YQ==", b"abc")
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE pipeline_artifact_block SET size=? WHERE artifact_id=?",
          params=[@results.maximum_artifact_bytes, id],
        ),
      )
    })
    try c.results.stage_artifact_block(root, id, sig, "Yg==", b"x") catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("artifact quota ignored")
    }
    // The failed request did not leave its temporary block behind.
    let key : String = pool.with_client(client => {
      client
      .query_one("SELECT storage_key FROM pipeline_artifact WHERE id=?", params=[
        id,
      ])
      .get_name("storage_key")
    })
    assert_eq(@fs.readdir(artifact_directory(root, key)).length(), 1)
    let orphan = "d".repeat(64)
    @fs.mkdir(artifact_directory(root, orphan), permission=0o700)
    @fs.write_file(artifact_directory(root, orphan) + "/data", b"orphan")
    clock.val += 604800001L
    c.results.cleanup_artifacts(root)
    assert_false(@fs.exists(artifact_directory(root, key)))
    assert_false(@fs.exists(artifact_directory(root, orphan)))
    pool.with_client(client => {
      assert_true(
        client.query_all("SELECT * FROM pipeline_artifact").is_empty(),
      )
      assert_true(
        client.query_all("SELECT * FROM pipeline_artifact_runtime").is_empty(),
      )
      assert_true(
        client
        .query_all("SELECT * FROM pipeline_artifact_capability")
        .is_empty(),
      )
      assert_true(
        client.query_all(@test_support.unvalidated_foreign_keys).is_empty(),
      )
    })
  })
}

///|
async test "artifact capabilities expire independently and cancellation fences all access immediately" {
  with_protocol_fixture((c, pool, root, run, _, clock) => {
    let (a, grant) = artifact_test_start(c)
    let create = artifact_test_request(a, { "name": "fenced", "version": 4 })
    let (id, sig) = artifact_test_url(
      c.results.artifact_rpc(grant.token, "CreateArtifact", create),
      "signed_upload_url",
    )
    pool.with_client(client => {
      ignore(
        client.execute("UPDATE pipeline_artifact_capability SET expires_ms=?", params=[
          clock.val,
        ]),
      )
    })
    try c.results.stage_artifact_block(root, id, sig, "YQ==", b"x") catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("expired signed upload accepted")
    }
    // Capability expiry does not revoke the still-live runtime credential.
    assert_eq(
      c.results.artifact_rpc(
        grant.token,
        "ListArtifacts",
        artifact_test_request(a, {}),
      ),
      { "artifacts": [] },
    )
    let attempt = @runtime.parse_attempt_id(a.attempt_id)
    let another = c.results.artifact_runtime(attempt, attempt_secret, {
      version: 1,
      execution_id: "e".repeat(32),
      origin: "https://moonhub.example",
    })
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE pipeline_artifact_runtime SET expires_ms=? WHERE token_hash=?",
          params=[clock.val, @identity.hash_token(grant.token)],
        ),
      )
    })
    try
      ignore(
        c.results.artifact_rpc(
          grant.token,
          "ListArtifacts",
          artifact_test_request(a, {}),
        ),
      )
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("expired runtime accepted")
    }
    assert_eq(
      c.results.artifact_rpc(
        another.token,
        "ListArtifacts",
        artifact_test_request(a, {}),
      ),
      { "artifacts": [] },
    )
    ignore(
      c.runtime.cancel_run(
        @identity.active_user_by_name(pool, "alice"),
        protocol_repo,
        run.number,
      ),
    )
    try
      ignore(
        c.results.artifact_rpc(
          another.token,
          "ListArtifacts",
          artifact_test_request(a, {}),
        ),
      )
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("cancelled execution retained artifact access")
    }
  })
}

///|
async test "concurrent blocks share the last byte of artifact quota" {
  with_protocol_fixture((c, pool, root, _, _, _) => {
    let (a, grant) = artifact_test_start(c)
    let request = artifact_test_request(a, { "name": "quota", "version": 4 })
    let (id, sig) = artifact_test_url(
      c.results.artifact_rpc(grant.token, "CreateArtifact", request),
      "signed_upload_url",
    )
    c.results.stage_artifact_block(root, id, sig, "first", b"x")
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE pipeline_artifact_block SET size=? WHERE artifact_id=?",
          params=[@results.maximum_artifact_bytes - 1L, id],
        ),
      )
    })
    @async.with_task_group(group => {
      let tasks = [
        for block in ["second", "third"] => {
          group.spawn(() => {
            try {
              c.results.stage_artifact_block(root, id, sig, block, b"x")
              true
            } catch {
              @domain.BadRequest(message~) if message ==
                "artifact byte quota exceeded" => false
              err => raise err
            }
          })
        }
      ]
      assert_true(tasks[0].wait() != tasks[1].wait())
    })
    pool.with_client(client => {
      let row = client.query_one(
        "SELECT SUM(size) AS total FROM pipeline_artifact_block WHERE artifact_id=?",
        params=[id],
      )
      assert_eq(
        (row.get_name("total") : Int64),
        @results.maximum_artifact_bytes,
      )
    })
  })
}
