///|
async test "all-repository scope unblocks queued work and narrowing cancels unauthorized running work" {
  with_protocol_fixture((coordinator, pool, _, run, provider, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    coordinator.runtime.set_provider_scope(
      admin,
      provider.id,
      @runtime.ProviderScope::parse("selected"),
      [],
    )
    assert_true(
      coordinator.runtime.claim(provider_secret, claim_request()) is None,
    )
    coordinator.runtime.set_provider_scope(
      admin,
      provider.id,
      @runtime.ProviderScope::parse("all"),
      [],
    )
    let current = coordinator.runtime.list_providers(admin)[0]
    assert_eq(current.scope, @runtime.ProviderScope::parse("all"))
    assert_true(current.repositories.is_empty())
    assert_eq(current.name, provider.name)
    assert_eq(current.labels, ["linux", "self-hosted"])
    let attempt = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    assert_eq(attempt.run_id, run.id.to_string())
    let id = @runtime.parse_attempt_id(attempt.attempt_id)
    assert_false(
      coordinator.runtime.start(id, attempt_secret, 1).cancel_requested,
    )
    assert_false(
      coordinator.runtime.heartbeat(id, attempt_secret, 1).cancel_requested,
    )
    coordinator.runtime.set_provider_scope(
      admin,
      provider.id,
      @runtime.ProviderScope::parse("selected"),
      [protocol_repo],
    )
    assert_false(
      coordinator.runtime.heartbeat(id, attempt_secret, 1).cancel_requested,
    )
    coordinator.runtime.set_provider_scope(
      admin,
      provider.id,
      @runtime.ProviderScope::parse("selected"),
      [],
    )
    assert_true(
      coordinator.runtime.heartbeat(id, attempt_secret, 1).cancel_requested,
    )
    assert_true(
      coordinator.runtime.claim(
        provider_secret,
        claim_request(id="2", secret="c".repeat(64)),
      )
      is None,
    )
  })
}

///|
async test "scope edits enforce administrator privileges and preserve old state on failure" {
  with_protocol_fixture((coordinator, pool, _, _, provider, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let alice = @identity.active_user_by_name(pool, "alice")
    try
      coordinator.runtime.set_provider_scope(
        alice,
        provider.id,
        @runtime.ProviderScope::parse("all"),
        [],
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("non-admin expanded scope")
    }
    try
      coordinator.runtime.set_provider_scope(
        admin,
        provider.id,
        @runtime.ProviderScope::parse("selected"),
        [{ owner: "alice", name: "missing", }],
      )
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("granted nonexistent repository")
    }
    assert_eq(
      coordinator.runtime.list_providers(admin)[0].scope,
      @runtime.ProviderScope::parse("selected"),
    )
    assert_eq(coordinator.runtime.list_providers(admin)[0].repositories, [
      "alice/demo",
    ])
    coordinator.runtime.set_provider_paused(admin, provider.id, true)
    coordinator.runtime.set_provider_scope(
      admin,
      provider.id,
      @runtime.ProviderScope::parse("all"),
      [],
    )
    assert_true(coordinator.runtime.list_providers(admin)[0].paused)
    assert_true(
      coordinator.runtime.claim(provider_secret, claim_request()) is None,
    )
    coordinator.runtime.revoke_provider(admin, provider.id)
    for id in [provider.id, provider.id + 99L] {
      try
        coordinator.runtime.set_provider_scope(
          admin,
          id,
          @runtime.ProviderScope::parse("selected"),
          [],
        )
      catch {
        @domain.NotFound(_) => ()
        err => raise err
      } noraise {
        _ => fail("edited missing or revoked provider")
      }
    }
  })
}

