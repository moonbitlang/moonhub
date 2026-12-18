///|
pub suberror Conflict {
  Conflict(String)
}

///|
pub struct Access {
  repo : @domain.RepoId
  actor : @domain.CurrentUser?
  recheck : async (Bool) -> Unit
  can_trigger_workflows : async () -> Bool
}

///|
pub fn access(
  repo : @domain.RepoId,
  actor : @domain.CurrentUser?,
  recheck~ : async (Bool) -> Unit = _ => (),
  can_trigger_workflows~ : async () -> Bool = () => false,
) -> Access {
  { repo, actor, recheck, can_trigger_workflows, }
}

///|
pub struct Service {
  pool : @database.Database
  root : String
  storage : @storage.Config?
  clock : () -> Int64
}

///|
pub fn Service::new(
  pool : @database.Database,
  root : String,
  storage? : @storage.Config,
  clock~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
) -> Service {
  { pool, root, storage, clock, }
}

///|
pub(all) struct Asset {
  id : Int64
  release_id : Int64
  name : String
  label : String
  media_type : String
  size : Int64
  digest : String
  created_at : String
  priv location : String
  priv storage_key : String
}

///|
pub(all) struct Release {
  id : Int64
  tag : String
  commit_sha : String
  title : String
  body : String
  draft : Bool
  prerelease : Bool
  revision : Int64
  author : String
  created_at : String
  published_at : String?
  assets : Array[Asset]
}

///|
async fn Service::authorize(
  self : Service,
  access : Access,
  write : Bool,
) -> Int64 {
  (access.recheck)(write)
  if write {
    guard access.actor is Some(actor) else {
      raise @domain.Unauthorized(message="release writer required")
    }
    @repository.authorize_repository(self.pool, actor, access.repo, Write)
  } else {
    guard @repository.can_read_repository(self.pool, access.actor, access.repo) else {
      raise @domain.NotFound(message="release not found or access denied")
    }
  }
  self.pool.with_client(c => {
    c
    .query_one(
      "SELECT r.id FROM repository r JOIN team t ON t.id=r.team_id WHERE t.name_key=? AND r.name=? AND r.ready=1",
      params=[access.repo.owner, access.repo.name],
    )
    .get_name("id")
  })
}

///|
async fn Service::writer(self : Service, access : Access) -> Bool {
  ignore(self.authorize(access, true)) catch {
    _ => return false
  }
  true
}

///|
fn asset(row : @database.DbRow) -> Asset raise {
  {
    id: row.get_name("id"),
    release_id: row.get_name("release_id"),
    name: row.get_name("name"),
    label: row.get_name("label"),
    media_type: row.get_name("media_type"),
    size: row.get_name("size"),
    digest: row.get_name("digest"),
    created_at: row.get_name("created_at"),
    location: row.get_name("location"),
    storage_key: row.get_name("storage_key"),
  }
}

///|
async fn decode_release(
  c : @database.DbClient,
  row : @database.DbRow,
) -> Release {
  let id : Int64 = row.get_name("id")
  {
    id,
    tag: row.get_name("tag"),
    commit_sha: row.get_name("commit_sha"),
    title: row.get_name("title"),
    body: row.get_name("body"),
    draft: row.get_name("draft"),
    prerelease: row.get_name("prerelease"),
    revision: row.get_name("revision"),
    author: row.get_name("author"),
    created_at: row.get_name("created_at"),
    published_at: row.get_name("published_at"),
    assets: c
    .query_all(
      "SELECT * FROM release_asset WHERE release_id=? AND state='ready' ORDER BY id",
      params=[id],
    )
    .map(asset),
  }
}

///|
let release_select = "SELECT r.*,u.name_key author FROM repository_release r JOIN \"user\" u ON u.id=r.author_id"

///|
pub async fn Service::list(
  self : Service,
  access : Access,
  page~ : Int32 = 1,
  per_page~ : Int32 = 30,
  lookahead~ : Bool = false,
) -> Array[Release] {
  let repo = self.authorize(access, false)
  guard page >= 1 && page <= 100000 && per_page >= 1 && per_page <= 100 else {
    raise @domain.BadRequest(message="invalid release pagination")
  }
  let drafts = self.writer(access)
  self.pool.with_client(c => {
    let rows = c.query_all(
      release_select +
      " WHERE r.repository_id=? AND r.deleted=0 AND (r.draft=0 OR ?=1) ORDER BY r.id DESC LIMIT ? OFFSET ?",
      params=[
        repo,
        drafts,
        (if lookahead { per_page + 1 } else { per_page }).to_int64(),
        ((page - 1) * per_page).to_int64(),
      ],
    )
    [
      for row in rows => decode_release(c, row)
    ]
  })
}

