///|
async test "publication recovery follows the durable commit decision and never overwrites an unrelated ref" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let lock = repository_write_lock(root, repo)
    defer lock.close()
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "feature", base, "new")
    let candidate = @test_support.merge_test_commit(
      dir, "test-merge", base, "candidate",
    )
    let tree = @gitops.merge_git(dir, ["rev-parse", base + "^{tree}"])
      .trim()
      .to_owned()
    let next_tree = @gitops.merge_git(dir, ["rev-parse", head + "^{tree}"])
      .trim()
      .to_owned()
    let revision = {
      ..@gitops.compare_branches(dir, "feature", "master"),
      merge_tree: next_tree,
    }
    let before : @gitops.PullRefs = {
      head: base,
      merge: candidate,
      target: candidate,
      tree,
    }
    let after : @gitops.PullRefs = {
      head,
      merge: "",
      target: base,
      tree: next_tree,
    }
    ignore(
      @gitops.merge_git(
        dir,
        ["update-ref", "--stdin"],
        input="create refs/pull/1/head \{base}\ncreate refs/pull/1/merge \{candidate}\ncreate refs/moonhub/current/1/target \{candidate}\ncreate refs/moonhub/current/1/tree \{tree}\ndelete refs/heads/test-merge\n",
      ),
    )
    for committed in [false, true] {
      let id = @repo_db.prepare_publication(pool, scope.id, 1L, before, after)
      // A stopped process leaves the journal and Git transaction intact.
      // Roll back after publication or lose the acknowledgement after COMMIT.
      try {
        pool.with_transaction(tx => {
          @repo_db.commit_publication(tx, id)
          @gitops.publish_pull_comparison(
            dir,
            1L,
            "feature",
            Some(revision),
            id,
            before,
            after,
            retain_range=false,
          )
          if !committed {
            raise @domain.BadRequest(message="rollback")
          }
        })
        raise @domain.BadRequest(message="lost acknowledgement")
      } catch {
        @domain.BadRequest(message~) =>
          assert_eq(
            message,
            if committed {
              "lost acknowledgement"
            } else {
              "rollback"
            },
          )
        err => raise err
      }
      assert_true(@gitops.read_pull_refs(dir, 1L) == after)
      if !committed {
        ignore(@gitops.merge_git(dir, ["gc", "--prune=now"]))
        ignore(
          @gitops.merge_git(dir, [
            "update-ref", "refs/pull/1/head", candidate, head,
          ]),
        )
        try recover_ref_events_locked(pool, scope, dir) catch {
          @gitops.Failure(_) => ()
          err => raise err
        } noraise {
          _ => fail("replaced an unrelated ref")
        }
        assert_eq(@gitops.read_pull_refs(dir, 1L).head, candidate)
        ignore(
          @gitops.merge_git(dir, [
            "update-ref", "refs/pull/1/head", head, candidate,
          ]),
        )
      }
      recover_ref_events_locked(pool, scope, dir)
      recover_ref_events_locked(pool, scope, dir)
      assert_true(
        @gitops.read_pull_refs(dir, 1L) ==
        (if committed { after } else { before }),
      )
      assert_eq(
        @gitops.merge_git(dir, ["for-each-ref", "refs/moonhub/recovery/"]),
        "",
      )
      pool.with_transaction(tx => {
        assert_true(@repo_db.lock_publication(tx, scope.id) is None)
      })
    }
    let stale = { ..revision, target_sha: candidate, }
    try
      with_pull_publication(pool, scope, dir, 1L, "feature", Some(stale), _ => {
        ()
      })
    catch {
      @gitops.InternalFailure(_) => ()
      err => raise err
    } noraise {
      _ => fail("published with a stale branch")
    }
    assert_true(@gitops.read_pull_refs(dir, 1L) == after)
    pool.with_transaction(tx => {
      assert_true(@repo_db.lock_publication(tx, scope.id) is None)
    })
  })
}