///|
async test "scope is preserved by ordinary ensure and changed only with an explicit scope" {
  with_protocol_fixture((coordinator, pool, _, _, provider, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let labels = ["self-hosted", "linux"]
    coordinator.runtime.set_provider_scope(
      admin,
      provider.id,
      @runtime.ProviderScope::parse("all"),
      [],
    )
    assert_eq(
      coordinator.runtime.ensure_provider(
        admin,
        provider.name,
        provider_secret,
        labels,
        [],
      ).scope,
      @runtime.ProviderScope::parse("all"),
    )
    assert_eq(
      coordinator.runtime.ensure_provider(
        admin,
        provider.name,
        provider_secret,
        labels,
        [protocol_repo],
        scope=Some(@runtime.ProviderScope::parse("selected")),
      ).scope,
      @runtime.ProviderScope::parse("selected"),
    )
    let created = coordinator.runtime.create_provider(
      admin,
      "shared",
      "c".repeat(64),
      labels,
      [],
      scope=@runtime.ProviderScope::parse("all"),
    )
    assert_eq(created.scope, @runtime.ProviderScope::parse("all"))
    let ensured = coordinator.runtime.ensure_provider(
      admin,
      "shared-ensure",
      "d".repeat(64),
      labels,
      [],
      scope=Some(@runtime.ProviderScope::parse("all")),
    )
    assert_eq(ensured.scope, @runtime.ProviderScope::parse("all"))
    try
      coordinator.runtime.set_provider_scope(
        admin,
        created.id,
        @runtime.ProviderScope::parse("all"),
        [protocol_repo],
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted contradictory scope")
    }
  })
}

///|
async test "queue diagnostics explain missing grants labels paused busy and recent contact" {
  with_protocol_fixture(
    (coordinator, pool, root, run, provider, clock) => {
      let org_repo : @domain.RepoId = { owner: "workshop", name: "demo", }
      let admin = @identity.active_user_by_name(pool, "admin")
      let key = "build"
      coordinator.runtime.set_provider_scope(
        admin,
        provider.id,
        @runtime.ProviderScope::parse("selected"),
        [],
      )
      assert_true(
        coordinator.runtime.queue_reasons(admin, org_repo, run.number)[key]
        is NoAuthorizedProvider,
      )
      ignore(@db_test.add_build_labels(pool, run.id))
      coordinator.runtime.set_provider_scope(
        admin,
        provider.id,
        @runtime.ProviderScope::parse("all"),
        [],
      )
      assert_true(
        coordinator.runtime.queue_reasons(admin, org_repo, run.number)[key]
        is NoMatchingLabels,
      )
      coordinator.runtime.set_provider_labels(admin, provider.id, [
        "self-hosted", "linux", "moonhub-build",
      ])
      coordinator.runtime.set_provider_paused(admin, provider.id, true)
      assert_true(
        coordinator.runtime.queue_reasons(admin, org_repo, run.number)[key]
        is ProvidersPaused,
      )
      assert_true(
        coordinator.runtime.claim(provider_secret, claim_request()) is None,
      )
      coordinator.runtime.set_provider_paused(admin, provider.id, false)
      assert_true(
        coordinator.runtime.queue_reasons(admin, org_repo, run.number)[key]
        is AwaitingClaim,
      )
      assert_true(coordinator.runtime.list_providers(admin)[0].online)
      clock.val += 60000L
      assert_false(coordinator.runtime.list_providers(admin)[0].online)
      assert_true(
        coordinator.runtime.queue_reasons(admin, org_repo, run.number)[key]
        is NoRecentProviderContact,
      )
      let attempt = coordinator.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      ignore(
        coordinator.runtime.start(
          @runtime.parse_attempt_id(attempt.attempt_id),
          attempt_secret,
          1,
        ),
      )
      let queued = create_run(
        pool, root, admin, org_repo, "pipeline", ".github/workflows/build.yml",
      )
      assert_true(
        coordinator.runtime.queue_reasons(admin, org_repo, queued.number)[key]
        is ProvidersBusy,
      )
      assert_true(
        coordinator.runtime
        .queue_reasons(admin, org_repo, run.number)
        .is_empty(),
      )
      @db_test.set_team_role(pool, 3L, @db_test.alice_id, "member")
      assert_true(
        coordinator.runtime.heartbeat(
          @runtime.parse_attempt_id(attempt.attempt_id),
          attempt_secret,
          1,
        ).cancel_requested,
      )
    },
    org=true,
  )
}