///|
pub async fn Service::get(
  self : Service,
  access : Access,
  id : Int64,
) -> Release {
  let repo = self.authorize(access, false)
  let drafts = self.writer(access)
  self.pool.with_client(c => {
    let row = c.query_opt(
      release_select +
      " WHERE r.repository_id=? AND r.id=? AND r.deleted=0 AND (r.draft=0 OR ?=1)",
      params=[repo, id, drafts],
    )
    guard row is Some(row) else {
      raise @domain.NotFound(message="release not found")
    }
    decode_release(c, row)
  })
}

///|
pub async fn Service::by_tag(
  self : Service,
  access : Access,
  tag : String,
) -> Release {
  let repo = self.authorize(access, false)
  let id = self.pool.with_client(c => {
    let r = c.query_opt(
      "SELECT id FROM repository_release WHERE repository_id=? AND tag=? AND deleted=0",
      params=[repo, tag],
    )
    guard r is Some(r) else {
      raise @domain.NotFound(message="release not found")
    }
    (r.get_name("id") : Int64)
  })
  self.get(access, id)
}

///|
pub async fn Service::latest(self : Service, access : Access) -> Release {
  let repo = self.authorize(access, false)
  let id = self.pool.with_client(c => {
    let row = c.query_opt(
      "SELECT r.id FROM repository_release r LEFT JOIN repository_release_latest l ON l.release_id=r.id AND l.repository_id=r.repository_id WHERE r.repository_id=? AND r.deleted=0 AND r.draft=0 AND r.prerelease=0 ORDER BY (l.release_id IS NOT NULL) DESC,r.published_at DESC,r.id DESC LIMIT 1",
      params=[repo],
    )
    guard row is Some(row) else {
      raise @domain.NotFound(message="no published release")
    }
    (row.get_name("id") : Int64)
  })
  self.get(access, id)
}

///|
fn validate_text(value : String, maximum : Int32) -> Unit raise {
  guard @utf8.encode(value).length() <= maximum && !value.contains("\u0000") else {
    raise @domain.BadRequest(message="invalid release text")
  }
}

///|
async fn release_default_branch(dir : String) -> (String, String)? {
  let configured = @gitops.default_ref(dir)
  let candidates = if ["HEAD", "main"].contains(configured) {
    ["main", "master"]
  } else if configured == "master" {
    ["master", "main"]
  } else {
    [configured, "main", "master"]
  }
  for branch in candidates {
    let (code, _) = @gitops.merge_git_command(
      dir,
      ["show-ref", "--verify", "--quiet", "refs/heads/" + branch],
      limit=4096,
    )
    if code == 1 {
      continue
    }
    guard code == 0 else {
      raise @domain.BadRequest(
        message="could not verify the default release branch",
      )
    }
    return Some((branch, @gitops.branch_sha(dir, branch)))
  }
  None
}

///|
async fn release_commit(
  root : String,
  repo : @domain.RepoId,
  tag : String,
  target : String,
) -> String {
  guard !tag.is_empty() &&
    tag.length() <= 200 &&
    !tag.contains("/") &&
    !tag.has_prefix("-") &&
    tag
    .iter()
    .all(c => {
      c.is_ascii_alphabetic() ||
      c.is_ascii_digit() ||
      "._-".contains(c.to_string())
    }) else {
    raise @domain.BadRequest(message="invalid release tag")
  }
  let dir = repo.git_dir(root)
  guard @gitops.merge_git_command(dir, ["check-ref-format", "refs/tags/" + tag]).0 ==
    0 else {
    raise @domain.BadRequest(message="invalid release tag")
  }
  // Full commit identity is resolved once; branch movement never retargets a release.
  if @gitops.valid_commit_sha(target) {
    ignore(@gitops.commit_comparison(dir, target))
    target
  } else if target == "HEAD" {
    guard release_default_branch(dir) is Some((_, sha)) else {
      raise @domain.BadRequest(
        message="choose a release target branch or commit",
      )
    }
    sha
  } else {
    @gitops.branch_sha(dir, target)
  }
}

///|
pub(all) enum ReleasePlacement {
  Latest
  Unpinned
}

