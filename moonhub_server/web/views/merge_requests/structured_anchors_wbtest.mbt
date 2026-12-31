///|
async test "old comment and source links locate later file pages for add delete rename and commit anchors" {
  let executor = @gitops.DiffExecutor::new(
    worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
  )
  @repo_test.with_repository_test_app(
    @page_test.pages(merge_pages),
    (port, pool, root, sessions) => {
      let cookie = sessions.alice
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let (base, head) = @test_support.structured_diff_fixture(dir)
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "Paged comments", "", "paged-head", "paged-base",
        false,
      )
      ignore(@gitops.run_git(dir, ["replace", head, base]))
      let manifest = executor.manifest(
        dir,
        base,
        head,
        page=2,
        object_mode=RawObjects,
      )
      let cases = [
        ("z-add.txt", "new", None),
        ("z-delete.txt", "old", None),
        ("z-old.txt", "old", None),
        ("z-new.txt", "new", Some(head)),
      ]
      let targets = []
      for (path, side, commit) in cases {
        let file = manifest.files
          .iter()
          .find_first(f => {
            (if side == "old" { f.old_path } else { f.new_path }) == path
          })
          .unwrap()
        let result = executor.file(
          dir,
          manifest,
          file.id,
          @gitops.diff_options(mode="line"),
          object_mode=RawObjects,
        )
        let hunk = result.document.unwrap().sections[0].hunks[0]
        let prepared = @collaboration.prepare_anchored_merge_discussion(
          pool,
          scope,
          actor,
          mr,
          dir,
          Activity(mr.range_activity_id),
          commit,
          path,
          side,
          1L,
          1L,
          "Saved later-page comment",
          structured=(
            executor,
            {
              file_id: file.id,
              document_id: result.document_id,
              hunk_id: hunk.id,
              page: 2,
              options: result.options,
            },
          ),
        )
        let id = @collaboration.create_prepared_merge_discussion(
          pool, scope, actor, mr, prepared,
        )
        let reply = @collaboration.reply_merge_discussion(
          pool, scope, actor, mr, id, "Saved reply",
        )
        targets.push((id, reply, file.id, commit.unwrap_or("")))
      }
      let (coords, _) = review_fixture(pool, scope)
      // Keep every anchor on its original range after a new source push.
      let advanced = @test_support.merge_test_commit(
        dir,
        "paged-head",
        head,
        "new version\n",
        preserve_files=true,
      )
      let latest = @collaboration.refresh_merge_request(pool, scope, dir, mr)
      assert_eq(latest.head_sha, Some(advanced))
      let (thread, reply, _, _) = targets[0]
      let (conversation, timeline) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/merge-requests/1?tab=discussion&discussion=\{thread}&comment=\{reply}",
        cookie,
      )
      assert_eq(conversation.code, 200)
      assert_true(
        timeline.contains("Conversation <span class=\"pr-tab-count\">8</span>"),
      )
      assert_true(timeline.contains("id=\"comment-\{reply}\""))
      assert_true(timeline.contains("?tab=changes&amp;commit="))
      assert_true(timeline.contains("Updating comment positions"))
      assert_true(timeline.contains(">Refresh</a>"))
      for (id, reply, file_id, commit) in targets {
        for
          suffix in ["&comment=\{reply}", "&code=\{id}&page=1&file_id=\{base}"] {
          let (response, _) = @http_test.http_get_path_with_cookie(
            port,
            "/alice/demo/merge-requests/1?discussion=\{id}&discussion_page=3&commit_page=2&filter=unresolved\{suffix}",
            cookie,
          )
          assert_eq(response.code, 303)
          let location = response.headers.get("location").unwrap()
          assert_true(location.contains("\{coords}&commit=\{commit}"))
          assert_true(location.contains("discussion=\{id}&discussion_page=3"))
          assert_true(location.contains("&commit_page=2&filter=unresolved"))
          assert_true(location.contains("&page=2&file_id=\{file_id}"))
          if suffix.contains("code=") {
            assert_true(location.contains("&code=\{id}#diff-code"))
          } else {
            assert_true(location.contains("&comment=\{reply}#comment-\{reply}"))
          }
          let (loaded, html) = @http_test.http_get_path_with_cookie(
            port,
            location.split("#").next().unwrap().to_owned(),
            cookie,
          )
          assert_eq(loaded.code, 200)
          assert_true(html.contains("data-selected=\"{&quot;protocol&quot;"))
          assert_true(html.contains("Saved later-page comment"))
          assert_true(html.contains("data-diff-fallback"))
          let page_url = @http_test.extract_attr(
            html, "moonhub-structured-diff", "data-page-url=\"",
          ).replace_all(old="&amp;", new="&")
          let view_url = @http_test.extract_attr(
            html, "moonhub-structured-diff", "data-view-url=\"",
          ).replace_all(old="&amp;", new="&")
          assert_true(view_url.contains("&page=2&file_id=\{file_id}"))
          assert_true(
            page_url.contains("?commit=\{commit}&\{coords}&tab=changes"),
          )
          assert_true(
            page_url.contains(
              "&commit_page=2&filter=unresolved&discussion=\{id}",
            ),
          )
          assert_true(!page_url.contains("&page="))
          assert_true(!page_url.contains("&file_id="))
          assert_true(!page_url.contains("&code="))
          if suffix.contains("code=") {
            assert_true(view_url.contains("&code=\{id}"))
            assert_true(page_url.contains("&discussion_page=3"))
          } else {
            assert_true(page_url.contains("&comment=\{reply}"))
            // Reply location is resolved, even if the requested page is stale.
            assert_true(page_url.contains("&discussion_page=1"))
          }
          for mode in ["lexical", "ast", "line"] {
            let link = view_url +
              "&mode=\{mode}&ignore_comments=true&ignore_tests=true#diff-code"
            assert_true(
              html.contains(
                "href=\"\{link.replace_all(old="&", new="&amp;")}\"",
              ),
            )
          }
          // Follow the generated pagination URL with discussion/reply context:
          // an explicit page and no code must not relocate back to the anchor.
          let (paged, _) = @http_test.http_get_path_with_cookie(
            port,
            page_url +
            "&page=1&mode=ast&ignore_comments=false&ignore_tests=false",
            cookie,
          )
          assert_eq(paged.code, 200)
          // Refresh is already canonical, not a repeated redirect.
          let (refreshed, _) = @http_test.http_get_path_with_cookie(
            port,
            location.split("#").next().unwrap().to_owned(),
            cookie,
          )
          assert_eq(refreshed.code, 200)
        }
        let (response, html) = @http_test.http_get_path_with_cookie(
          port,
          "/alice/demo/merge-requests/1?tab=changes&\{coords}&commit=\{commit}&discussion=\{id}&page=1",
          cookie,
        )
        assert_eq(response.code, 200)
        assert_true(html.contains("&quot;page&quot;:1"))
        assert_true(html.contains("data-selected=\"\""))
      }
      // A stale/corrupt legacy path keeps its discussion and saved snippet visible.
      let (id, _, _, _) = targets[0]
      let original = @collaboration.merge_discussion(pool, scope, actor, mr, id).anchor.unwrap()
      let id : Int64 = {
        let id : Int64 = @db_test.seed_anchor_comment(
          pool,
          mr.id,
          actor.id,
          "Saved later-page comment",
        )
        ignore(
          @db_test.change_discussion_anchor(
            pool,
            Json(original).stringify(),
            id,
          ),
        )
        id
      }
      let (response, html) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/merge-requests/1?tab=changes&\{coords}&discussion=\{id}&code=\{id}&file_id=stale-file",
        cookie,
      )
      assert_eq(response.code, 200)
      assert_true(html.contains("The commented file is unavailable"))
      assert_true(html.contains("Saved later-page comment"))
    },
    moondiff=true,
    diff_executor=executor,
  )
}
