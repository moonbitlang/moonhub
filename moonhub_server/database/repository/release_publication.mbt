///|
pub async fn insert_publication(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  actor : @domain.UserId,
  id : Int64,
  reference : String,
  branch : String,
  diagnostic : String,
  publication : @release_model.ReleasePublication,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_ref_event (
    #|  repository_id,
    #|  actor_id,
    #|  source_key,
    #|  reference,
    #|  old_sha,
    #|  new_sha,
    #|  state,
    #|  last_error,
    #|  release_branch,
    #|  release_payload
    #|)
    #|VALUES ($1, $2, $3, $4, '', $5, $6, $7, $8, $9)
  ignore(
    tx.execute(sql, params=[
      repo.0,
      actor.0,
      "release:" + id.to_string(),
      reference,
      publication.release.target_commitish,
      if diagnostic.is_empty() {
        "ready"
      } else {
        "processed"
      },
      diagnostic,
      branch,
      ToJson::to_json(publication).stringify(),
    ]),
  )
}