///|
pub(all) enum ReleaseCreation {
  Draft
  Publish(ReleasePlacement)
}

///|
pub(all) enum ReleaseEdit {
  Preserve
  RequireDraft
  Publish(ReleasePlacement)
}

///|
pub async fn Service::create(
  self : Service,
  access : Access,
  tag : String,
  target : String,
  title : String,
  body : String,
  publication~ : ReleaseCreation = Draft,
  prerelease~ : Bool = false,
) -> Release {
  ignore(self.authorize(access, true))
  validate_text(title, 1024)
  validate_text(body, @domain.MAX_RELEASE_BODY_BYTES)
  let actor = access.actor.unwrap()
  let id = @repository.with_repository_write(
    self.pool,
    self.root,
    actor,
    @repository.repository_scope(self.pool, access.actor.unwrap(), access.repo),
    (scope, dir) => {
      let sha = release_commit(self.root, access.repo, tag, target) catch {
        @gitops.Failure(_) =>
          raise @domain.BadRequest(
            message="Choose an existing branch or commit for the release target.",
          )
        err => raise err
      }
      let pin = "refs/moonhub/releases/" + @identity.random_hex(16)
      ignore(@gitops.merge_git(dir, ["update-ref", pin, sha]))
      let committed = Ref(false)
      defer (if !committed.val {
        @async.protect_from_cancel(() => {
          ignore(@gitops.merge_git(dir, ["update-ref", "-d", pin, sha]))
        }) catch {
          _ => ()
        }
      })
      ignore(self.authorize(access, true))
      let id = self.pool.with_client(c => {
        c.with_transaction(tx => {
          guard tx.query_opt(
              "SELECT id FROM repository_release WHERE repository_id=? AND tag=? AND deleted=0",
              params=[scope.id, tag],
            )
            is None else {
            raise Conflict("release tag already exists")
          }
          (
            tx
            .query_one(
              "INSERT INTO repository_release(repository_id,tag,commit_sha,source_ref,title,body,prerelease,author_id) VALUES(?,?,?,?,?,?,?,?) RETURNING id",
              params=[
                scope.id,
                tag,
                sha,
                pin,
                title,
                body,
                prerelease,
                actor.id,
              ],
            )
            .get_name("id") : Int64)
        })
      })
      committed.val = true
      id
    },
  )
  if publication is Publish(placement) {
    self.publish(access, id, placement~)
  } else {
    self.get(access, id)
  }
}

///|
pub async fn Service::edit(
  self : Service,
  access : Access,
  id : Int64,
  target? : String,
  title? : String,
  body? : String,
  publication~ : ReleaseEdit = Preserve,
  prerelease? : Bool,
) -> Release {
  ignore(self.authorize(access, true))
  @repository.with_repository_write(
    self.pool,
    self.root,
    access.actor.unwrap(),
    @repository.repository_scope(self.pool, access.actor.unwrap(), access.repo),
    (scope, dir) => {
      let before = self.get(access, id)
      let next_title = title.unwrap_or(before.title)
      let next_body = body.unwrap_or(before.body)
      validate_text(next_title, 1024)
      validate_text(next_body, @domain.MAX_RELEASE_BODY_BYTES)
      let sha = if target is Some(target) {
        release_commit(self.root, access.repo, before.tag, target)
      } else {
        before.commit_sha
      }
      guard before.draft ||
        (
          sha == before.commit_sha &&
          next_title == before.title &&
          next_body == before.body &&
          !(publication is RequireDraft) &&
          prerelease.unwrap_or(before.prerelease) == before.prerelease
        ) else {
        raise Conflict("published releases are immutable")
      }
      let next = {
        ..before,
        title: next_title,
        body: next_body,
        commit_sha: sha,
        prerelease: prerelease.unwrap_or(before.prerelease),
      }
      let pin = if sha != before.commit_sha {
        let reference = "refs/moonhub/releases/" + @identity.random_hex(16)
        ignore(@gitops.merge_git(dir, ["update-ref", reference, sha]))
        Some(reference)
      } else {
        None
      }
      let mut committed = false
      defer (if !committed && pin is Some(reference) {
        @async.protect_from_cancel(() => {
          ignore(@gitops.merge_git(dir, ["update-ref", "-d", reference, sha]))
        }) catch {
          _ => ()
        }
      })
      if publication is Publish(placement) {
        self.publish_locked(access, scope, dir, next, pin, placement)
      } else {
        ignore(self.authorize(access, true))
        self.pool.with_client(c => {
          c.with_transaction(tx => {
            guard tx.execute(
                "UPDATE repository_release SET title=?,body=?,commit_sha=?,source_ref=COALESCE(NULLIF(?,''),source_ref),prerelease=?,revision=revision+1 WHERE id=? AND revision=? AND deleted=0",
                params=[
                  next.title,
                  next.body,
                  next.commit_sha,
                  pin.unwrap_or(""),
                  next.prerelease,
                  id,
                  before.revision,
                ],
              ) ==
              1 else {
              raise Conflict("release changed; reload and retry")
            }
          })
        })
      }
      committed = true
    },
  )
  self.get(access, id)
}

