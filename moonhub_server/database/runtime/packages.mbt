///|
pub struct PackageVersion {
  id : Int64
  repository_id : @domain.RepositoryId
  package_type : String
  package_name : String
  version : String
  sha256 : String
  size_bytes : Int64
  metadata_json : String
  published_by_user_id : @ids.UserId?
  run_id : @ids.RunId?
  run_number : Int64?
  job_key : String
  attempt_id : @ids.AttemptId?
  commit_sha : String
  created_at : String
}

///|
pub struct PackageVersionPage {
  total_count : Int64
  packages : Array[PackageVersion]
}

///|
fn decode_package_version(row : @pgclient.Row) -> PackageVersion raise {
  let user_id : Int64? = row.get_name("published_by_user_id")
  let run_id : Int64? = row.get_name("run_id")
  let attempt_id : Int64? = row.get_name("attempt_id")
  {
    id: row.get_name("id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    package_type: row.get_name("package_type"),
    package_name: row.get_name("package_name"),
    version: row.get_name("version"),
    sha256: row.get_name("sha256"),
    size_bytes: row.get_name("size_bytes"),
    metadata_json: row.get_name("metadata_json"),
    published_by_user_id: user_id.map(@ids.Id::new),
    run_id: run_id.map(@ids.Id::new),
    run_number: row.get_name("run_number"),
    job_key: row.get_name("job_key"),
    attempt_id: attempt_id.map(@ids.Id::new),
    commit_sha: row.get_name("commit_sha"),
    created_at: row.get_name("created_at"),
  }
}

///|
pub async fn package_version_count_for_attempt(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM repository_package_version
    #|WHERE attempt_id = $1
  tx.query_one(sql, params=[attempt_id.0]).get_name("count")
}

///|
pub async fn run_number_for_id(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT number
    #|FROM pipeline_run
    #|WHERE id = $1
  tx.query_one(sql, params=[run_id.0]).get_name("number")
}

///|
pub async fn insert_package_version(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  package_type : String,
  package_name : String,
  version : String,
  sha256 : String,
  size_bytes : Int64,
  content_base64 : String,
  metadata_json : String,
  published_by_user_id : @ids.UserId,
  run_id : @ids.RunId,
  run_number : Int64,
  job_key : String,
  attempt_id : @ids.AttemptId,
  commit_sha : String,
) -> PackageVersion? {
  let sql =
    // language = SQL
    #|INSERT INTO repository_package_version (
    #|  repository_id, package_type, package_name, version, sha256, size_bytes,
    #|  content_base64, metadata_json, published_by_user_id, run_id, run_number,
    #|  job_key, attempt_id, commit_sha
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14)
    #|ON CONFLICT (repository_id, package_type, package_name, version) DO NOTHING
    #|RETURNING
    #|  id, repository_id, package_type, package_name, version, sha256, size_bytes,
    #|  metadata_json, published_by_user_id, run_id, run_number, job_key,
    #|  attempt_id, commit_sha, created_at
  tx
  .query_opt(sql, params=[
    repository_id.0,
    package_type,
    package_name,
    version,
    sha256,
    size_bytes,
    content_base64,
    metadata_json,
    published_by_user_id.0,
    run_id.0,
    run_number,
    job_key,
    attempt_id.0,
    commit_sha,
  ])
  .map(decode_package_version)
}

///|
pub async fn list_package_versions(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
  page~ : Int64 = 1L,
  per_page~ : Int64 = 30L,
) -> PackageVersionPage {
  let offset = (page - 1L) * per_page
  let count_sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM repository_package_version
    #|WHERE repository_id = $1
  let total_count : Int64 = pool
    .query_one(count_sql, params=[repository_id.0])
    .get_name("count")
  let list_sql =
    // language = SQL
    #|SELECT
    #|  id, repository_id, package_type, package_name, version, sha256, size_bytes,
    #|  metadata_json, published_by_user_id, run_id, run_number, job_key,
    #|  attempt_id, commit_sha, created_at
    #|FROM repository_package_version
    #|WHERE repository_id = $1
    #|ORDER BY id DESC
    #|LIMIT $2 OFFSET $3
  let packages = pool
    .query_all(list_sql, params=[repository_id.0, per_page, offset])
    .map(decode_package_version)
  { total_count, packages, }
}

///|
pub async fn find_package_version(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
  package_type : String,
  package_name : String,
  version : String,
) -> PackageVersion? {
  let sql =
    // language = SQL
    #|SELECT
    #|  id, repository_id, package_type, package_name, version, sha256, size_bytes,
    #|  metadata_json, published_by_user_id, run_id, run_number, job_key,
    #|  attempt_id, commit_sha, created_at
    #|FROM repository_package_version
    #|WHERE repository_id = $1
    #|  AND package_type = $2
    #|  AND package_name = $3
    #|  AND version = $4
  pool
  .query_opt(sql, params=[repository_id.0, package_type, package_name, version])
  .map(decode_package_version)
}
