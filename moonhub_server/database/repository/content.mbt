///|
pub async fn find_pull_request_commit(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  value : String,
) -> Unit? {
  // Keep the SHA filter inside the subquery. OFFSET 0 prevents the planner
  // from scanning each PR’s entire history looking for a first match.
  let sql =
    // language = SQL
    #|SELECT 1 FROM merge_request WHERE repository_id=$1 AND head_sha=$2
    #|UNION ALL
    #|SELECT 1 FROM merge_request WHERE repository_id=$1 AND target_sha=$2
    #|UNION ALL
    #|SELECT 1 FROM merge_request WHERE repository_id=$1 AND merge_base_sha=$2
    #|UNION ALL
    #|SELECT 1 FROM (
    #|  SELECT merge_request_id FROM merge_activity
    #|  WHERE kind IN ('opened','updated','retargeted') AND head_sha IS NOT NULL
    #|    AND ARRAY[head_sha,target_sha,merge_base_sha] @> ARRAY[$2::text]
    #|  UNION ALL
    #|  SELECT merge_request_id FROM merge_legacy_range
    #|  WHERE ARRAY[source_sha,target_sha,base_sha] @> ARRAY[$2::text]
    #|  UNION ALL
    #|  SELECT merge_request_id FROM merge_review
    #|  WHERE ARRAY[commit_sha,merge_base_sha] @> ARRAY[$2::text]
    #|  UNION ALL
    #|  SELECT merge_request_id FROM merge_check
    #|  WHERE ARRAY[head_sha,target_sha,merge_base_sha] @> ARRAY[$2::text]
    #|  UNION ALL
    #|  SELECT merge_request_id FROM merge_discussion
    #|  WHERE anchor IS NOT NULL
    #|    AND ARRAY[anchor::jsonb->>'base_sha',anchor::jsonb->>'head_sha',anchor::jsonb->>'commit_sha'] @> ARRAY[$2::text]
    #|  OFFSET 0
    #|) hit JOIN merge_request m ON m.id=hit.merge_request_id AND m.repository_id=$1
    #|LIMIT 1
  client.query_opt(sql, params=[repository_id.0, value]).map(_ => ())
}

///|
pub async fn archive_objects(
  client : @database.Database,
  repository_id : Int64,
) -> Map[String, String] {
  let sql =
    // language = SQL
    #|SELECT DISTINCT sha, object_type FROM merge_archive_consumer
    #|WHERE repository_id=$1
  let objects : Map[String, String] = Map([])
  for row in client.query_all(sql, params=[repository_id]) {
    let sha : String = row.get_name("sha")
    let kind : String = row.get_name("object_type")
    if objects.get(sha) is Some(old) && old != kind {
      raise Failure::Failure("conflicting PR archive object types for \{sha}")
    }
    objects[sha] = kind
  }
  objects
}
