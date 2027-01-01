///|
async fn put_acceptance_report(
  port : Int32,
  attempt_id : String,
  suite : String,
  token : String,
  body : String,
) -> (Int32, Json) {
  let origin = "http://127.0.0.1:\{port}"
  let client = @http.Client(origin)
  defer client.close()
  let response = client.put(
    "/-/runner-api/v1/attempts/\{attempt_id}/acceptance-reports/\{suite}",
    @utf8.encode(body),
    extra_headers={
      "Content-Type": "application/json",
      "Authorization": "Bearer " + token,
    },
  )
  let json = client.read_all().json()
  (response.code, json)
}

///|
async fn upload_finalized_artifact(
  port : Int32,
  attempt_id : String,
  run_id : String,
  lease : String,
  execution : String,
  name : String,
  payload : Bytes,
) -> String {
  let origin = "http://127.0.0.1:\{port}"
  let (grant_status, granted) = @http_test.runner_post_json(
    port,
    "/attempts/" + attempt_id + "/artifact-runtime",
    ToJson::to_json(@protocol.ArtifactRuntimeRequest::{
      version: 1,
      execution_id: execution,
      origin,
    }).stringify(),
    token=lease,
  )
  assert_eq(grant_status, 200)
  let grant : @protocol.ArtifactRuntime = @json.from_json(granted)
  let client = @http.Client(origin)
  defer client.close()
  let endpoint = "/twirp/github.actions.results.api.v1.ArtifactService/"
  let create_req : Json = {
    "workflow_run_backend_id": run_id,
    "workflow_job_run_backend_id": attempt_id,
    "name": name,
    "version": 4,
  }
  let created = client.post(
    endpoint + "CreateArtifact",
    create_req.stringify(),
    extra_headers={
      "Content-Type": "application/json",
      "Authorization": "Bearer " + grant.token,
    },
  )
  assert_eq(created.code, 200)
  guard client.read_all().json() is { "signed_upload_url": String(url), .. } else {
    fail("missing signed_upload_url")
  }
  let path = url.strip_prefix(origin).unwrap().to_owned()
  let block_put = client.put(path + "&comp=block&blockid=YQ%3D%3D", payload)
  assert_eq(block_put.code, 201)
  ignore(client.read_all())
  let commit = client.put(
    path + "&comp=blocklist",
    "<?xml version=\"1.0\" encoding=\"utf-8\"?><BlockList><Latest>YQ==</Latest></BlockList>",
  )
  assert_eq(commit.code, 201)
  ignore(client.read_all())
  let digest = "sha256:" + @crypto.bytes_to_hex_string(@crypto.sha256(payload))
  let fin_req : Json = {
    "workflow_run_backend_id": run_id,
    "workflow_job_run_backend_id": attempt_id,
    "name": name,
    "size": payload.length().to_string(),
    "hash": digest,
  }
  let finalized = client.post(
    endpoint + "FinalizeArtifact",
    fin_req.stringify(),
    extra_headers={
      "Content-Type": "application/json",
      "Authorization": "Bearer " + grant.token,
    },
  )
  assert_eq(finalized.code, 200)
  guard client.read_all().json()
    is { "ok": True, "artifact_id": String(artifact_id), .. } else {
    fail("missing finalized artifact_id")
  }
  artifact_id
}

