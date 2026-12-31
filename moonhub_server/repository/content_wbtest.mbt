///|
async test "offline PR archive audit uses the registered repository and the retained activity" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = resolve_repository_dir(root, repo)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = repository_scope(pool, alice, repo)
    let sha = @test_support.merge_test_commit(
      dir,
      "private",
      @gitops.branch_sha(dir, "master"),
      "retained only\n",
    )
    let internal = "refs/moonhub/pipelines/private"
    ignore(@gitops.merge_git(dir, ["update-ref", internal, sha]))
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/private"]))
    for revision in [internal, sha] {
      try resolve_content_ref(pool, scope, dir, Some(revision)) catch {
        @domain.NotFound(_) => ()
        err => raise err
      } noraise {
        _ => fail("internal pipeline commit was readable by repository ref")
      }
    }
    @db_test.seed_archive_activity(pool, sha)
    assert_eq(reconcile_pull_archive(pool, root, repo, apply=false), (1, 0))
    assert_eq(reconcile_pull_archive(pool, root, repo, apply=true), (1, 0))
    assert_eq(reconcile_pull_archive(pool, root, repo, apply=false), (0, 0))
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", internal]))
    ignore(@gitops.merge_git(dir, ["gc", "--prune=now"]))
    assert_eq(resolve_content_ref(pool, scope, dir, Some(sha)), Some(sha))
    let other = repository_scope(pool, alice, {
      owner: "alice",
      name: "public",
    })
    // Even if objects are shared, another repository cannot authorize this SHA.
    try resolve_content_ref(pool, other, dir, Some(sha)) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted another repository's retained SHA")
    }
    assert_true(
      @repo_db.find_pull_request_commit(
        pool,
        @domain.RepositoryId::new(1L),
        sha,
      )
      is Some(_),
    )
    assert_true(
      @repo_db.find_pull_request_commit(
        pool,
        @domain.RepositoryId::new(2L),
        sha,
      )
      is None,
    )
  })
}

///|
async test "indexed content authorization matches readable archive consumers and excludes private pins" {
  @db_test.with_ssh_test_db(pool => {
    let matrix = @db_test.archive_read_matrix(pool)
    for (sha, readable) in matrix {
      let private_pin = if sha.has_prefix("14") {
        true
      } else if sha.has_prefix("10") ||
        sha.has_prefix("11") ||
        sha.has_prefix("12") ||
        sha.has_prefix("13") {
        false
      } else {
        "45abe".contains(sha[:1].to_owned())
      }
      assert_eq(readable, !private_pin, msg=sha)
      for id in [1L, 2L] {
        let found = @repo_db.find_pull_request_commit(
          pool,
          @domain.RepositoryId::new(id),
          sha,
        )
        assert_eq(found is Some(_), readable && id == 1L, msg=sha)
      }
    }
  })
}
