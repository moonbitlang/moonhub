///|
fn retention_csrf_token(body : String) -> String {
  let marker = "name=\"csrf_token\" value=\""
  let rest = body.split_once(marker).unwrap().1
  rest.split_once("\"").unwrap().0.to_owned()
}

///|
async test "Repository retention page enforces manager access, previews read-only, saves policy, and runs cleanup" {
  @test_support.with_git_test_repo((root, _) => {
    @page_test.with_test_app(
      retention_module,
      (port, pool, sessions) => {
        ignore(@test_support.move_demo_to_workshop(pool, root))
        let git_dir = root + "/workshop/demo.git"
        let alice = sessions.alice
        let bob = sessions.bob
        let base = "/workshop/demo/settings/retention"
        let sha = @gitops.commit_at_ref(git_dir, "HEAD").unwrap()
        let blob = @gitops.merge_git(
            git_dir,
            ["hash-object", "-w", "--stdin"],
            input="archive-payload-1",
          )
          .trim()
          .to_owned()
        let (_, attempt_id) = @db_test.seed_retention_completed_run(
          pool,
          1L,
          sha,
          "refs/moonhub/pipelines/ui-old",
          "2020-01-01 00:00:00",
          log_text="old ui log\n",
        )
        ignore(
          @gitops.merge_git(git_dir, [
            "update-ref", "refs/moonhub/pipelines/ui-old", sha,
          ]),
        )
        ignore(
          @gitops.merge_git(git_dir, [
            "update-ref", "refs/moonhub/source-archives/ui-old", blob,
          ]),
        )

        // Outsider gets 404, ordinary team member gets 403.
        let (outsider, _) = @http_test.http_get_path_with_cookie(
          port, base, bob,
        )
        assert_eq(outsider.code, 404)
        @db_test.add_team_member(pool, 3L, @db_test.bob_id.0, "member")
        let (member_res, _) = @http_test.http_get_path_with_cookie(
          port, base, bob,
        )
        assert_eq(member_res.code, 403)

        // Manager preview GET is read-only and reports usage, quota note, and reclaimable counts.
        let (get_res, body) = @http_test.http_get_path_with_cookie(
          port,
          "\{base}?log_days=7&archive_days=7&ref_days=7",
          alice,
        )
        assert_eq(get_res.code, 200)
        assert_true(body.contains("Storage &amp; retention"))
        assert_true(body.contains("separately from disk space"))
        assert_true(
          body.contains("1 attempts; run results and links remain intact"),
        )
        assert_true(body.contains("1 archive refs"))
        assert_eq(
          @db_test.retention_attempt_log_state(pool, attempt_id).logs_expired_at,
          None,
        )

        // Save policy requires valid CSRF token.
        let token = retention_csrf_token(body)
        let (bad_csrf, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{base}/policy",
          "csrf_token=invalid&log_days=30&archive_days=14&ref_days=60",
          alice,
        )
        assert_eq(bad_csrf.code, 403)
        let (saved_res, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{base}/policy",
          "csrf_token=\{token}&log_days=30&archive_days=14&ref_days=60",
          alice,
        )
        assert_eq(saved_res.code, 303)
        assert_eq(
          saved_res.headers.get("location"),
          Some("\{base}?notice=saved"),
        )

        // Run cleanup expires the old log and deletes the old archive & pin refs.
        let (clean_res, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{base}/cleanup",
          "csrf_token=\{token}&log_days=30&archive_days=14&ref_days=60",
          alice,
        )
        assert_eq(clean_res.code, 303)
        assert_eq(
          clean_res.headers.get("location"),
          Some("\{base}?notice=cleaned"),
        )
        let state = @db_test.retention_attempt_log_state(pool, attempt_id)
        assert_true(state.logs_expired_at is Some(_))
        assert_eq(state.chunk_count, 0L)
        assert_eq(
          @gitops.merge_git(git_dir, ["for-each-ref", "refs/moonhub/"]).trim(),
          "",
        )
      },
      repo_root=root,
    )
  })
}
