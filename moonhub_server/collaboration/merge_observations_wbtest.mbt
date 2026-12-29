///|
async test "review follows a refreshed target only while the merge base is unchanged" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let author = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, author, repo)
    let base = @gitops.branch_sha(dir, "master")
    let first = @test_support.merge_test_commit(dir, "topic", base, "first")
    let head = @test_support.merge_test_commit(dir, "topic", first, "second")
    let mr = create_merge_request(
      pool, scope, dir, author, "Range", "", "topic", "master", false,
    )
    let observed = observed_merge(mr)
    let tip = @test_support.merge_test_commit(dir, "master", base, "other")
    try
      submit_merge_review(
        pool,
        scope,
        dir,
        reviewer,
        mr.number,
        observed.range,
        Approve(""),
      )
    catch {
      ObservationConflict(field=Comparison, ..) => ()
      err => raise err
    } noraise {
      _ => fail("accepted an unprocessed target push")
    }
    let pending = require_merge_request(pool, scope, mr.number)
    assert_eq(merge_comparison_status(pending), "pending")
    try enqueue_merge(pool, scope, dir, author, mr.number, observed) catch {
      ObservationConflict(field=Comparison, ..) => ()
      err => raise err
    } noraise {
      _ => fail("queued a pending comparison")
    }
    let updated = refresh_merge_request(pool, scope, dir, pending)
    assert_eq(updated.merge_base_sha, Some(base))
    try
      submit_merge_review(
        pool,
        scope,
        dir,
        reviewer,
        mr.number,
        observed.range,
        Approve(""),
        target_sha=base,
      )
    catch {
      ObservationConflict(field=Comparison, ..) => ()
      err => raise err
    } noraise {
      _ => fail("accepted a historical target tip")
    }
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      mr.number,
      observed.range,
      Approve(""),
    )
    assert_eq(merge_review_counts(pool, scope, updated), (1L, 0L))
    let integrated = @gitops.merge_git(dir, [
        "commit-tree",
        first + "^{tree}",
        "-p",
        tip,
        "-p",
        first,
        "-m",
        "integrate first",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(dir, [
        "update-ref", "refs/heads/master", integrated, tip,
      ]),
    )
    let changed = refresh_merge_request(pool, scope, dir, updated)
    assert_eq(changed.merge_base_sha, Some(first))
    try
      submit_merge_review(
        pool,
        scope,
        dir,
        reviewer,
        mr.number,
        observed.range,
        Approve(""),
      )
    catch {
      ObservationConflict(field=Base, ..) => ()
      err => raise err
    } noraise {
      _ => fail("approved an unseen range")
    }
    try enqueue_merge(pool, scope, dir, author, mr.number, observed) catch {
      ObservationConflict(field=Base, ..) => ()
      err => raise err
    } noraise {
      _ => fail("merged an unseen range")
    }
    assert_eq(merge_review_counts(pool, scope, changed), (0L, 0L))
    assert_eq(require_merge_request(pool, scope, mr.number).job_status, "")
    assert_eq(@gitops.branch_sha(dir, "topic"), head)
    assert_eq(@gitops.branch_sha(dir, "master"), integrated)
  })
}
