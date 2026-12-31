///|
pub async fn request_comparisons(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET comparison_requested = comparison_requested + 1,
    #|  comparison_poll_after = 0
    #|WHERE repository_id = $1
    #|  AND status = 'open'
    #|  AND (source_branch = $2 OR target_branch = $3)
  tx.execute(sql, params=[repository_id.0, branch, branch])
}

///|
pub async fn prepare_comparison(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_comparison_ref_intent
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[repository_id.0, key, reference, old_sha, new_sha])
}

///|
pub async fn finish_comparison(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_comparison_ref_intent
    #|WHERE repository_id = $1
    #|  AND source_key = $2
    #|  AND reference = $3
    #|  AND old_sha = $4
    #|  AND new_sha = $5
  tx.execute(sql, params=[repository_id.0, key, reference, old_sha, new_sha])
}

///|
pub async fn pending_comparisons(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT 1 AS pending
    #|FROM merge_comparison_ref_intent
    #|WHERE repository_id = $1
    #|LIMIT 1
  client.query_opt(sql, params=[repository_id.0]).map(_ => ())
}

///|
pub struct Comparison {
  reference : String
}

///|
pub async fn list_comparisons(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Array[Comparison] {
  let sql =
    // language = SQL
    #|SELECT DISTINCT reference
    #|FROM merge_comparison_ref_intent
    #|WHERE repository_id = $1
  tx
  .query_all(sql, params=[repository_id.0])
  .map(row => Comparison::{ reference: row.get_name("reference"), })
}

///|
pub async fn clear_comparisons(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_comparison_ref_intent
    #|WHERE repository_id = $1
  tx.execute(sql, params=[repository_id.0])
}

///|
// Only a newer push can invalidate checks, dismiss reviews or schedule comparisons.
// A merge reserves its order before Git. Other branch updates take the next
// event ID under the repository lock, even when they produce no workflow event.
// None means a replay or a superseded publication. Otherwise return the open PRs whose source moved,
// including those still awaiting their first comparison.
pub async fn record_latest_push(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  key : String,
  actor : @domain.UserId?,
  old_sha : String,
  new_sha : String,
  publication_order : Int64?,
) -> Array[Int64]? {
  let sql =
    // language = SQL
    #|WITH pushed AS (
    #|INSERT INTO repository_last_push (repository_id, branch, source_key, actor_id, old_sha, new_sha, push_order)
    #|SELECT $1,$2,$3,$4,$5,$6,COALESCE($7::bigint, nextval('repository_ref_event_id_seq'))
    #|WHERE NOT EXISTS (
    #|  SELECT FROM merge_activity a JOIN merge_request m ON m.id=a.merge_request_id
    #|  WHERE a.push_key=$3 AND m.repository_id=$1 AND m.source_branch=$2
    #|)
    #|ON CONFLICT (repository_id, branch) DO UPDATE SET
    #|  source_key=excluded.source_key, actor_id=excluded.actor_id,
    #|  old_sha=excluded.old_sha, new_sha=excluded.new_sha, push_order=excluded.push_order
    #|WHERE repository_last_push.source_key <> excluded.source_key
    #|  AND repository_last_push.push_order < excluded.push_order
    #|RETURNING repository_id, branch
    #|), invalidated AS (
    #|UPDATE merge_request m SET check_generation=m.check_generation+1, checks_poll_after=0,
    #|  workflow_event=CASE WHEN m.workflow_event_pending THEN m.workflow_event ELSE 'synchronize' END
    #|FROM pushed p WHERE m.repository_id=p.repository_id AND m.source_branch=p.branch
    #|  AND m.status='open' AND m.head_sha IS NOT NULL
    #|), dismissed AS (
    #|  INSERT INTO merge_review(merge_request_id, user_id, commit_sha, merge_base_sha,
    #|                           target_branch, decision, dismissal_reason)
    #|  SELECT m.id, d.user_id, d.commit_sha, d.merge_base_sha, d.target_branch, 'dismissed',
    #|    CASE WHEN $5='' OR $6='' THEN 'source push unconfirmed'
    #|         WHEN $6 ~ '^0+$' THEN 'source branch deleted'
    #|         WHEN $5 ~ '^0+$' THEN 'source branch restored'
    #|         ELSE 'intervening source pushes' END
    #|  FROM pushed p JOIN merge_request m ON m.repository_id=p.repository_id
    #|    AND m.source_branch=p.branch AND m.status='open'
    #|  JOIN LATERAL (
    #|    SELECT DISTINCT ON (user_id) user_id, commit_sha, merge_base_sha, target_branch, decision
    #|    FROM merge_review WHERE merge_request_id=m.id AND decision NOT IN ('pending','commented')
    #|    ORDER BY user_id, id DESC
    #|  ) d ON d.decision='approved'
    #|  LEFT JOIN branch_rule b ON b.repository_id=m.repository_id AND b.branch=m.target_branch
    #|  WHERE b.dismiss_stale_approvals IS NOT FALSE
    #|    AND (m.head_sha IS DISTINCT FROM $5 OR $5 ~ '^0*$' OR $6 ~ '^0*$')
    #|)
    #|SELECT m.id FROM pushed p LEFT JOIN merge_request m ON m.repository_id=p.repository_id
    #|  AND m.source_branch=p.branch AND m.status='open'
  let rows = tx.query_all(sql, params=[
    repository_id.0,
    branch,
    key,
    actor.map(user => user.0),
    old_sha,
    new_sha,
    publication_order,
  ])
  if rows.is_empty() {
    None
  } else {
    Some(rows.filter_map(row => row.get_name("id")))
  }
}

///|
pub async fn record_source_push(
  tx : @database.DbTransaction,
  requests : Array[Int64],
  key : String,
  actor : @domain.UserId?,
  deploy_key : Int64?,
  kind : String,
  before : String?,
  after : String?,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO merge_activity(merge_request_id, push_key, actor_id, push_deploy_key_id,
    #|                           kind, before_sha, after_sha)
    #|SELECT id, $2, $3, $4, $5, $6, $7 FROM unnest($1::bigint[]) AS mr(id)
    #|ON CONFLICT (push_key, merge_request_id) WHERE push_key IS NOT NULL DO NOTHING
  ignore(
    tx.execute(sql, params=[
      requests,
      key,
      actor.map(user => user.0),
      deploy_key,
      kind,
      before,
      after,
    ]),
  )
}
