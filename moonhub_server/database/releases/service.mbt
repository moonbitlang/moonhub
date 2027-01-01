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
fn asset(row : @pgclient.Row) -> Asset raise {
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
let ready_assets_sql : String =
  // language = SQL
  #|SELECT *
  #|FROM release_asset
  #|WHERE release_id = ANY($1::bigint[]) AND state = 'ready'
  #|ORDER BY release_id, id

///|
fn decode_release(row : @pgclient.Row, assets : Array[Asset]) -> Release raise {
  {
    id: row.get_name("id"),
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
    assets,
  }
}

///|
let release_select : String =
  // language = SQL
  #|SELECT r.*, u.name_key author
  #|FROM repository_release r
  #|JOIN "user" u ON u.id = r.author_id

///|
pub async fn ready_repository_id(
  c : @database.Database,
  repo : @domain.RepoId,
) -> @domain.RepositoryId {
  let sql =
    // language = SQL
    #|SELECT r.id
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE n.name_key = $1
    #|  AND r.name = $2
    #|  AND r.ready = TRUE
  @ids.Id::new(c.query_one(sql, params=[repo.owner, repo.name]).get_name("id"))
}

///|
pub async fn list_releases(
  c : @database.DbReadSnapshot,
  repo : @domain.RepositoryId,
  drafts : Bool,
  page : Int32,
  per_page : Int32,
  lookahead : Bool,
) -> Array[Release] {
  let sql =
    // language = SQL
    $|\{release_select}
    #|WHERE r.repository_id = $1
    #|  AND r.deleted = FALSE
    #|  AND (r.draft = FALSE OR $2)
    #|ORDER BY r.id DESC
    #|LIMIT $3
    #|OFFSET $4
  let rows = c.query_all(sql, params=[
    repo.0,
    drafts,
    (if lookahead { per_page + 1 } else { per_page }).to_int64(),
    ((page - 1) * per_page).to_int64(),
  ])
  guard !rows.is_empty() else { return [] }
  let assets : Map[Int64, Array[Asset]] = Map([])
  let releases = rows.map(row => {
    let release = decode_release(row, [])
    assets[release.id] = release.assets
    release
  })
  let ids = releases.map(r => r.id)
  for row in c.query_all(ready_assets_sql, params=[ids]) {
    let item = asset(row)
    assets[item.release_id].push(item)
  }
  releases
}

///|
pub async fn find_release(
  c : @database.Database,
  repo : @domain.RepositoryId,
  id : Int64,
  drafts : Bool,
) -> Release? {
  let sql =
    // language = SQL
    $|\{release_select}
    #|WHERE r.repository_id = $1
    #|  AND r.id = $2
    #|  AND r.deleted = FALSE
    #|  AND (r.draft = FALSE OR $3)
  let row = c.query_opt(sql, params=[repo.0, id, drafts])
  guard row is Some(row) else { return None }
  let assets = c.query_all(ready_assets_sql, params=[[id]]).map(asset)
  Some(decode_release(row, assets))
}

///|
let select_repository_release_sql : String =
  // language = SQL
  #|SELECT id
  #|FROM repository_release
  #|WHERE repository_id = $1
  #|  AND tag = $2
  #|  AND deleted = FALSE

///|
pub async fn id_by_tag(
  c : @database.Database,
  repo : @domain.RepositoryId,
  tag : String,
) -> Int64? {
  let r = c.query_opt(select_repository_release_sql, params=[repo.0, tag])
  guard r is Some(r) else { return None }
  Some((r.get_name("id") : Int64))
}

///|
pub async fn find_release_by_tag(
  c : @database.Database,
  repo : @domain.RepositoryId,
  tag : String,
  drafts : Bool,
) -> Release? {
  let sql =
    // language = SQL
    $|\{release_select}
    #|WHERE r.repository_id = $1
    #|  AND r.tag = $2
    #|  AND r.deleted = FALSE
    #|  AND (r.draft = FALSE OR $3)
  let row = c.query_opt(sql, params=[repo.0, tag, drafts])
  guard row is Some(row) else { return None }
  let id : Int64 = row.get_name("id")
  let assets = c.query_all(ready_assets_sql, params=[[id]]).map(asset)
  Some(decode_release(row, assets))
}

///|
pub async fn find_latest_release(
  c : @database.Database,
  repo : @domain.RepositoryId,
) -> Release? {
  let sql =
    // language = SQL
    $|\{release_select}
    #|LEFT JOIN repository_release_latest l ON l.release_id = r.id
    #|  AND l.repository_id = r.repository_id
    #|WHERE r.repository_id = $1
    #|  AND r.deleted = FALSE
    #|  AND r.draft = FALSE
    #|  AND r.prerelease = FALSE
    #|ORDER BY (l.release_id IS NOT NULL) DESC, r.published_at DESC, r.id DESC
    #|LIMIT 1
  let row = c.query_opt(sql, params=[repo.0])
  guard row is Some(row) else { return None }
  let id : Int64 = row.get_name("id")
  let assets = c.query_all(ready_assets_sql, params=[[id]]).map(asset)
  Some(decode_release(row, assets))
}

///|
pub async fn latest_id(
  c : @database.Database,
  repo : @domain.RepositoryId,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT r.id
    #|FROM repository_release r
    #|LEFT JOIN repository_release_latest l ON l.release_id = r.id
    #|  AND l.repository_id = r.repository_id
    #|WHERE r.repository_id = $1
    #|  AND r.deleted = FALSE
    #|  AND r.draft = FALSE
    #|  AND r.prerelease = FALSE
    #|ORDER BY (l.release_id IS NOT NULL) DESC, r.published_at DESC, r.id DESC
    #|LIMIT 1
  let row = c.query_opt(sql, params=[repo.0])
  guard row is Some(row) else { return None }
  Some((row.get_name("id") : Int64))
}

///|
pub async fn tag_exists(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  tag : String,
) -> Bool {
  tx.query_opt(select_repository_release_sql, params=[repo.0, tag]) is Some(_)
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
  let sql =
    // language = SQL
    #|INSERT INTO repository_release (
    #|  repository_id,
    #|  tag,
    #|  commit_sha,
    #|  source_ref,
    #|  title,
    #|  body,
    #|  prerelease,
    #|  author_id
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
    #|RETURNING id
  (
    tx
    .query_one(sql, params=[
      repo.0,
      tag,
      sha,
      pin,
      title,
      body,
      prerelease,
      actor.0,
    ])
    .get_name("id") : Int64)
}

///|
pub async fn edit_release(
  tx : @database.DbTransaction,
  release : Release,
  pin : String?,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE repository_release
    #|SET
    #|  title = $1,
    #|  body = $2,
    #|  commit_sha = $3,
    #|  source_ref = COALESCE(NULLIF($4, ''), source_ref),
    #|  prerelease = $5,
    #|  revision = revision + 1
    #|WHERE id = $6
    #|  AND revision = $7
    #|  AND deleted = FALSE
  tx.execute(sql, params=[
    release.title,
    release.body,
    release.commit_sha,
    pin.unwrap_or(""),
    release.prerelease,
    release.id,
    release.revision,
  ]) ==
  1
}

///|
pub async fn publish_release(
  tx : @database.DbTransaction,
  release : Release,
  pin : String?,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE repository_release
    #|SET
    #|  title = $1,
    #|  body = $2,
    #|  commit_sha = $3,
    #|  source_ref = COALESCE(NULLIF($4, ''), source_ref),
    #|  prerelease = $5,
    #|  draft = FALSE,
    #|  published_at = COALESCE(
    #|    published_at,
    #|    to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
    #|  ),
    #|  revision = revision + 1
    #|WHERE id = $6
    #|  AND revision = $7
    #|  AND deleted = FALSE
  tx.execute(sql, params=[
    release.title,
    release.body,
    release.commit_sha,
    pin.unwrap_or(""),
    release.prerelease,
    release.id,
    release.revision,
  ]) ==
  1
}

///|
let select_release_asset_sql : String =
  // language = SQL
  #|SELECT count(*) n
  #|FROM release_asset
  #|WHERE release_id = $1
  #|  AND state <> 'deleted'
  #|  AND (state <> 'ready' OR commit_sha <> $2)

///|
pub async fn assets_ready(c : @database.Database, release : Release) -> Bool {
  c
  .query_one(select_release_asset_sql, params=[release.id, release.commit_sha])
  .get_name("n") ==
  0L
}

///|
pub async fn check_assets_tx(
  tx : @database.DbTransaction,
  release : Release,
) -> Bool {
  let lock =
    // language = SQL
    #|SELECT id FROM repository_release WHERE id=$1 FOR UPDATE
  guard tx.query_opt(lock, params=[release.id]) is Some(_) else { return false }
  (
    tx
    .query_one(select_release_asset_sql, params=[release.id, release.commit_sha])
    .get_name("n") : Int64) ==
  0L
}

///|
pub async fn pin_latest(tx : @database.DbTransaction, id : Int64) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_release_latest (repository_id, release_id)
    #|SELECT repository_id, id
    #|FROM repository_release
    #|WHERE id = $1
    #|ON CONFLICT (repository_id) DO UPDATE
    #|SET release_id = excluded.release_id
  ignore(tx.execute(sql, params=[id]))
}

///|
pub async fn delete_draft(
  tx : @database.DbTransaction,
  id : Int64,
  revision : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE repository_release
    #|SET deleted = TRUE,
    #|  revision = revision + 1
    #|WHERE id = $1
    #|  AND draft = TRUE
    #|  AND revision = $2
  tx.execute(sql, params=[id, revision]) == 1
}

///|
pub async fn expire_assets(
  tx : @database.DbTransaction,
  id : Int64,
  expires : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE release_asset
    #|SET state = 'deleted',
    #|  expires_ms = $1
    #|WHERE release_id = $2
  ignore(tx.execute(sql, params=[expires, id]))
}
