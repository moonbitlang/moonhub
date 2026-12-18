///|
priv struct EnvironmentFixture {
  c : PipelineFixture
  pool : @database.Database
  root : String
  repo : @domain.RepoId
  provider : @runtime.Provider
  admin : @domain.CurrentUser
  actor : @domain.CurrentUser
}

///|
async fn with_environment_fixture(
  source : String,
  f : async (EnvironmentFixture) -> Unit,
) -> Unit {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    ignore(@test_support.workflow_commit(repo.git_dir(root), source))
    let admin = @identity.active_user_by_name(pool, "admin")
    let actor = @identity.active_user_by_name(pool, "alice")
    let c = test_services(pool)
    let provider = c.runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "linux", "moonhub-build", "ubuntu-24.04", "x64"],
      [repo],
    )
    ignore(c.runtime.register_runner("a".repeat(64), control_registration()))
    ignore(c.runtime.sync_provider("b".repeat(64), environment_sync(1L)))
    f({ c, pool, root, repo, provider, admin, actor, })
  })
}

///|
fn environment_sync(revision : Int64) -> @protocol.ProviderSyncRequest {
  {
    environment_protocol: Some(1),
    version: 1,
    controller_id: "manager",
    observed_revision: revision.to_string(),
    applied_revision: revision.to_string(),
    status: "applied",
    schema: None,
    defaults: None,
  }
}

///|
fn fixture_environment(
  name : String,
  selector : String,
  digest : String,
) -> @environment.Definition {
  {
    name,
    selector,
    architecture: "x64",
    image: "registry.example/runner@sha256:" + digest.repeat(64),
    labels: [],
  }
}

///|
fn environment_ready(
  revision : Int64,
  profiles : Array[@environment.Profile],
) -> @protocol.WorkerSyncRequest {
  {
    historical_environment_after: None,
    environment_protocol: None,
    environments: Some(profiles.map(profile => profile.id)),
    version: 1,
    state: "ready",
    applied_revision: revision.to_string(),
  }
}

///|
let environment_workflow : String =
  #|name: Multiple Linux environments
  #|on: workflow_dispatch
  #|jobs:
  #|  ubuntu:
  #|    runs-on: ubuntu-24.04
  #|    steps:
  #|      - run: echo ubuntu
  #|  debian:
  #|    runs-on: debian-12
  #|    steps:
  #|      - run: echo debian
  #|  generic:
  #|    runs-on: [self-hosted, linux, moonhub-build]
  #|    steps:
  #|      - run: echo default
  #|  contradictory:
  #|    runs-on: [self-hosted, linux, debian-12, ubuntu-24.04]
  #|    steps:
  #|      - run: echo impossible

