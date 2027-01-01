///|
async test "repository-relative Markdown images and sized img tags render at viewed revision with strict image verification and auth" {
  @test_support.with_git_test_repo((root, git_dir) => {
    // Two distinct valid minimal PNG payloads (24+ bytes with PNG signature + IHDR).
    let png_v1 = b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x00IEND\xaeB\x60\x82"
    let png_v2 = b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x02\x00\x00\x00\x02\x08\x02\x00\x00\x00\xfd\xd4\x9as\x00\x00\x00\x00IEND\xaeB\x60\x82"
    async fn hash_bytes(dir : String, name : String, bytes : Bytes) -> String {
      let path = root + "/" + name
      @fs.write_file(path, bytes)
      @gitops.merge_git(dir, ["hash-object", "-w", path]).trim().to_owned()
    }
    let img_v1_oid = hash_bytes(git_dir, "v1.png", png_v1)
    let img_v2_oid = hash_bytes(git_dir, "v2.png", png_v2)
    let fake_png_oid = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="<html><script>alert(1)</script></html>",
      )
      .trim()
      .to_owned()
    let svg_oid = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="<svg xmlns=\"http://www.w3.org/2000/svg\" onload=\"alert(1)\"></svg>",
      )
      .trim()
      .to_owned()
    let nested_readme_oid = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="# Guide\n\n![Setup](./images/setup.png)\n\n<img src=\"../assets/logo.png\" alt=\"Logo\" width=\"160\" onerror=\"alert(1)\">\n",
      )
      .trim()
      .to_owned()
    let assets_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{img_v1_oid}\tlogo.png\n",
      )
      .trim()
      .to_owned()
    let images_v1_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{img_v1_oid}\tsetup.png\n100644 blob \{fake_png_oid}\tfake.png\n100644 blob \{svg_oid}\ticon.svg\n",
      )
      .trim()
      .to_owned()
    let docs_v1_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{nested_readme_oid}\tREADME.md\n040000 tree \{images_v1_tree}\timages\n",
      )
      .trim()
      .to_owned()
    let root_v1_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{assets_tree}\tassets\n040000 tree \{docs_v1_tree}\tdocs\n",
      )
      .trim()
      .to_owned()
    let commit_v1 = @gitops.merge_git(git_dir, [
        "commit-tree", root_v1_tree, "-m", "Add docs v1 images",
      ])
      .trim()
      .to_owned()
    let images_v2_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{img_v2_oid}\tsetup.png\n100644 blob \{fake_png_oid}\tfake.png\n100644 blob \{svg_oid}\ticon.svg\n",
      )
      .trim()
      .to_owned()
    let docs_v2_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{nested_readme_oid}\tREADME.md\n040000 tree \{images_v2_tree}\timages\n",
      )
      .trim()
      .to_owned()
    let root_v2_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{assets_tree}\tassets\n040000 tree \{docs_v2_tree}\tdocs\n",
      )
      .trim()
      .to_owned()
    let commit_v2 = @gitops.merge_git(git_dir, [
        "commit-tree", root_v2_tree, "-p", commit_v1, "-m", "Update setup image v2",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/master", commit_v2]),
    )
    @page_test.with_test_app(
      @page_test.pages(browser_pages),
      (port, _, sessions) => {
        // Private repository: unauthenticated redirects to login (303) and non-member Bob gets 404.
        let (anon_res, anon_body) = @http_test.http_get_path(
          port,
          "/alice/demo/raw-image/\{commit_v2}/docs/images/setup.png",
        )
        assert_eq(anon_res.code, 303)
        assert_eq(anon_body, "")
        let (bob_res, _) = @http_test.http_get_path_with_cookie(
          port,
          "/alice/demo/raw-image/\{commit_v2}/docs/images/setup.png",
          sessions.bob,
        )
        assert_eq(bob_res.code, 404)
        // Nested README on historical v1 commit resolves images pinned to commit_v1 (not latest master).
        let (tree_v1_res, tree_v1_html) = @http_test.http_get_path_with_cookie(
          port,
          "/alice/demo/tree/\{commit_v1}/docs",
          sessions.alice,
        )
        assert_eq(tree_v1_res.code, 200)
        assert_true(
          tree_v1_html.contains(
            "<img src=\"/alice/demo/raw-image/\{commit_v1}/docs/images/setup.png\" alt=\"Setup\"",
          ),
        )
        assert_true(
          tree_v1_html.contains(
            "<img src=\"/alice/demo/raw-image/\{commit_v1}/assets/logo.png\" alt=\"Logo\" loading=\"lazy\" decoding=\"async\" width=\"160\">",
          ),
        )
        assert_false(tree_v1_html.contains("alert(1)"))
        // File preview on docs/README.md at master resolves pinned to commit_v2.
        let (blob_v2_res, blob_v2_html) = @http_test.http_get_path_with_cookie(
          port,
          "/alice/demo/blob/master/docs/README.md",
          sessions.alice,
        )
        assert_eq(blob_v2_res.code, 200)
        assert_true(
          blob_v2_html.contains(
            "<img src=\"/alice/demo/raw-image/\{commit_v2}/docs/images/setup.png\" alt=\"Setup\"",
          ),
        )
        // Fetching v1 vs v2 image returns exact distinct verified PNG bytes with strict security headers.
        let client = @http.Client("http://127.0.0.1:" + port.to_string())
        defer client.close()
        let img1_res = client.get(
          "/alice/demo/raw-image/\{commit_v1}/docs/images/setup.png",
          extra_headers={
            "Cookie": sessions.alice.name + "=" + sessions.alice.value,
          },
        )
        let img1_bytes = client.read_all().binary()
        assert_eq(img1_res.code, 200)
        assert_eq(img1_res.headers.get("content-type"), Some("image/png"))
        assert_eq(
          img1_res.headers.get("x-content-type-options"),
          Some("nosniff"),
        )
        assert_eq(
          img1_res.headers.get("content-security-policy"),
          Some("default-src 'none'; sandbox"),
        )
        assert_eq(img1_bytes, png_v1)
        let img2_res = client.get(
          "/alice/demo/raw-image/\{commit_v2}/docs/images/setup.png",
          extra_headers={
            "Cookie": sessions.alice.name + "=" + sessions.alice.value,
          },
        )
        let img2_bytes = client.read_all().binary()
        assert_eq(img2_res.code, 200)
        assert_eq(img2_res.headers.get("content-type"), Some("image/png"))
        assert_eq(img2_bytes, png_v2)
        assert_true(img1_bytes != img2_bytes)
        // Non-image blob with .png extension and unsanitized .svg are rejected with 415 + nosniff.
        for bad_path in ["docs/images/fake.png", "docs/images/icon.svg"] {
          let (bad_res, _) = @http_test.http_get_path_with_cookie(
            port,
            "/alice/demo/raw-image/\{commit_v2}/" + bad_path,
            sessions.alice,
          )
          assert_eq(bad_res.code, 415, msg=bad_path)
          assert_eq(
            bad_res.headers.get("x-content-type-options"),
            Some("nosniff"),
            msg=bad_path,
          )
        }
        // Non-SHA rev is rejected cleanly.
        let (branch_res, _) = @http_test.http_get_path_with_cookie(
          port,
          "/alice/demo/raw-image/master/docs/images/setup.png",
          sessions.alice,
        )
        assert_eq(branch_res.code, 404)
      },
      repo_root=root,
    )
  })
}
