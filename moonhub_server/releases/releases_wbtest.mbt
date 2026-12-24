///|
async test "draft assets publish immutable versions preserve bytes and reclaim deleted uploads" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let access = access(repo, Some(actor))
    let now = Ref(1000L)
    let service = Service::new(pool, root, clock=() => now.val)
    let sha = @gitops.branch_sha(repo.git_dir(root), "master")
    let release = service.create(access, "v1.0.0", sha, "Release", "notes")
    try service.latest(access) catch {
      @domain.NotFound(message~) => assert_eq(message, "no published release")
      err => raise err
    } noraise {
      _ => fail("expected no published release")
    }
    assert_true(release.draft)
    let sent = Ref(false)
    let asset = service.upload(
      access,
      release.id,
      "app.zip",
      "Installer",
      "application/zip",
      () => {
        if sent.val {
          None
        } else {
          sent.val = true
          Some(Bytes::make(9 * 1024 * 1024, b'C'))
        }
      },
    )
    assert_eq(asset.size, 9437184L)
    assert_eq(service.get(access, release.id).assets.length(), 1)
    let published = service.publish(access, release.id)
    assert_true(!published.draft)
    assert_eq(service.latest(access).id, release.id)
    assert_eq(
      @gitops.merge_git(repo.git_dir(root), ["rev-parse", "refs/tags/v1.0.0"])
      .trim()
      .to_owned(),
      sha,
    )
    let read : Array[Byte] = []
    service.download(access, asset.id, (_, reader, recheck) => {
      while reader.read() is Some(bytes) {
        recheck()
        read.push_iter(bytes.iter())
      }
    })
    assert_eq(read.length(), 9437184)
    try service.delete_asset(access, asset.id) catch {
      Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("published asset was deleted")
    }
    try ignore(service.edit(access, release.id, title="changed")) catch {
      Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("published release changed")
    }
    now.val = 2000000000000L
    service.cleanup()
    assert_eq(service.get(access, release.id).assets.length(), 1)
    let temporary = service.create(access, "v2.0.0", sha, "Draft", "notes")
    let sent2 = Ref(false)
    let disposable = service.upload(
      access,
      temporary.id,
      "old.zip",
      "",
      "application/zip",
      () => {
        if sent2.val {
          None
        } else {
          sent2.val = true
          Some(b"temporary")
        }
      },
    )
    service.delete_asset(access, disposable.id)
    now.val += 600001L
    service.cleanup()
    now.val += 600001L
    service.cleanup()
    try service.download(access, disposable.id, (_, _, _) => ()) catch {
      @domain.NotFound(message~) =>
        assert_eq(message, "release asset not found")
      err => raise err
    } noraise {
      _ => fail("expected release asset not found")
    }
    assert_true(service.get(access, temporary.id).assets.is_empty())
    assert_true(@db_test.release_garbage_count(pool) == 0)
  })
}

///|
async test "edit and publish leave the original draft and source ref after a conflict" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scoped = access(repo, Some(actor))
    let service = Service::new(pool, root)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let target = @test_support.merge_test_commit(
      dir, "release-target", base, "different commit",
    )
    let before = service.create(
      scoped, "v1.0.0", base, "Original", "Original notes",
    )
    let sent = Ref(false)
    let asset = service.upload(
      scoped,
      before.id,
      "app.zip",
      "",
      "application/zip",
      () => {
        if sent.val {
          None
        } else {
          sent.val = true
          Some(b"fixture")
        }
      },
    )
    let refs = @gitops.merge_git(dir, [
      "for-each-ref", "refs/moonhub/releases", "refs/tags",
    ])
    try
      ignore(
        service.edit(
          scoped,
          before.id,
          title="Updated",
          body="New notes",
          target~,
          publication=Publish(Unpinned),
        ),
      )
    catch {
      Conflict(message) =>
        assert_true(message.contains("target a different commit"))
      err => raise err
    } noraise {
      _ => fail("published with an asset for the previous commit")
    }
    let after = service.get(scoped, before.id)
    assert_true(after.draft)
    assert_eq(after.title, before.title)
    assert_eq(after.body, before.body)
    assert_eq(after.commit_sha, before.commit_sha)
    assert_eq(after.revision, before.revision)
    assert_eq(after.assets[0].id, asset.id)
    assert_eq(
      @gitops.merge_git(dir, [
        "for-each-ref", "refs/moonhub/releases", "refs/tags",
      ]),
      refs,
    )

    service.delete_asset(scoped, asset.id)
    let published = service.edit(
      scoped,
      before.id,
      title="Updated",
      body="New notes",
      target~,
      publication=Publish(Latest),
    )
    assert_false(published.draft)
    assert_eq(published.title, "Updated")
    assert_eq(published.body, "New notes")
    assert_eq(published.commit_sha, target)
    assert_eq(published.revision, before.revision + 1L)
    assert_eq(service.latest(scoped).id, published.id)
    assert_eq(
      @gitops.merge_git(dir, ["rev-parse", "refs/tags/v1.0.0"])
      .trim()
      .to_owned(),
      target,
    )
  })
}