///|
async test "profiles match one complete environment and share worker capacity" {
  with_environment_fixture(environment_workflow, fixture => {
    let { c, pool, root, repo, provider, admin, actor, } = fixture
    let debian = fixture_environment("debian", "debian-12", "a")
    let ubuntu = fixture_environment("ubuntu", "ubuntu-24.04", "b")
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      1L,
      [debian, ubuntu],
      "debian",
    )
    let control = c.runtime.sync_provider("b".repeat(64), environment_sync(2L))
    let profiles = control.environments.unwrap()
    let run = create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.queued_jobs,
      3,
    )
    assert_true(
      c.runtime.queue_reasons(actor, repo, run.number)["contradictory"]
      is NoMatchingLabels,
    )
    ignore(
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "one",
        token: "c".repeat(64),
      }),
    )
    ignore(
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "two",
        token: "d".repeat(64),
      }),
    )
    let ready = environment_ready(2L, profiles)
    try
      c.runtime.sync_worker("c".repeat(64), { ..ready, environments: None, })
    catch {
      @runtime.Conflict(_) => ()
      error => raise error
    } noraise {
      _ => fail("old worker advertised unprepared environments")
    }
    ignore(c.runtime.sync_worker("c".repeat(64), ready))
    ignore(c.runtime.sync_worker("d".repeat(64), ready))
    let claim = claim_request(secret="e".repeat(64))
    assert_true(c.runtime.claim("c".repeat(64), claim) is None)
    let debian_id = profiles
      .iter()
      .find_first(profile => profile.environment.selector == "debian-12")
      .unwrap().id
    let first = c.runtime
      .claim("c".repeat(64), { ..claim, environments: Some([debian_id]), })
      .unwrap()
    assert_eq(first.job.id, "debian")
    assert_eq(first.environment, Some(debian))
    assert_eq(first.version, @protocol.assignment_version)
    assert_eq(
      c.runtime
      .claim("c".repeat(64), { ..claim, environments: Some([debian_id]), })
      .unwrap().environment,
      first.environment,
    )
    assert_true(
      c.runtime.claim("c".repeat(64), {
        ..claim,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "2".repeat(32),
        attempt_token: "f".repeat(64),
        environments: ready.environments,
      })
      is None,
    )
    let second = c.runtime
      .claim("d".repeat(64), {
        ..claim,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "3".repeat(32),
        attempt_token: "f".repeat(64),
        environments: ready.environments,
      })
      .unwrap()
    assert_eq(second.job.id, "ubuntu")
    assert_eq(second.environment, Some(ubuntu))
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.queued_jobs,
      1,
    )
    c.runtime.set_provider_labels(admin, provider.id, [
      "self-hosted", "linux", "moonhub-build", "x64", "ubuntu-24.04",
    ])
    assert_false(
      c.runtime.heartbeat(
        @protocol.parse_decimal(first.attempt_id).unwrap(),
        "e".repeat(64),
        1,
      ).cancel_requested,
    )
    try
      c.runtime.set_provider_labels(admin, provider.id, [
        "self-hosted", "windows",
      ])
    catch {
      @domain.BadRequest(_) => ()
      error => raise error
    } noraise {
      _ => fail("changed a multi-environment provider to Windows")
    }
  })
}

///|
async test "generic jobs pin the default image and reruns cannot silently switch images" {
  with_environment_fixture(@test_support.single_job_workflow, fixture => {
    let { c, pool, root, repo, provider, admin, actor, } = fixture
    let debian = fixture_environment("debian", "debian-12", "a")
    let ubuntu = fixture_environment("ubuntu", "ubuntu-24.04", "b")
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      1L,
      [debian, ubuntu],
      "debian",
    )
    let profiles = c.runtime.sync_provider("b".repeat(64), environment_sync(2L)).environments.unwrap()
    ignore(
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "one",
        token: "c".repeat(64),
      }),
    )
    ignore(
      c.runtime.sync_worker("c".repeat(64), environment_ready(2L, profiles)),
    )
    let original = create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let claim = {
      ..claim_request(secret="e".repeat(64)),
      environments: Some(profiles.map(profile => profile.id)),
    }
    let first = c.runtime.claim("c".repeat(64), claim).unwrap()
    assert_eq(first.environment, Some(debian))
    let attempt = @protocol.parse_decimal(first.attempt_id).unwrap()
    ignore(c.runtime.start(attempt, "e".repeat(64), 1))
    ignore(c.runtime.complete(attempt, "e".repeat(64), completion()))
    let rerun = rerun_run(pool, root, actor, repo, original.number)
    assert_eq(
      c.runtime.job_environments(actor, repo, rerun.number)["build"],
      debian,
    )
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      2L,
      [
        { ..debian, image: "registry.example/runner@sha256:" + "c".repeat(64), },
        ubuntu,
      ],
      "ubuntu",
    )
    let changed = c.runtime.sync_provider("b".repeat(64), environment_sync(3L)).environments.unwrap()
    ignore(
      c.runtime.sync_worker("c".repeat(64), environment_ready(3L, changed)),
    )
    let next = {
      ..claim_request(id="2", secret="f".repeat(64)),
      environments: Some(changed.map(profile => profile.id)),
    }
    assert_true(c.runtime.claim("c".repeat(64), next) is None)
    assert_true(
      c.runtime.queue_reasons(actor, repo, rerun.number)["build"]
      is EnvironmentUnavailable,
    )
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.queued_jobs,
      1,
    )
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      3L,
      [{ ..debian, name: "recovery", }, ubuntu],
      "ubuntu",
    )
    let restored = c.runtime.sync_provider("b".repeat(64), environment_sync(4L)).environments.unwrap()
    ignore(
      c.runtime.sync_worker("c".repeat(64), environment_ready(4L, restored)),
    )
    let retried = c.runtime
      .claim("c".repeat(64), {
        ..next,
        environments: Some(restored.map(profile => profile.id)),
      })
      .unwrap()
    assert_eq(retried.run_id, rerun.id.to_string())
    assert_eq(retried.environment, Some(debian))
  })
}

