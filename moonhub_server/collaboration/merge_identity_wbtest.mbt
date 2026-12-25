///|
test "noreply local part retains full numeric ID and Git author retains full account name" {
  let key = "a".repeat(63)
  let identity = account_git_identity(@ids.Id::new(9223372036854775807L), key)
  assert_eq(identity.name, key)
  assert_eq(
    identity.email,
    "9223372036854775807+" + "a".repeat(44) + "@users.noreply.moonhub.invalid",
  )
}

///|
async test "queue rebase preserves exact message bytes, authors and offsets across commits" {
  @test_support.with_git_test_repo((_, dir) => {
    let base = @gitops.branch_sha(dir, "master")
    let tree = @gitops.merge_git(dir, ["rev-parse", base + "^{tree}"])
      .trim()
      .to_owned()
    let commits = [
      ("José", "1700000000 -0330", ""),
      ("张三", "1700000001 +0800", "subject\n\nno trailing newline"),
      ("Three", "1700000002 +0545", "message\r\n\r\nbody\n\n\n"),
    ]
    let mut source = base
    for i, (name, date, message) in commits {
      source = @gitops.create_commit(
        dir,
        tree~,
        parents=[source],
        author={ name, email: "user\{i}@example.com", },
        author_date="@" + date,
        committer=@gitops.system_git_identity,
        message~,
        failure_message="source creation failed",
      )
    }
    let revision = @gitops.compare_commits(dir, source, base, "master")
    let actor = account_git_identity(@ids.Id::new(2L), "bob")
    let tip = rebase_queue_commits(dir, revision, tree, actor)
    let replay = @domain.split_lines(
      @gitops.merge_git(dir, ["rev-list", "--reverse", base + ".." + tip]),
    )
    assert_eq(replay.length(), commits.length())
    for i, sha in replay {
      let (name, date, message) = commits[i]
      let raw = @gitops.merge_git(dir, ["cat-file", "commit", sha])
      let (headers, body) = raw.split_once("\n\n").unwrap()
      assert_eq(body.to_owned(), message)
      assert_true(
        headers.contains("author \{name} <user\{i}@example.com> \{date}\n"),
      )
      assert_true(
        headers.contains("committer bob <2+bob@users.noreply.moonhub.invalid> "),
      )
    }
    let fresh = @gitops.merge_git(dir, ["commit-tree", tree]).trim().to_owned()
    assert_eq(
      @gitops.merge_git(dir, ["show", "-s", "--format=format:%an|%cn", fresh]),
      "Moonhub|Moonhub",
    )
  })
}

///|
async test "queue rebase rejects invalid raw bytes, unsupported encodings and lossy metadata" {
  @test_support.with_git_test_repo((root, dir) => {
    let base = @gitops.branch_sha(dir, "master")
    let tree = @gitops.merge_git(dir, ["rev-parse", base + "^{tree}"])
      .trim()
      .to_owned()
    let path = root + "/commit"
    let ident = "User <user@example.com> 1700000000 +0000"
    for
      (name, encoding, bad_bytes) in [
        ("User", "", true),
        ("User", "encoding ISO-8859-1\n", false),
        ("User ", "", false),
      ] {
      @fs.write_file(
        path,
        "tree \{tree}\nparent \{base}\nauthor \{name} <user@example.com> 1700000000 +0000\ncommitter \{ident}\n\{encoding}\nmessage",
      )
      if bad_bytes {
        @fs.write_file(path, b"\xff", create_mode=OpenExisting, append=true)
      }
      let sha = @gitops.merge_git(dir, [
          "hash-object", "-t", "commit", "-w", path,
        ])
        .trim()
        .to_owned()
      let revision = @gitops.compare_commits(dir, sha, base, "master")
      try
        rebase_queue_commits(dir, revision, tree, @gitops.system_git_identity)
      catch {
        @gitops.Failure(message~) =>
          assert_true(bad_bytes && message.contains("UTF-8"))
        @domain.BadRequest(message~) =>
          assert_true(!bad_bytes && message.contains("Rebase"))
        err => raise err
      } noraise {
        _ => fail("lossy replay succeeded")
      }
      assert_eq(@gitops.branch_sha(dir, "master"), base)
    }
  })
}

