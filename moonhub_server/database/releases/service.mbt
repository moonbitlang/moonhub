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
  location : String
  storage_key : String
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
pub async fn ready_repository_id(
  c : @database.DbClient,
  repo : @domain.RepoId,
) -> @domain.RepositoryId {
  c
  .query_one(
    "SELECT r.id FROM repository r JOIN team t ON t.id=r.team_id WHERE t.name_key=? AND r.name=? AND r.ready=1",
    params=[repo.owner, repo.name],
  )
  .get_name("id")
}

///|
pub async fn list_releases(
  c : @database.DbClient,
  repo : @domain.RepositoryId,
  drafts : Bool,
  page : Int32,
  per_page : Int32,
  lookahead : Bool,
) -> Array[Release] {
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
}

///|
pub async fn find_release(
  c : @database.DbClient,
  repo : @domain.RepositoryId,
  id : Int64,
  drafts : Bool,
) -> Release {
  let row = c.query_opt(
    release_select +
    " WHERE r.repository_id=? AND r.id=? AND r.deleted=0 AND (r.draft=0 OR ?=1)",
    params=[repo, id, drafts],
  )
  guard row is Some(row) else {
    raise @domain.NotFound(message="release not found")
  }
  decode_release(c, row)
}

///|
pub async fn id_by_tag(
  c : @database.DbClient,
  repo : @domain.RepositoryId,
  tag : String,
) -> Int64 {
  let r = c.query_opt(
    "SELECT id FROM repository_release WHERE repository_id=? AND tag=? AND deleted=0",
    params=[repo, tag],
  )
  guard r is Some(r) else {
    raise @domain.NotFound(message="release not found")
  }
  (r.get_name("id") : Int64)
}

///|
pub async fn latest_id(
  c : @database.DbClient,
  repo : @domain.RepositoryId,
) -> Int64 {
  let row = c.query_opt(
    "SELECT r.id FROM repository_release r LEFT JOIN repository_release_latest l ON l.release_id=r.id AND l.repository_id=r.repository_id WHERE r.repository_id=? AND r.deleted=0 AND r.draft=0 AND r.prerelease=0 ORDER BY (l.release_id IS NOT NULL) DESC,r.published_at DESC,r.id DESC LIMIT 1",
    params=[repo],
  )
  guard row is Some(row) else {
    raise @domain.NotFound(message="no published release")
  }
  (row.get_name("id") : Int64)
}

///|
pub async fn tag_exists(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  tag : String,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM repository_release WHERE repository_id=? AND tag=? AND deleted=0",
    params=[repo, tag],
  )
  is Some(_)
}

///|
pub async fn insert_draft(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  tag : String,
  sha : String,
  pin : String,
  title : String,
  body : String,
  prerelease : Bool,
  actor : @domain.UserId,
) -> Int64 {
  (
    tx
    .query_one(
      "INSERT INTO repository_release(repository_id,tag,commit_sha,source_ref,title,body,prerelease,author_id) VALUES(?,?,?,?,?,?,?,?) RETURNING id",
      params=[repo, tag, sha, pin, title, body, prerelease, actor],
    )
    .get_name("id") : Int64)
}

///|
pub async fn edit_release(
  tx : @database.DbTransaction,
  release : Release,
  pin : String?,
) -> Bool {
  tx.execute(
    "UPDATE repository_release SET title=?,body=?,commit_sha=?,source_ref=COALESCE(NULLIF(?,''),source_ref),prerelease=?,revision=revision+1 WHERE id=? AND revision=? AND deleted=0",
    params=[
      release.title,
      release.body,
      release.commit_sha,
      pin.unwrap_or(""),
      release.prerelease,
      release.id,
      release.revision,
    ],
  ) ==
  1
}

///|
pub async fn publish_release(
  tx : @database.DbTransaction,
  release : Release,
  pin : String?,
) -> Bool {
  tx.execute(
    "UPDATE repository_release SET title=?,body=?,commit_sha=?,source_ref=COALESCE(NULLIF(?,''),source_ref),prerelease=?,draft=0,published_at=COALESCE(published_at,strftime('%Y-%m-%dT%H:%M:%SZ','now')),revision=revision+1 WHERE id=? AND revision=? AND deleted=0",
    params=[
      release.title,
      release.body,
      release.commit_sha,
      pin.unwrap_or(""),
      release.prerelease,
      release.id,
      release.revision,
    ],
  ) ==
  1
}

///|
pub async fn assets_ready(c : @database.DbClient, release : Release) -> Bool {
  c
  .query_one(
    "SELECT count(*) n FROM release_asset WHERE release_id=? AND state<>'deleted' AND (state<>'ready' OR commit_sha<>?)",
    params=[release.id, release.commit_sha],
  )
  .get_name("n") ==
  0L
}

///|
pub async fn check_assets_tx(
  tx : @database.DbTransaction,
  release : Release,
) -> Bool {
  (
    tx
    .query_one(
      "SELECT count(*) n FROM release_asset WHERE release_id=? AND state<>'deleted' AND (state<>'ready' OR commit_sha<>?)",
      params=[release.id, release.commit_sha],
    )
    .get_name("n") : Int64) ==
  0L
}

///|
pub async fn pin_latest(tx : @database.DbTransaction, id : Int64) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO repository_release_latest(repository_id,release_id) SELECT repository_id,id FROM repository_release WHERE id=? ON CONFLICT(repository_id) DO UPDATE SET release_id=excluded.release_id",
      params=[id],
    ),
  )
}

///|
pub async fn delete_draft(
  tx : @database.DbTransaction,
  id : Int64,
  revision : Int64,
) -> Bool {
  tx.execute(
    "UPDATE repository_release SET deleted=1,revision=revision+1 WHERE id=? AND draft=1 AND revision=?",
    params=[id, revision],
  ) ==
  1
}

///|
pub async fn expire_assets(
  tx : @database.DbTransaction,
  id : Int64,
  expires : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE release_asset SET state='deleted',expires_ms=? WHERE release_id=?",
      params=[expires, id],
    ),
  )
}