///|
async test "acceptance report PUT enforces RFC 0004 validation, artifact ownership, idempotency, conflict, secrets, quotas, and live evidence expiry" {
  let now = Ref(@env.now().reinterpret_as_int64())
  with_artifact_http(clock=() => now.val, (port, c, pool, _, a, lease) => {
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let execution = "e".repeat(32)
    let sha = a.commit_sha
    let base_sha = "b".repeat(40)
    ignore(c.runtime.start(id, lease, 1, execution_id=execution))

    // Upload and finalize a genuine evidence artifact owned by this attempt.
    let artifact_id = upload_finalized_artifact(
      port,
      a.attempt_id,
      a.run_id,
      lease,
      execution,
      "page3-diff",
      b"diff-png-bytes",
    )

    // Unstarted step must be rejected with 400.
    let office_body =
      $|{"version":1,"execution_id":"\{execution}","step_id":"produce","report":{"version":1,"suite":"office.export","profile":"linux-x64.fixtures-v3","candidate_sha":"\{sha}","baseline_sha":"\{base_sha}","checks":[{"id":"formula.editable","kind":"assertion","actual":true,"expected":true},{"id":"page3.changed-pixels","kind":"metric","unit":"pixels","value":124,"baseline":80,"basis":"delta","op":"lte","target":20,"evidence":[{"artifact_id":"\{artifact_id}","label":"page 3 diff"}]}]}}
    let (unstarted_code, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "office.export",
      lease,
      office_body,
    )
    assert_eq(unstarted_code, 400)

    // Start step "produce".
    ignore(
      c.runtime.update_step(id, lease, {
        version: 1,
        step_id: "produce",
        report: Running,
      }),
    )

    // Path suite mismatch -> 400.
    let (mismatch_code, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "wrong.suite",
      lease,
      office_body,
    )
    assert_eq(mismatch_code, 400)

    // Duplicate JSON key -> 400.
    let dup_body = office_body.replace(
      old="\"suite\":\"office.export\"",
      new="\"suite\":\"office.export\",\"suite\":\"office.export\"",
    )
    let (dup_code, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "office.export",
      lease,
      dup_body,
    )
    assert_eq(dup_code, 400)

    // Wrong candidate_sha -> 400.
    let wrong_sha_body = office_body.replace(old=sha, new="c".repeat(40))
    let (wrong_sha_code, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "office.export",
      lease,
      wrong_sha_body,
    )
    assert_eq(wrong_sha_code, 400)

    // Non-owned / nonexistent artifact_id -> 400.
    let bad_art_body = office_body.replace(
      old="\"artifact_id\":\"\{artifact_id}\"",
      new="\"artifact_id\":\"999999\"",
    )
    let (bad_art_code, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "office.export",
      lease,
      bad_art_body,
    )
    assert_eq(bad_art_code, 400)

    // Secret/attempt token leaked inside evidence label -> 400.
    let leaked_body = office_body.replace(
      old="page 3 diff",
      new="leak " + lease,
    )
    let (leaked_code, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "office.export",
      lease,
      leaked_body,
    )
    assert_eq(leaked_code, 400)

    // First valid write -> 201 Created with summary_status = "fail".
    let (created_code, created_json) = put_acceptance_report(
      port,
      a.attempt_id,
      "office.export",
      lease,
      office_body,
    )
    assert_eq(created_code, 201)
    assert_true(
      created_json
      is {
        "suite": "office.export",
        "summary_status": "fail",
        "candidate_sha": String(got_sha),
        ..
      } &&
      got_sha == sha,
    )

    // Exact byte retry under active lease -> 200 OK (idempotent).
    let (retry_code, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "office.export",
      lease,
      office_body,
    )
    assert_eq(retry_code, 200)

    // Different content for same (attempt_id, suite) -> 409 Conflict.
    let conflict_body = office_body.replace(
      old="\"value\":124",
      new="\"value\":100",
    )
    let (conflict_code, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "office.export",
      lease,
      conflict_body,
    )
    assert_eq(conflict_code, 409)

    // Concurrent duplicate delivery of a second suite -> one 201, one 200.
    let proof_body =
      $|{"version":1,"execution_id":"\{execution}","step_id":"produce","report":{"version":1,"suite":"proof.core","profile":"linux-x64.prover-v2","candidate_sha":"\{sha}","checks":[{"id":"unproved","kind":"metric","unit":"count","value":0,"basis":"value","op":"eq","target":0},{"id":"axiom.audit","kind":"unavailable","reason":"timeout"}]}}
    let codes : Array[Int32] = []
    @async.with_task_group(group => {
      let t1 = group.spawn(() => {
        put_acceptance_report(
          port,
          a.attempt_id,
          "proof.core",
          lease,
          proof_body,
        ).0
      })
      let t2 = group.spawn(() => {
        put_acceptance_report(
          port,
          a.attempt_id,
          "proof.core",
          lease,
          proof_body,
        ).0
      })
      codes.push(t1.wait())
      codes.push(t2.wait())
    })
    codes.sort()
    assert_eq(codes, [200, 201])

    // Quota: fill suites 3..16 (total 16), then 17th suite must return 413.
    for i = 3; i <= 16; i = i + 1 {
      let suite = "suite-\{i}"
      let body =
        $|{"version":1,"execution_id":"\{execution}","step_id":"produce","report":{"version":1,"suite":"\{suite}","profile":"p1","candidate_sha":"\{sha}","checks":[{"id":"ok","kind":"assertion","actual":true,"expected":true}]}}
      let (code, _) = put_acceptance_report(
        port,
        a.attempt_id,
        suite,
        lease,
        body,
      )
      assert_eq(code, 201)
    }
    let extra_body =
      $|{"version":1,"execution_id":"\{execution}","step_id":"produce","report":{"version":1,"suite":"suite-17","profile":"p1","candidate_sha":"\{sha}","checks":[{"id":"ok","kind":"assertion","actual":true,"expected":true}]}}
    let (quota_code, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "suite-17",
      lease,
      extra_body,
    )
    assert_eq(quota_code, 413)

    // Read API returns exact evaluated checks + live downloadable evidence.
    let alice = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let run_num = @runtime.RunNumber::new(
      @protocol.parse_decimal(a.run_id).unwrap(),
    )
    let live_reports = c.runtime.read_acceptance_reports(
      alice,
      repo,
      run_num,
      attempt_id=id,
    )
    assert_eq(live_reports.reports.length(), 16)
    let office = live_reports.reports
      .iter()
      .find_first(r => r.suite == "office.export")
      .unwrap()
    assert_eq(office.summary_status, "fail")
    assert_eq(office.checks[1].measured, Some(44.0))
    assert_eq(office.checks[1].evidence[0].available, true)
    assert_true(
      office.checks[1].evidence[0].download_path is Some(path) &&
      path.has_suffix("/artifacts/" + artifact_id),
    )

    // Advance clock past 7-day artifact expiry: evidence becomes unavailable,
    // while original conclusion and metrics remain intact!
    now.val += 700_000_000L
    let expired_reports = c.runtime.read_acceptance_reports(
      alice, repo, run_num,
    )
    let office_after = expired_reports.reports
      .iter()
      .find_first(r => r.suite == "office.export")
      .unwrap()
    assert_eq(office_after.summary_status, "fail")
    assert_eq(office_after.checks[1].measured, Some(44.0))
    assert_eq(office_after.checks[1].evidence[0].available, false)
    assert_eq(office_after.checks[1].evidence[0].download_path, None)

    // Expired lease rejects new write with 401.
    let (expired_write, _) = put_acceptance_report(
      port,
      a.attempt_id,
      "office.export",
      lease,
      office_body,
    )
    assert_eq(expired_write, 401)
  })
}