///|
async test "environment administration preserves authorization and configuration fencing" {
  with_environment_fixture(@test_support.single_job_workflow, fixture => {
    let { c, provider, admin, actor, .. } = fixture
    let debian = fixture_environment("debian", "debian-12", "a")
    try
      c.runtime.save_provider_environments(
        actor,
        provider.id,
        1L,
        [debian],
        "debian",
      )
    catch {
      @domain.Forbidden(_) => ()
      error => raise error
    } noraise {
      _ => fail("repository owner configured provider images")
    }
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      1L,
      [debian],
      "debian",
    )
    try
      c.runtime.save_provider_environments(admin, provider.id, 1L, [], "")
    catch {
      @runtime.Conflict(_) => ()
      error => raise error
    } noraise {
      _ => fail("stale save removed execution environments")
    }
    try
      c.runtime.sync_provider("b".repeat(64), {
        ..environment_sync(2L),
        environment_protocol: None,
      })
    catch {
      @runtime.Conflict(_) => ()
      error => raise error
    } noraise {
      _ => fail("old controller accepted a multi-environment pool")
    }
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.environments
      .unwrap()
      .length(),
      1,
    )
  })
}

///|
async test "environment edits do not alter leased tasks and new jobs use the new default" {
  with_environment_fixture(@test_support.single_job_workflow, fixture => {
    let { c, pool, root, repo, provider, admin, actor, } = fixture
    let debian = fixture_environment("debian", "debian-12", "a")
    let ubuntu = fixture_environment("ubuntu", "ubuntu-24.04", "b")
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      1L,
      [debian],
      "debian",
    )
    let profiles = c.runtime.sync_provider("b".repeat(64), environment_sync(2L)).environments.unwrap()
    ignore(
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "one",
        token: "c".repeat(64),
      }),
    )
    ignore(
      c.runtime.sync_worker("c".repeat(64), environment_ready(2L, profiles)),
    )
    let original = create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let request = {
      ..claim_request(secret="e".repeat(64)),
      environments: Some(profiles.map(profile => profile.id)),
    }
    let assignment = c.runtime.claim("c".repeat(64), request).unwrap()
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      2L,
      [ubuntu],
      "ubuntu",
    )
    assert_eq(
      c.runtime.claim("c".repeat(64), request).unwrap().environment,
      Some(debian),
    )
    let attempt = @protocol.parse_decimal(assignment.attempt_id).unwrap()
    assert_false(c.runtime.start(attempt, "e".repeat(64), 1).cancel_requested)
    ignore(c.runtime.complete(attempt, "e".repeat(64), completion()))
    assert_eq(
      c.runtime.job_environments(actor, repo, original.number)["build"],
      debian,
    )
    let next = create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let changed = c.runtime.sync_provider("b".repeat(64), environment_sync(3L)).environments.unwrap()
    ignore(
      c.runtime.sync_worker("c".repeat(64), environment_ready(3L, changed)),
    )
    let claimed = c.runtime
      .claim("c".repeat(64), {
        ..claim_request(id="2", secret="f".repeat(64)),
        environments: Some(changed.map(profile => profile.id)),
      })
      .unwrap()
    assert_eq(claimed.run_id, next.id.to_string())
    assert_eq(claimed.environment, Some(ubuntu))
  })
}