///|
pub async fn Service::publish(
  self : Service,
  access : Access,
  id : Int64,
  placement~ : ReleasePlacement = Latest,
) -> Release {
  ignore(self.authorize(access, true))
  let actor = access.actor.unwrap()
  @repository.with_repository_write(
    self.pool,
    self.root,
    actor,
    @repository.repository_scope(self.pool, actor, access.repo),
    (scope, dir) => {
      self.publish_locked(
        access,
        scope,
        dir,
        self.get(access, id),
        None,
        placement,
      )
    },
  )
  self.get(access, id)
}

///|
// The repository lock protects the tag while the transaction commits the
// publication, its metadata edits and the release event together.
async fn Service::publish_locked(
  self : Service,
  access : Access,
  scope : @repository.RepositoryScope,
  dir : String,
  release : Release,
  pin : String?,
  placement : ReleasePlacement,
) -> Unit {
  let actor = access.actor.unwrap()
  let id = release.id
  ignore(self.authorize(access, true))
  self.pool.with_client(c => {
    guard c
      .query_one(
        "SELECT count(*) n FROM release_asset WHERE release_id=? AND state<>'deleted' AND (state<>'ready' OR commit_sha<>?)",
        params=[id, release.commit_sha],
      )
      .get_name("n") ==
      0L else {
      raise Conflict(
        "release assets are unfinished or target a different commit",
      )
    }
  })
  let reference = "refs/tags/" + release.tag
  let (code, _) = @gitops.merge_git_command(dir, [
    "rev-parse", "--verify", "--quiet", reference,
  ])
  guard code == 0 || code == 1 else {
    raise Conflict("Could not verify the release tag.")
  }
  let mut created_tag : (String, String)? = None
  let mut committed = false
  defer (if !committed && created_tag is Some((source, updates)) {
    @async.protect_from_cancel(() => {
      ignore(
        @gitops.merge_git(dir, [
          "update-ref",
          "-d",
          reference,
          release.commit_sha,
        ]),
      )
      @repository.record_received_transaction(
        self.pool,
        actor,
        access.repo,
        source,
        "aborted",
        updates,
        workflow_events=false,
      )
    }) catch {
      err => println("release tag rollback failed: \{err}")
    }
  })
  if code == 0 {
    let (peeled_code, existing) = @gitops.merge_git_command(dir, [
      "rev-parse",
      "--verify",
      reference + "^{commit}",
    ])
    guard peeled_code == 0 && existing.trim() == release.commit_sha else {
      raise Conflict("release tag points to a different commit")
    }
  } else {
    let source = @identity.random_hex(16)
    let zero = "0".repeat(release.commit_sha.length())
    let updates = "\{zero} \{release.commit_sha} \{reference}\n"
    @repository.record_received_transaction(
      self.pool,
      actor,
      access.repo,
      source,
      "prepared",
      updates,
      workflow_events=false,
    )
    @async.protect_from_cancel(() => {
      ignore(
        @gitops.merge_git(dir, [
          "update-ref",
          reference,
          release.commit_sha,
          zero,
        ]),
      )
      created_tag = Some((source, updates))
    })
  }
  // Only a manager publishing with execution authority may start CI.
  let trigger = if release.draft &&
    @identity.can_manage_team(self.pool, actor, scope.team_id) &&
    (access.can_trigger_workflows)() {
    Some(release_workflow_branch(dir, release.commit_sha))
  } else {
    None
  }
  ignore(self.authorize(access, true))
  let trigger = if trigger is Some(_) &&
    @identity.can_manage_team(self.pool, actor, scope.team_id) &&
    (access.can_trigger_workflows)() {
    trigger
  } else {
    None
  }
  self.pool.with_client(c => {
    c.with_transaction(tx => {
      guard (
          tx
          .query_one(
            "SELECT count(*) n FROM release_asset WHERE release_id=? AND state<>'deleted' AND (state<>'ready' OR commit_sha<>?)",
            params=[id, release.commit_sha],
          )
          .get_name("n") : Int64) ==
        0L else {
        raise Conflict("release assets changed during publication")
      }
      guard tx.execute(
          "UPDATE repository_release SET title=?,body=?,commit_sha=?,source_ref=COALESCE(NULLIF(?,''),source_ref),prerelease=?,draft=0,published_at=COALESCE(published_at,strftime('%Y-%m-%dT%H:%M:%SZ','now')),revision=revision+1 WHERE id=? AND revision=? AND deleted=0",
          params=[
            release.title,
            release.body,
            release.commit_sha,
            pin.unwrap_or(""),
            release.prerelease,
            id,
            release.revision,
          ],
        ) ==
        1 else {
        raise Conflict("release changed before publication")
      }
      if placement is Latest && !release.prerelease {
        ignore(
          tx.execute(
            "INSERT INTO repository_release_latest(repository_id,release_id) SELECT repository_id,id FROM repository_release WHERE id=? ON CONFLICT(repository_id) DO UPDATE SET release_id=excluded.release_id",
            params=[id],
          ),
        )
      }
      if trigger is Some((branch, diagnostic)) {
        ignore(
          tx.execute(
            "INSERT INTO repository_ref_event(repository_id,actor_id,source_key,reference,old_sha,new_sha,state,last_error,release_branch,release_payload) VALUES(?,?,?,?,'',?,?,?,?,?)",
            params=[
              scope.id,
              actor.id,
              "release:" + id.to_string(),
              reference,
              release.commit_sha,
              if diagnostic.is_empty() {
                "ready"
              } else {
                "processed"
              },
              diagnostic,
              branch,
              (
                ToJson::to_json(@repository.ReleasePublication::{
                  action: "published",
                  release: @repository.PublishedRelease::{
                    tag_name: release.tag,
                    target_commitish: release.commit_sha,
                    draft: false,
                    prerelease: release.prerelease,
                  },
                }) : Json).stringify(),
            ],
          ),
        )
      }
    })
  })
  committed = true
  if created_tag is Some((source, updates)) {
    @repository.record_received_transaction(
      self.pool,
      actor,
      access.repo,
      source,
      "committed",
      updates,
      workflow_events=false,
    ) catch {
      err => println("release tag journal will be recovered: \{err}")
    }
  }
}