///|
async test "a non-commit tag rejects publication without leaving a tag intent" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scoped = access(repo, Some(actor))
    let service = Service::new(pool, root)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let draft = service.create(scoped, "v1.0.0", base, "Original", "")
    let tag = "refs/tags/v1.0.0"
    let tree = @gitops.merge_git(dir, ["rev-parse", base + "^{tree}"])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(dir, ["update-ref", tag, tree]))
    ignore(@db_test.seed_release_webhook(pool, actor.id))
    try
      ignore(
        service.edit(
          scoped,
          draft.id,
          title="Edited",
          publication=Publish(Unpinned),
        ),
      )
    catch {
      Conflict(message) => assert_true(message.contains("different commit"))
      err => raise err
    } noraise {
      _ => fail("published a release against an existing non-commit tag")
    }
    let after = service.get(scoped, draft.id)
    assert_true(after.draft)
    assert_eq(after.title, draft.title)
    assert_eq(after.revision, draft.revision)
    assert_eq(
      @gitops.merge_git(dir, ["rev-parse", tag]).trim().to_owned(),
      tree,
    )
    assert_true(@db_test.tag_intent_count(pool, tag) == 0)
  })
}

///|
async test "failed publication rolls back a newly created tag" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let blocked = access(repo, Some(actor), can_trigger_workflows=() => {
      raise @domain.Forbidden(
        message="authorization changed during publication",
      )
    })
    let service = Service::new(pool, root)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let before = service.create(blocked, "v1.0.0", base, "Original", "")
    try
      ignore(
        service.edit(
          blocked,
          before.id,
          title="Updated",
          publication=Publish(Unpinned),
        ),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("published after authorization changed")
    }
    assert_true(
      @gitops.merge_git(dir, ["for-each-ref", "refs/tags/v1.0.0"]).is_empty(),
    )
    let after = service.get(blocked, before.id)
    assert_true(after.draft)
    assert_eq(after.title, before.title)
    assert_eq(after.revision, before.revision)
  })
}

///|
async test "release upload rechecks rights and concurrent target publication" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let allowed = Ref(true)
    let scoped = access(repo, Some(actor), recheck=_ => {
      guard allowed.val else { raise @domain.Forbidden(message="revoked") }
    })
    let service = Service::new(pool, root)
    let sha = @gitops.branch_sha(repo.git_dir(root), "master")
    let release = service.create(scoped, "v1.0.1", sha, "Draft", "")
    try
      ignore(
        service.upload(scoped, release.id, "file.zip", "", "application/zip", () => {
          allowed.val = false
          Some(b"secret")
        }),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("revoked upload finalized")
    }
    allowed.val = true
    assert_true(service.get(scoped, release.id).assets.is_empty())
    let read_only = access(repo, Some(actor), recheck=write => {
      guard !write else { raise @domain.Forbidden(message="read only") }
    })
    try ignore(service.get(read_only, release.id)) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("read token saw draft")
    }
    try ignore(service.create(read_only, "v2", sha, "", "")) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("read token created release")
    }
  })
}

///|
async test "configured filesystem release namespaces are excluded from legacy CI orphan scanning" {
  @test_support.with_repository_test_data((pool, root) => {
    let shared = root + "/.pipeline-artifacts"
    let config = @storage.Config::parse({
      "artifacts": "shared",
      "caches": "shared",
      "backends": { "shared": { "type": "fs", "root": shared } },
    })
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let service = Service::new(pool, root, storage=config)
    let r = service.create(
      access(repo, Some(actor)),
      "v6.0.0",
      @gitops.branch_sha(repo.git_dir(root), "master"),
      "Release",
      "",
    )
    let sent = Ref(false)
    let a = service.upload(
      access(repo, Some(actor)),
      r.id,
      "file.zip",
      "",
      "application/zip",
      () => {
        if sent.val {
          None
        } else {
          sent.val = true
          Some(b"retained release")
        }
      },
    )
    let visited = Ref(0)
    config
    .resolve(config.artifacts, legacy_root=shared)
    .visit_filesystem_namespaces(_ => {
      visited.val += 1
      true
    })
    assert_eq(visited.val, 0)
    assert_true(a.storage_key.has_prefix("release_"))
  })
}

///|
async test "release pages group ready assets in ID order and include the lookahead release" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "public", }
    let writer = access(repo, Some(actor))
    let reader = access(repo, None)
    let service = Service::new(pool, "")
    @db_test.seed_release_pages(pool)
    let page = service.list(reader, per_page=100, lookahead=true)
    assert_eq(page.length(), 101)
    for index, release in page {
      assert_eq(release.tag, "v\{102 - index}")
      if index == 0 || index == 100 {
        assert_eq(release.assets.map(a => a.name), ["z", "a"])
        assert_true(release.assets.all(a => a.release_id == release.id))
      } else {
        assert_true(release.assets.is_empty())
      }
    }
    let second = service.list(reader, page=2, per_page=100)
    assert_eq(second.map(r => r.tag), ["v2", "v1"])
    assert_eq(second[0].assets.map(a => a.id), page[100].assets.map(a => a.id))
    assert_true(service.list(reader, page=3, per_page=100).is_empty())
    let drafts = service.list(writer, per_page=1)
    assert_eq(drafts.length(), 1)
    assert_eq(drafts[0].tag, "v103")
    assert_eq(drafts[0].assets.map(a => a.name), ["z", "a"])
    let detail = service.get(writer, drafts[0].id)
    assert_eq(detail.assets.map(a => a.id), drafts[0].assets.map(a => a.id))
  })
}