///|
async test "slim Docker providers reserve standard Ubuntu labels for new VM jobs" {
  let source =
    #|on: workflow_dispatch
    #|jobs:
    #|  standard:
    #|    runs-on: ubuntu-24.04
    #|    steps: [{run: echo standard}]
    #|  latest:
    #|    runs-on: ubuntu-latest
    #|    steps: [{run: echo latest}]
    #|  older:
    #|    runs-on: ubuntu-22.04
    #|    steps: [{run: echo older}]
    #|  slim:
    #|    runs-on: ubuntu-slim
    #|    steps: [{run: echo slim}]
    #|  slim_version:
    #|    runs-on: ubuntu-24.04-slim
    #|    steps: [{run: echo slim version}]
    #|  debian:
    #|    runs-on: debian-12-slim
    #|    steps: [{run: echo debian}]
  with_environment_fixture(source, fixture => {
    let { c, pool, root, repo, provider, admin, actor, } = fixture
    let debian = {
      ..fixture_environment("debian", "debian-12", "a"),
      labels: ["debian-12-slim"],
    }
    let ubuntu = {
      ..fixture_environment("ubuntu", "ubuntu-24.04", "b"),
      labels: ["ubuntu-latest"],
    }
    let ubuntu_22 = fixture_environment("ubuntu22", "ubuntu-22.04", "d")
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      1L,
      [debian, ubuntu, ubuntu_22],
      "debian",
    )
    let original = create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let profiles = c.runtime.sync_provider("b".repeat(64), environment_sync(2L)).environments.unwrap()
    ignore(
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "one",
        token: "c".repeat(64),
      }),
    )
    ignore(
      c.runtime.sync_worker("c".repeat(64), environment_ready(2L, profiles)),
    )
    let claim = {
      ..claim_request(secret="e".repeat(64)),
      environments: Some(profiles.map(profile => profile.id)),
    }
    let assigned = c.runtime.claim("c".repeat(64), claim).unwrap()
    assert_eq(assigned.job.id, "standard")
    let attempt = @protocol.parse_decimal(assigned.attempt_id).unwrap()
    ignore(c.runtime.start(attempt, "e".repeat(64), 1))
    ignore(c.runtime.complete(attempt, "e".repeat(64), completion()))

    let slim = {
      ..ubuntu,
      labels: ["ubuntu-latest", "ubuntu-slim", "ubuntu-24.04-slim"],
    }
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      2L,
      [debian, slim, ubuntu_22],
      "debian",
    )
    let vm = c.runtime.create_provider(
      admin,
      "ubuntu-vm",
      "9".repeat(64),
      ["self-hosted", "linux", "ubuntu-24.04"],
      [repo],
    )
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE pipeline_provider SET mode='asg',config_json='{\"execution_mode\":\"linux-ci\"}' WHERE id=?",
          params=[vm.id],
        ),
      )
      client.with_transaction(tx => {
        assert_true(
          @runtime.rerun_environment_change(tx.reader(), original.id)
          is @runtime.Changed,
        )
      })
    })
    let current = create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    for run in [original, current] {
      let candidates = pool.with_client(client => {
        client
        .query_all(
          (
            #|SELECT j.job_key FROM pipeline_job j
            #|JOIN pipeline_provider_job_routing routing ON routing.job_id=j.id
            #|WHERE j.run_id=? AND routing.provider_id=?
            #|ORDER BY j.job_key
          ),
          params=[run.id, provider.id],
        )
        .map(row => (row.get_name("job_key") : String))
      })
      if run.id == original.id {
        assert_eq(candidates, [
          "debian", "older", "slim", "slim_version", "standard",
        ])
      } else {
        assert_eq(candidates, ["debian", "older", "slim", "slim_version"])
      }
    }
  })
}