///|
async test "failed-only rerun exposes reused job acceptance reports with reused_from_attempt_id" {
  let two_job_workflow =
    #|name: Acceptance rerun
    #|on: workflow_dispatch
    #|jobs:
    #|  verify:
    #|    runs-on: self-hosted
    #|    steps:
    #|      - id: verify
    #|        run: echo verify
    #|  lint:
    #|    runs-on: self-hosted
    #|    steps:
    #|      - id: lint
    #|        run: echo lint
  with_artifact_http(workflow=two_job_workflow, (
    port,
    c,
    pool,
    root,
    first,
    lease1,
  ) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let provider_token = "a".repeat(64)
    let mut verify_attempt_id : @runtime.AttemptId? = None

    // Complete first claimed job (verify -> pass with acceptance report; lint -> failure).
    let run_job = async fn(
      a : @protocol.Assignment,
      lease : String,
      exec : String,
    ) {
      let id = @runtime.parse_attempt_id(a.attempt_id)
      ignore(c.runtime.start(id, lease, 1, execution_id=exec))
      if a.job.id == "verify" {
        ignore(
          c.runtime.update_step(id, lease, {
            version: 1,
            step_id: "verify",
            report: Running,
          }),
        )
        let pass_body =
          $|{"version":1,"execution_id":"\{exec}","step_id":"verify","report":{"version":1,"suite":"core.verify","profile":"linux-x64.v1","candidate_sha":"\{a.commit_sha}","checks":[{"id":"ok","kind":"assertion","actual":true,"expected":true}]}}
        let (code, _) = put_acceptance_report(
          port,
          a.attempt_id,
          "core.verify",
          lease,
          pass_body,
        )
        assert_eq(code, 201)
        ignore(
          c.runtime.update_step(id, lease, {
            version: 1,
            step_id: "verify",
            report: Finished(Success),
          }),
        )
        ignore(
          c.runtime.complete(id, lease, {
            version: 1,
            conclusion: "success",
            last_log_sequence: "0",
            outputs: Map([]),
          }),
        )
        verify_attempt_id = Some(id)
      } else {
        ignore(
          c.runtime.complete(id, lease, {
            version: 1,
            conclusion: "failure",
            last_log_sequence: "0",
            outputs: Map([]),
          }),
        )
      }
    }
    run_job(first, lease1, "1".repeat(32))

    // Claim and complete the second job sequentially.
    let lease2 = "c".repeat(64)
    let second = match
      c.runtime.claim(provider_token, {
        environments: None,
        version: 1,
        runner_os: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "2".repeat(32),
        attempt_token: lease2,
      }) {
      Some(value) => value
      None => fail("expected second job claim")
    }
    run_job(second, lease2, "2".repeat(32))
    let verify_id = match verify_attempt_id {
      Some(id) => id
      None => fail("verify job did not run")
    }

    // Rerun failed jobs only: `verify` is reused without running again!
    let run_num = @runtime.RunNumber::new(
      @protocol.parse_decimal(first.run_id).unwrap(),
    )
    let rerun = @pipeline.rerun_run(
      pool,
      root,
      alice,
      repo,
      run_num,
      selection=FailedJobs,
    )
    let reports = c.runtime.read_acceptance_reports(alice, repo, rerun.number)
    assert_eq(reports.reports.length(), 1)
    let item = reports.reports[0]
    assert_eq(item.suite, "core.verify")
    assert_eq(item.summary_status, "pass")
    assert_eq(item.attempt_id, verify_id)
    assert_eq(item.reused_from_attempt_id, Some(verify_id))
  })
}
