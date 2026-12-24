-- Run under the schema initialization lock after preflight-85-to-86.sql.
ALTER TABLE pipeline_job_attempt ADD UNIQUE (job_id, id);
ALTER TABLE repository_release ADD UNIQUE (repository_id, id);

-- ADD FOREIGN KEY validates existing rows before the old constraints go away.
ALTER TABLE pipeline_job_output ADD FOREIGN KEY (job_id, attempt_id)
  REFERENCES pipeline_job_attempt(job_id, id) ON DELETE CASCADE;
ALTER TABLE repository_release_latest ADD FOREIGN KEY (repository_id, release_id)
  REFERENCES repository_release(repository_id, id) ON DELETE CASCADE;

ALTER TABLE pipeline_job_output
  DROP CONSTRAINT pipeline_job_output_job_id_fkey,
  DROP CONSTRAINT pipeline_job_output_attempt_id_fkey;
ALTER TABLE repository_release_latest
  DROP CONSTRAINT repository_release_latest_repository_id_fkey,
  DROP CONSTRAINT repository_release_latest_release_id_fkey;

-- The UNIQUE (repository_id, number) constraint already covers these keys.
DROP INDEX pipeline_run_repository;