///|
async test "version 2 prepares saved history on demand and deleting its current identity revokes replay" {
  with_environment_fixture(@test_support.single_job_workflow, fixture => {
    let { c, pool, root, repo, provider, admin, actor, } = fixture
    let old = fixture_environment("debian", "debian-12", "a")
    let others = ["2", "3", "4", "5", "6", "7", "8"].map(value => {
      fixture_environment("other" + value, "debian-12", value)
    })
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      1L,
      [old] + others,
      "debian",
    )
    let profiles = c.runtime.sync_provider("b".repeat(64), {
      ..environment_sync(2L),
      environment_protocol: Some(2),
    }).environments.unwrap()
    ignore(
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "history",
        token: "c".repeat(64),
      }),
    )
    let ready = {
      ..environment_ready(2L, profiles),
      environment_protocol: Some(2),
      historical_environment_after: Some("0"),
    }
    ignore(c.runtime.sync_worker("c".repeat(64), ready))
    let original = create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let assignment = c.runtime
      .claim("c".repeat(64), {
        ..claim_request(secret="e".repeat(64)),
        environments: ready.environments,
      })
      .unwrap()
    let attempt = @protocol.parse_decimal(assignment.attempt_id).unwrap()
    ignore(c.runtime.start(attempt, "e".repeat(64), 1))
    ignore(c.runtime.complete(attempt, "e".repeat(64), completion()))
    let updated = {
      ..old,
      name: "renamed",
      image: "registry.example/runner@sha256:" + "b".repeat(64),
    }
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      2L,
      [updated] + others,
      "renamed",
      profile_ids=profiles.map(profile => Some(profile.id)),
    )
    let current = c.runtime.sync_provider("b".repeat(64), {
      ..environment_sync(3L),
      environment_protocol: Some(2),
    }).environments.unwrap()
    assert_eq(current[0].id, profiles[0].id)
    let rerun = rerun_run(pool, root, actor, repo, original.number)
    let snapshot = c.runtime.sync_worker("c".repeat(64), {
      ..ready,
      state: "starting",
      applied_revision: "3",
      environments: Some([]),
    })
    let history = snapshot.historical_environment.unwrap()
    assert_eq(history.environment, old)
    assert_true(history.id != current[0].id)
    assert_eq(snapshot.environments.unwrap().length(), 8)
    let request = {
      ..claim_request(id="2", secret="f".repeat(64)),
      environments: Some(current.map(profile => profile.id) + [history.id]),
    }
    try
      c.runtime.sync_worker("c".repeat(64), {
        ..ready,
        applied_revision: "3",
        environments: Some(
          current.map(profile => profile.id) + [history.id, history.id],
        ),
      })
    catch {
      @domain.BadRequest(_) => ()
      error => raise error
    } noraise {
      _ => fail("acknowledged more than nine environments")
    }
    ignore(
      c.runtime.sync_worker("c".repeat(64), {
        ..ready,
        applied_revision: "3",
        environments: Some(current.map(profile => profile.id)),
      }),
    )
    try c.runtime.claim("c".repeat(64), request) catch {
      @runtime.Conflict(_) => ()
      error => raise error
    } noraise {
      _ => fail("claimed a history image before readiness acknowledgement")
    }
    assert_true(
      c.runtime.queue_reasons(actor, repo, rerun.number)["build"]
      is EnvironmentUnavailable,
    )
    pool.with_client(client => {
      ignore(
        client.execute(
          "DELETE FROM pipeline_provider_repository WHERE provider_id=?",
          params=[provider.id],
        ),
      )
    })
    let unauthorized = c.runtime.sync_worker("c".repeat(64), {
      ..ready,
      state: "starting",
      applied_revision: "3",
      environments: Some(current.map(profile => profile.id)),
    })
    assert_true(unauthorized.historical_environment is None)
    pool.with_client(client => {
      ignore(
        client.execute(
          "INSERT INTO pipeline_provider_repository(provider_id,repository_id) SELECT ?,id FROM repository WHERE name='demo'",
          params=[provider.id],
        ),
      )
    })
    c.runtime.set_provider_paused(admin, provider.id, true)
    ignore(
      c.runtime.sync_worker("c".repeat(64), {
        ..ready,
        applied_revision: "3",
        environments: request.environments,
      }),
    )
    assert_true(c.runtime.claim("c".repeat(64), request) is None)
    c.runtime.set_provider_paused(admin, provider.id, false)
    let replay = c.runtime.claim("c".repeat(64), request).unwrap()
    assert_eq(replay.environment, Some(old))
    let replay_attempt = @protocol.parse_decimal(replay.attempt_id).unwrap()
    ignore(c.runtime.start(replay_attempt, "f".repeat(64), 1))
    ignore(c.runtime.complete(replay_attempt, "f".repeat(64), completion()))
    c.runtime.save_provider_environments(admin, provider.id, 3L, [], "")
    let deleted = c.runtime.sync_worker("c".repeat(64), {
      ..ready,
      state: "starting",
      applied_revision: "4",
      environments: Some([]),
      historical_environment_after: Some(history.id),
    })
    assert_true(deleted.historical_environment is None)
    pool.with_client(client => {
      assert_eq(
        (
          client
          .query_one(
            "SELECT count(*) AS n FROM pipeline_provider_environment WHERE provider_id=?",
            params=[provider.id],
          )
          .get_name("n") : Int64),
        0L,
      )
    })
  })
}

