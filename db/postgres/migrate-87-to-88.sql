-- Executed under SchemaInit after preservation of schema 87 decisions and
-- installation of reviews.sql. Missing comparisons fail the transaction.
INSERT INTO merge_review (merge_request_id, user_id, commit_sha, merge_base_sha,
                          target_branch, decision, submitted_at, dismissal_reason)
SELECT d.merge_request_id, d.user_id, r.source_sha, r.base_sha, r.target_branch,
       CASE WHEN d.decision = 'withdrawn' THEN 'dismissed' ELSE d.decision END,
       NULL, CASE WHEN d.decision = 'withdrawn' THEN 'withdrawn' END
FROM previous_review d
LEFT JOIN merge_revision r ON r.merge_request_id = d.merge_request_id AND r.version = d.version;

INSERT INTO merge_review (merge_request_id, user_id, commit_sha, merge_base_sha,
                          target_branch, decision, submitted_at, dismissal_reason)
SELECT r.merge_request_id, r.user_id, r.commit_sha, r.merge_base_sha,
       r.target_branch, 'dismissed', NULL, 'inactive before schema 88'
FROM merge_review r
JOIN previous_review d USING (merge_request_id, user_id)
JOIN merge_request m ON m.id = d.merge_request_id
WHERE r.decision <> 'dismissed' AND
      (d.version <> m.current_version OR r.target_branch <> m.target_branch);
