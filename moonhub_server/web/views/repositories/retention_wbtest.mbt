///|
fn retention_input_value(body : String, name : String) -> String {
  let marker = "name=\"\{name}\" value=\""
  let rest = body.split_once(marker).unwrap().1
  rest.split_once("\"").unwrap().0.to_owned()
}

///|
async test "Repository retention page enforces manager access, previews read-only, rejects stale or unconfirmed cleanup, and runs verified cleanup" {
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
        let old_blob = @gitops.merge_git(
            git_dir,
            ["hash-object", "-w", "--stdin"],
            input="archive-payload-old",
          )
          .trim()
          .to_owned()
        let recent_blob = @gitops.merge_git(
            git_dir,
            ["hash-object", "-w", "--stdin"],
            input="archive-payload-recent",
          )
          .trim()
          .to_owned()
        let (_, old_attempt_id) = @db_test.seed_retention_completed_run(
          pool,
          1L,
          sha,
          "refs/moonhub/pipelines/ui-old",
          "2020-01-01 00:00:00",
          log_text="old ui log\n",
        )
        let (_, mid_attempt_id) = @db_test.seed_retention_completed_run(
          pool,
          2L,
          sha,
          "refs/moonhub/pipelines/ui-mid",
          "2026-12-20 00:00:00",
          log_text="mid ui log\n",
        )
        for
          pair in [
            ("refs/moonhub/pipelines/ui-old", sha),
            ("refs/moonhub/source-archives/ui-old", old_blob),
            ("refs/moonhub/pipelines/ui-mid", sha),
            ("refs/moonhub/source-archives/ui-mid", recent_blob),
          ] {
          ignore(@gitops.merge_git(git_dir, ["update-ref", pair.0, pair.1]))
        }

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

        // Save 30-day policy for logs & refs, blank (keep) for archives.
        let (init_res, init_body) = @http_test.http_get_path_with_cookie(
          port, base, alice,
        )
        assert_eq(init_res.code, 200)
        let token = retention_input_value(init_body, "csrf_token")
        let (bad_csrf, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{base}/policy",
          "csrf_token=invalid&log_days=30&archive_days=&ref_days=30",
          alice,
        )
        assert_eq(bad_csrf.code, 403)
        let (saved_res, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{base}/policy",
          "csrf_token=\{token}&log_days=30&archive_days=&ref_days=30",
          alice,
        )
        assert_eq(saved_res.code, 303)

        // Preview at 7 days shows diff against saved 30-day policy and makes no changes.
        let (get_7, body_7) = @http_test.http_get_path_with_cookie(
          port,
          "\{base}?log_days=7&archive_days=&ref_days=7",
          alice,
        )
        assert_eq(get_7.code, 200)
        assert_true(body_7.contains("differs from saved policy (30 days)"))
        assert_true(
          body_7.contains("2 attempts; run results and links remain intact"),
        )
        let preview_token_7 = retention_input_value(body_7, "preview_token")

        // Stale submission (edited 7 -> 30 without re-previewing) is rejected with 400 and deletes NOTHING!
        let (mismatch_res, mismatch_body) = @http_test.http_post_path_with_cookie(
          port,
          "\{base}/cleanup",
          "csrf_token=\{token}&preview_token=\{preview_token_7}&preview_log_days=7&preview_archive_days=&preview_ref_days=7&log_days=30&archive_days=&ref_days=30&confirm_cleanup=1",
          alice,
        )
        assert_eq(mismatch_res.code, 400)
        assert_true(
          mismatch_body.contains(
            "Retention values changed since the last preview",
          ),
        )
        assert_eq(
          @db_test.retention_attempt_log_state(pool, old_attempt_id).logs_expired_at,
          None,
        )
        assert_eq(
          @db_test.retention_attempt_log_state(pool, mid_attempt_id).logs_expired_at,
          None,
        )

        // Forged/stale preview_token for 30 days using 7-day token is rejected with 400 and deletes NOTHING!
        let (stale_tok_res, stale_tok_body) = @http_test.http_post_path_with_cookie(
          port,
          "\{base}/cleanup",
          "csrf_token=\{token}&preview_token=\{preview_token_7}&preview_log_days=30&preview_archive_days=&preview_ref_days=30&log_days=30&archive_days=&ref_days=30&confirm_cleanup=1",
          alice,
        )
        assert_eq(stale_tok_res.code, 400)
        assert_true(
          stale_tok_body.contains("Cleanup preview is stale or invalid"),
        )

        // Fresh preview at 30 days (archives blank = keep): missing confirmation is rejected with 400.
        let (get_30, body_30) = @http_test.http_get_path_with_cookie(
          port,
          "\{base}?log_days=30&archive_days=&ref_days=30",
          alice,
        )
        assert_eq(get_30.code, 200)
        assert_true(
          body_30.contains("1 attempts; run results and links remain intact"),
        )
        let preview_token_30 = retention_input_value(body_30, "preview_token")
        let (unconfirmed_res, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{base}/cleanup",
          "csrf_token=\{token}&preview_token=\{preview_token_30}&preview_log_days=30&preview_archive_days=&preview_ref_days=30&log_days=30&archive_days=&ref_days=30",
          alice,
        )
        assert_eq(unconfirmed_res.code, 400)
        assert_eq(
          @db_test.retention_attempt_log_state(pool, old_attempt_id).logs_expired_at,
          None,
        )

        // Confirmed cleanup at 30 days expires ONLY the old log, keeps mid log AND both archives (archive_days=keep)!
        let (clean_res, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{base}/cleanup",
          "csrf_token=\{token}&preview_token=\{preview_token_30}&preview_log_days=30&preview_archive_days=&preview_ref_days=30&log_days=30&archive_days=&ref_days=30&confirm_cleanup=1",
          alice,
        )
        assert_eq(clean_res.code, 303)
        assert_eq(
          clean_res.headers.get("location"),
          Some("\{base}?notice=cleaned"),
        )
        assert_true(
          @db_test.retention_attempt_log_state(pool, old_attempt_id).logs_expired_at
          is Some(_),
        )
        assert_eq(
          @db_test.retention_attempt_log_state(pool, mid_attempt_id).logs_expired_at,
          None,
        )
        // Because archive_days was blank (keep), both archive refs and paired pipeline pins stay intact.
        let refs_after = @gitops.merge_git(git_dir, [
          "for-each-ref", "refs/moonhub/",
        ])
        assert_true(refs_after.contains("refs/moonhub/source-archives/ui-old"))
        assert_true(refs_after.contains("refs/moonhub/source-archives/ui-mid"))
      },
      repo_root=root,
    )
  })
}