///|
async test "changing the default preserves known release provenance across JSON key ordering" {
  with_environment_fixture(@test_support.single_job_workflow, fixture => {
    let { c, pool, provider, admin, .. } = fixture
    let debian = fixture_environment("debian", "debian-12", "a")
    let ubuntu = fixture_environment("ubuntu", "ubuntu-24.04", "b")
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      1L,
      [debian, ubuntu],
      "debian",
    )
    let before = c.runtime.provider_control(admin, provider.id).snapshot.environments
      .unwrap()
      .map(profile => profile.id)
    pool.with_client(client => {
      for environment in [debian, ubuntu] {
        let image = environment.image
        let name = environment.name
        let selector = environment.selector
        let reordered =
          $|{"architecture":"x64","image":"\{image}","labels":[],"name":"\{name}","selector":"\{selector}"}
        ignore(
          client.execute(
            "UPDATE pipeline_provider_environment SET environment_json=?,release_json='{\"source_sha\":\"known-release\"}' WHERE provider_id=? AND name=?",
            params=[reordered, provider.id, name],
          ),
        )
      }
    })
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      2L,
      [debian, ubuntu],
      "ubuntu",
    )
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.environments
      .unwrap()
      .map(profile => profile.id),
      before,
    )
    pool.with_client(client => {
      assert_eq(
        (
          client
          .query_one(
            "SELECT COUNT(*) AS n FROM pipeline_provider_environment WHERE provider_id=? AND release_json IS NOT NULL AND current_environment_id IS NULL",
            params=[provider.id],
          )
          .get_name("n") : Int64),
        2L,
      )
      assert_eq(
        (
          client
          .query_one(
            "SELECT COUNT(*) AS n FROM pipeline_provider_environment WHERE provider_id=? AND current_environment_id IS NOT NULL",
            params=[provider.id],
          )
          .get_name("n") : Int64),
        0L,
      )
    })
  })
}

