///|
async test "Viewed is personal idempotent read-authorized and follows immutable file identity" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let (base, head) = @test_support.structured_diff_fixture(dir)
    let mr = create_merge_request(
      pool, scope, dir, alice, "Progress", "", "paged-head", "paged-base", false,
    )
    let executor = @gitops.DiffExecutor::new()
    let manifest = executor.manifest(dir, base, head)
    let file = manifest.files[0]
    let set = (actor, state) => {
      set_merge_file_viewed(pool, scope, actor, mr, file, state)
    }
    set(alice, true)
    set(alice, true)
    pool.with_client(client => {
      assert_eq(
        (
          client
          .query_one("SELECT COUNT(*) AS n FROM merge_viewed_file")
          .get_name("n") : Int64),
        1L,
      )
    })
    try set(bob, true) catch {
      @domain.Forbidden(_) | @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("private repository progress was writable by outsider")
    }
    pool.with_client(client => {
      ignore(
        client.execute("UPDATE repository SET visibility='public' WHERE id=?", params=[
          scope.id,
        ]),
      )
    })
    assert_false(@repository.can_access_repository(pool, bob, repo, Write))
    set(bob, true)
    set(alice, false)
    set(alice, false)
    let progress = merge_file_progress(pool, scope, bob, mr, manifest)
    assert_true(
      progress is Object(entries) &&
      entries[file.id] is Object(fields) &&
      fields["viewed"] == Json::boolean(true),
    )
    let alice_progress = merge_file_progress(pool, scope, alice, mr, manifest)
    assert_true(
      alice_progress is Object(entries) &&
      entries[file.id] is Object(fields) &&
      fields["viewed"] == Json::boolean(false),
    )
    set(alice, true)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "paged-head",
        head,
        "different readme\n",
        preserve_files=true,
      ),
    )
    let latest = refresh_merge_request(pool, scope, dir, mr)
    let revision = merge_revision(pool, latest)
    let next = executor.manifest(dir, revision.base_sha, revision.source_sha)
    let unchanged = next.files.iter().find_first(f => f.id == file.id).unwrap()
    assert_eq(unchanged.old_blob, file.old_blob)
    assert_eq(unchanged.new_blob, file.new_blob)
    let next_progress = merge_file_progress(pool, scope, alice, latest, next)
    assert_true(
      next_progress is Object(entries) &&
      entries[file.id] is Object(fields) &&
      fields["viewed"] == Json::boolean(true),
    )
    // A changed content identity has no inherited progress, even at the same path.
    let readme = next.files
      .iter()
      .find_first(f => f.new_path == "README.md")
      .unwrap()
    set_merge_file_viewed(pool, scope, alice, latest, readme, true)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "paged-head",
        revision.source_sha,
        "changed readme again\n",
        preserve_files=true,
      ),
    )
    let changed = refresh_merge_request(pool, scope, dir, latest)
    let changed_revision = merge_revision(pool, changed)
    let changed_manifest = executor.manifest(
      dir,
      changed_revision.base_sha,
      changed_revision.source_sha,
    )
    let changed_readme = changed_manifest.files
      .iter()
      .find_first(f => f.new_path == "README.md")
      .unwrap()
    assert_true(changed_readme.id != readme.id)
    let changed_progress = merge_file_progress(
      pool, scope, alice, changed, changed_manifest,
    )
    assert_true(
      changed_progress is Object(entries) &&
      entries[changed_readme.id] is Object(fields) &&
      fields["viewed"] == Json::boolean(false),
    )
    pool.with_client(client => {
      ignore(
        client.execute("DELETE FROM merge_request WHERE id=?", params=[mr.id]),
      )
      assert_eq(
        (
          client
          .query_one("SELECT COUNT(*) AS n FROM merge_viewed_file")
          .get_name("n") : Int64),
        0L,
      )
    })
  })
}
