///|
pub async fn has_source_ref(client : @database.Database, pin : String) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_run
    #|WHERE source_ref = $1
  client.query_opt(sql, params=[pin]) is Some(_)
}

///|
pub struct ArchiveSource {
  repo : @domain.RepoId
  repository_id : @domain.RepositoryId
  run_id : @ids.RunId
  job_id : @ids.JobId
  sha : String
  pin : String
}

///|
pub(all) enum ArchiveAccess {
  Denied
  Pinned(ArchiveSource)
  Initial(ArchiveSource, JobDefinition)
}

///|
pub async fn archive_access(
  client : @database.Database,
  id : @ids.AttemptId,
  hash : String,
  now : Int64,
  pinned : ArchiveSource?,
) -> ArchiveAccess? {
  let check_archive_chunk_sql =
    // language = SQL
    #|SELECT live.authorized AS archive_chunk_allowed
    #|FROM (
    $|  \{running_attempt_sql}
    #|) live
    #|WHERE live.id = $2
    #|  AND live.token_hash = $3
    #|  AND live.repository_id = $4
    #|  AND live.run_id = $5
    #|  AND live.job_id = $6
    #|  AND live.commit_sha = $7
  let load_archive_source_sql =
    // language = SQL
    #|SELECT
    #|  live.authorized AS archive_chunk_allowed,
    #|  live.repo_name,
    #|  live.repository_id,
    #|  live.run_id,
    #|  live.job_id,
    #|  live.commit_sha,
    #|  t.name_key AS owner_name,
    #|  original.source_ref,
    #|  r.definition_version,
    #|  r.definition_json,
    #|  j.job_key,
    #|  expanded.definition_json AS job_definition_json
    #|FROM (
    $|  \{running_attempt_sql}
    #|) live
    #|JOIN namespace t ON t.id = live.team_id
    #|JOIN pipeline_current_run r ON r.id = live.run_id
    #|JOIN pipeline_current_run original ON original.id = COALESCE(r.public_run_id, r.id)
    #|JOIN pipeline_job j ON j.id = live.job_id
    #|LEFT JOIN pipeline_job_definition expanded ON expanded.job_id = j.id
    #|WHERE live.id = $2
    #|  AND live.token_hash = $3
  let row = if pinned is Some(source) {
    client.query_opt(check_archive_chunk_sql, params=[
      now,
      id.0,
      hash,
      source.repository_id.0,
      source.run_id.0,
      source.job_id.0,
      source.sha,
    ])
  } else {
    client.query_opt(load_archive_source_sql, params=[now, id.0, hash])
  }
  guard row is Some(row) else { return None }
  guard (row.get_name("archive_chunk_allowed") : Bool) else {
    return Some(Denied)
  }
  if pinned is Some(source) {
    return Some(Pinned(source))
  }
  Some(
    Initial(
      {
        repo: {
          owner: row.get_name("owner_name"),
          name: row.get_name("repo_name"),
        },
        repository_id: @ids.Id::new(row.get_name("repository_id")),
        run_id: @ids.Id::new(row.get_name("run_id")),
        job_id: @ids.Id::new(row.get_name("job_id")),
        sha: row.get_name("commit_sha"),
        pin: row.get_name("source_ref"),
      },
      definition(row),
    ),
  )
}