///|
async fn release_workflow_branch(
  dir : String,
  sha : String,
) -> (String, String) {
  // A release writer can name any commit. Only a commit on the trusted default
  // branch can inherit that branch's workflow and secret scope.
  @async.with_timeout(10000, () => {
    guard release_default_branch(dir) is Some((branch, tip)) else {
      return (
        "HEAD", "Could not verify the release commit on the default branch.",
      )
    }
    let (code, _) = @gitops.merge_git_command(
      dir,
      ["merge-base", "--is-ancestor", sha, tip],
      limit=4096,
    )
    (
      branch,
      match code {
        0 => ""
        1 => "Release commit is not on the default branch."
        _ => "Could not verify the release commit on the default branch."
      },
    )
  }) catch {
    @async.TimeoutError
    | @gitops.Failure(_)
    | @gitops.GitCommandFailed(..)
    | @domain.BadRequest(_) =>
      ("HEAD", "Could not verify the release commit on the default branch.")
    err => raise err
  }
}

///|
pub async fn Service::delete(
  self : Service,
  access : Access,
  id : Int64,
) -> Unit {
  ignore(self.authorize(access, true))
  let r = self.get(access, id)
  guard r.draft else { raise Conflict("published releases are immutable") }
  self.pool.with_client(c => {
    c.with_transaction(tx => {
      guard tx.execute(
          "UPDATE repository_release SET deleted=1,revision=revision+1 WHERE id=? AND draft=1 AND revision=?",
          params=[id, r.revision],
        ) ==
        1 else {
        raise Conflict("release changed")
      }
      ignore(
        tx.execute(
          "UPDATE release_asset SET state='deleted',expires_ms=? WHERE release_id=?",
          params=[(self.clock)() + 600000L, id],
        ),
      )
    })
  })
}
