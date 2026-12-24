-- Each count includes both missing parents and mismatched owners.
SELECT
  (SELECT count(*)
   FROM pipeline_job_output o
   WHERE NOT EXISTS (
     SELECT 1
     FROM pipeline_job_attempt a
     JOIN pipeline_job j ON j.id = a.job_id
     WHERE a.job_id = o.job_id AND a.id = o.attempt_id
   )) AS pipeline_job_output,
  (SELECT count(*)
   FROM repository_release_latest l
   WHERE NOT EXISTS (
     SELECT 1
     FROM repository_release r
     JOIN repository repo ON repo.id = r.repository_id
     WHERE r.repository_id = l.repository_id AND r.id = l.release_id
   )) AS repository_release_latest;