///|
async test "historical cursors rotate by environment ID while claims retain queue order and readiness fencing" {
  with_environment_fixture(@test_support.single_job_workflow, fixture => {
    let { c, pool, root, repo, provider, admin, actor, } = fixture
    let definitions = ["1", "2", "3", "4"].map(digest => {
      fixture_environment("debian", "debian-12", digest)
    })
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      1L,
      [definitions[0]],
      "debian",
    )
    ignore(
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "rotation",
        token: "c".repeat(64),
      }),
    )
    let originals : Array[@runtime.RunNumber] = []
    for index in 0..<3 {
      let revision = index.to_int64() + 2L
      let profiles = c.runtime.sync_provider("b".repeat(64), {
        ..environment_sync(revision),
        environment_protocol: Some(2),
      }).environments.unwrap()
      ignore(
        c.runtime.sync_worker("c".repeat(64), {
          ..environment_ready(revision, profiles),
          environment_protocol: Some(2),
        }),
      )
      let run = create_run(
        pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
      )
      originals.push(run.number)
      let secret = ["d", "e", "f"][index].repeat(64)
      let assignment = c.runtime
        .claim("c".repeat(64), {
          ..claim_request(id=(index + 1).to_string(), secret~),
          environments: Some(profiles.map(profile => profile.id)),
        })
        .unwrap()
      let attempt = @protocol.parse_decimal(assignment.attempt_id).unwrap()
      ignore(c.runtime.start(attempt, secret, 1))
      ignore(c.runtime.complete(attempt, secret, completion()))
      c.runtime.save_provider_environments(
        admin,
        provider.id,
        revision,
        [definitions[index + 1]],
        "debian",
        profile_ids=profiles.map(profile => Some(profile.id)),
      )
    }
    let current = c.runtime.sync_provider("b".repeat(64), {
      ..environment_sync(5L),
      environment_protocol: Some(2),
    }).environments.unwrap()
    // The oldest queued job deliberately uses the highest historical ID.
    ignore(rerun_run(pool, root, actor, repo, originals[2]))
    let first = rerun_run(pool, root, actor, repo, originals[0])
    let second = rerun_run(pool, root, actor, repo, originals[0])
    ignore(rerun_run(pool, root, actor, repo, originals[1]))
    let ready = {
      ..environment_ready(5L, current),
      environment_protocol: Some(2),
      historical_environment_after: Some("0"),
    }
    let initial = c.runtime.sync_worker("c".repeat(64), ready)
    let oldest = initial.historical_environment.unwrap()
    assert_eq(initial.historical_environment_after, Some("0"))
    assert_eq(oldest.environment, definitions[0])
    let middle = c.runtime.sync_worker("c".repeat(64), {
      ..ready,
      historical_environment_after: Some(oldest.id),
    }).historical_environment.unwrap()
    let newest = c.runtime.sync_worker("c".repeat(64), {
      ..ready,
      historical_environment_after: Some(middle.id),
    }).historical_environment.unwrap()
    assert_eq(middle.environment, definitions[1])
    assert_eq(newest.environment, definitions[2])
    for cursor in [newest.id, "9223372036854775807"] {
      assert_eq(
        c.runtime.sync_worker("c".repeat(64), {
          ..ready,
          historical_environment_after: Some(cursor),
        }).historical_environment.map(profile => profile.id),
        Some(oldest.id),
      )
    }
    assert_eq(
      c.runtime.sync_worker("c".repeat(64), {
        ..ready,
        historical_environment_after: None,
      }).historical_environment.map(profile => profile.id),
      Some(newest.id),
    )
    assert_true(
      c.runtime.sync_worker("c".repeat(64), {
        ..ready,
        environment_protocol: Some(1),
      }).historical_environment
      is None,
    )
    for cursor in ["-1", "01", "9223372036854775808", ""] {
      try
        c.runtime.sync_worker("c".repeat(64), {
          ..ready,
          historical_environment_after: Some(cursor),
        })
      catch {
        @domain.BadRequest(_) => ()
        error => raise error
      } noraise {
        _ => fail("accepted an invalid history cursor")
      }
    }
    // Advancing the candidate does not invalidate an acknowledged image.
    let prepared = Some(current.map(profile => profile.id) + [oldest.id])
    ignore(
      c.runtime.sync_worker("c".repeat(64), {
        ..ready,
        environments: prepared,
        historical_environment_after: Some(oldest.id),
      }),
    )
    for index, run in [first, second] {
      let secret = ["4", "5"][index].repeat(64)
      let assignment = c.runtime
        .claim("c".repeat(64), {
          ..claim_request(id=(index + 4).to_string(), secret~),
          environments: prepared,
        })
        .unwrap()
      assert_eq(assignment.run_id, run.id.to_string())
      let attempt = @protocol.parse_decimal(assignment.attempt_id).unwrap()
      ignore(c.runtime.start(attempt, secret, 1))
      ignore(c.runtime.complete(attempt, secret, completion()))
      ignore(
        c.runtime.sync_worker("c".repeat(64), {
          ..ready,
          environments: prepared,
        }),
      )
    }
    // A cursor remains useful after its environment has no eligible jobs.
    assert_eq(
      c.runtime.sync_worker("c".repeat(64), {
        ..ready,
        historical_environment_after: Some(oldest.id),
      }).historical_environment.map(profile => profile.id),
      Some(middle.id),
    )
    try
      c.runtime.sync_worker("c".repeat(64), {
        ..ready,
        environments: Some(
          current.map(profile => profile.id) + [middle.id, newest.id],
        ),
      })
    catch {
      @runtime.Conflict(_) => ()
      error => raise error
    } noraise {
      _ => fail("acknowledged two historical environments")
    }
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE pipeline_worker SET last_seen_ms=0 WHERE provider_id=?",
          params=[provider.id],
        ),
      )
    })
    ignore(
      c.runtime.sync_provider("b".repeat(64), {
        ..environment_sync(5L),
        environment_protocol: Some(2),
      }),
    )
    assert_true(
      c.runtime.claim("c".repeat(64), {
        ..claim_request(id="6", secret="6".repeat(64)),
        environments: ready.environments,
      })
      is None,
    )
  })
}