///|
async test "queue diagnostics remain authorized and distinguish dependency waiting" {
  with_dag_fixture(
    (coordinator, pool, repo, run, _) => {
      let admin = @identity.active_user_by_name(pool, "admin")
      let reasons = coordinator.runtime.queue_reasons(admin, repo, run.number)
      assert_true(reasons["test"] is WaitingDependencies)
      assert_true(reasons["deploy"] is WaitingDependencies)
      assert_true(reasons["build"] is NoRecentProviderContact)
      try
        ignore(
          coordinator.runtime.queue_reasons(
            @identity.active_user_by_name(pool, "bob"),
            repo,
            run.number,
          ),
        )
      catch {
        @domain.NotFound(_) | @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("exposed another repository queue")
      }
      @db_test.set_team_role(pool, 3L, @db_test.alice_id, "member")
      assert_true(
        coordinator.runtime.queue_reasons(admin, repo, run.number)["build"]
        is RequesterUnavailable,
      )
    },
    org=true,
  )
}

///|
async test "deployment ensure preserves administrator settings despite stale bootstrap configuration" {
  with_protocol_fixture((coordinator, pool, _, _, provider, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    coordinator.runtime.set_provider_scope(
      admin,
      provider.id,
      @runtime.ProviderScope::parse("all"),
      [],
    )
    coordinator.runtime.set_provider_labels(admin, provider.id, [
      "self-hosted", "linux", "moonhub-build",
    ])
    coordinator.runtime.set_provider_paused(admin, provider.id, true)
    for _ in 0..<2 {
      let existing = coordinator.runtime.ensure_provider(
        admin,
        provider.name,
        provider_secret,
        ["self-hosted", "linux", "old-label"],
        [{ owner: "missing", name: "old-repository", }],
        scope=Some(@runtime.ProviderScope::parse("selected")),
        preserve_existing=true,
      )
      assert_eq(existing.id, provider.id)
      assert_eq(existing.scope, @runtime.ProviderScope::parse("all"))
      assert_eq(existing.labels, ["linux", "moonhub-build", "self-hosted"])
      assert_true(existing.paused)
      assert_true(existing.repositories.is_empty())
    }
    coordinator.runtime.set_provider_scope(
      admin,
      provider.id,
      @runtime.ProviderScope::parse("selected"),
      [],
    )
    let existing = coordinator.runtime.ensure_provider(
      admin,
      provider.name,
      provider_secret,
      ["self-hosted", "linux"],
      [protocol_repo],
      scope=Some(@runtime.ProviderScope::parse("all")),
      preserve_existing=true,
    )
    assert_eq(existing.scope, @runtime.ProviderScope::parse("selected"))
    assert_true(existing.repositories.is_empty())
    let created = coordinator.runtime.ensure_provider(
      admin,
      "bootstrap",
      "c".repeat(64),
      ["self-hosted", "linux"],
      [protocol_repo],
      scope=Some(@runtime.ProviderScope::parse("selected")),
      preserve_existing=true,
    )
    assert_eq(created.repositories, ["alice/demo"])
    assert_eq(created.labels, ["linux", "self-hosted"])
    try
      coordinator.runtime.ensure_provider(
        admin,
        provider.name,
        "d".repeat(64),
        ["self-hosted", "linux"],
        [],
        preserve_existing=true,
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("preserve replaced credential")
    }
    coordinator.runtime.revoke_provider(admin, provider.id)
    try
      coordinator.runtime.ensure_provider(
        admin,
        provider.name,
        provider_secret,
        ["self-hosted", "linux"],
        [],
        preserve_existing=true,
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("preserve resurrected revoked provider")
    }
    let replacement = coordinator.runtime.ensure_provider(
      admin,
      provider.name,
      "e".repeat(64),
      ["self-hosted", "linux"],
      [],
      scope=Some(@runtime.ProviderScope::parse("all")),
      preserve_existing=true,
    )
    assert_true(replacement.id != provider.id)
    assert_eq(replacement.name, provider.name)
  })
}