///|
async test "disabled merger blocks publication and a new job uses its own actor even with an inactive MR author" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@test_support.merge_test_commit(dir, "feature", base, "change\n"))
    let mr = create_merge_request(
      pool, scope, dir, admin, "Change", "", "feature", "master", false,
    )
    enqueue_merge(pool, scope, admin, mr, mr.version)
    @db_test.set_user_status(pool, admin.id, "disabled")
    assert_true(run_next_merge_job(pool, root))
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    let failed = require_merge_request(pool, scope, mr.number)
    assert_eq(failed.job_status, "failed")
    assert_eq(failed.author_name_key, "admin")
    let source = @gitops.branch_sha(dir, "feature")
    let squash = queue_candidate_commit(
      dir,
      failed,
      source,
      base,
      alice,
      "squash",
      Some([]),
    )
    assert_eq(
      @gitops.merge_git(dir, [
        "show", "-s", "--format=format:%an|%ae|%cn|%ce", squash,
      ]),
      "admin|\{admin.id.0}+admin@users.noreply.moonhub.invalid|alice|\{alice.id.0}+alice@users.noreply.moonhub.invalid",
    )
    enqueue_merge(pool, scope, alice, failed, failed.version)
    assert_true(run_next_merge_job(pool, root))
    let merged = require_merge_request(pool, scope, mr.number)
    assert_eq(merged.status, "merged", msg=merged.job_error)
    assert_eq(
      @gitops.merge_git(dir, [
        "show",
        "-s",
        "--format=format:%an|%cn",
        merged.merged_sha,
      ]),
      "alice|alice",
    )
    assert_eq(merged.merged_by.unwrap().id.0, alice.id.0)
  })
}

///|
async test "direct merge publication rechecks a disabled actor after preparing the commit" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, admin, repo)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@test_support.merge_test_commit(dir, "feature", base, "change\n"))
    let mr = create_merge_request(
      pool, scope, dir, admin, "Change", "", "feature", "master", false,
    )
    enqueue_merge(pool, scope, admin, mr, mr.version)
    assert_eq(@store.run_job(pool, mr.id), 1)
    let (actor, revision) = validate_merge_job(
      pool,
      scope,
      dir,
      mr,
      admin.id,
      mr.version,
    )
    let sha = prepare_merge_commit(dir, mr, revision, actor)
    let alice = @identity.active_user_by_name(pool, "alice")
    pool.with_transaction(tx => {
      for
        (id, version, queued) in [
          (alice.id, mr.version, false),
          (admin.id, mr.version + 1L, false),
          (admin.id, mr.version, true),
        ] {
        assert_eq(@store.save_result(tx, sha, mr.id, id, version, queued~), 0)
      }
    })
    @db_test.set_user_status(pool, admin.id, "disabled")
    try
      publish_merge_commit(pool, scope, dir, mr, admin.id, revision, sha)
    catch {
      @domain.Forbidden(message=_) => ()
      err => raise err
    } noraise {
      _ => fail("disabled actor published a prepared commit")
    }
    assert_eq(@store.job(pool, mr.id).unwrap().result_sha, "")
    assert_eq(@gitops.branch_sha(dir, "master"), base)
  })
}

///|
async test "merge batch publication drops a demoted operator and invalidates only dependent candidates" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(dir, "master")
    let mut parent = base
    let mut source = base
    let batch : Array[QueueMerge] = []
    for index, actor in [admin, alice, admin] {
      let branch = "topic-\{index}"
      source = @test_support.merge_test_commit(dir, branch, source, branch)
      let mr = create_merge_request(
        pool, scope, dir, actor, branch, "", branch, "master", false,
      )
      enqueue_merge(pool, scope, actor, mr, mr.version)
      pool.with_transaction(tx => {
        assert_eq(@store.enqueue_merge(tx, mr.id, mr.number), 1)
      })
      let entry = @store.queued(pool, mr.id).unwrap().id
      prepare_queue_group(
        pool,
        dir,
        mr,
        entry,
        base,
        parent,
        merge_revision(pool, mr),
        [],
        actor,
        MergeQueuePolicy::default(),
      )
      let group = @store.queue_group(pool, entry).unwrap()
      parent = group.head_sha
      batch.push({
        mr,
        entry,
        actor: actor.id,
        group: group.id,
        sha: parent,
        source_sha: source,
      })
    }
    @db_test.set_team_role(pool, scope.team_id, alice.id, "member")
    publish_queue_batch(pool, scope, dir, "master", base, batch)
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    for i, item in batch {
      let current = require_merge_request(pool, scope, item.mr.number)
      assert_eq(current.job_status, if i == 1 { "failed" } else { "pending" })
      assert_eq(@store.job(pool, current.id).unwrap().result_sha, "")
      assert_eq(@store.queued(pool, current.id) is Some(_), i != 1)
      assert_eq(@store.queue_group(pool, item.entry) is Some(_), i == 0)
    }
    let failed = require_merge_request(pool, scope, batch[1].mr.number)
    enqueue_merge(pool, scope, admin, failed, failed.version)
    assert_eq(@store.job(pool, failed.id).unwrap().actor_id, admin.id)
  })
}
