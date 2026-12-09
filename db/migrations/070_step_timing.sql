-- Historical steps deliberately retain NULL timing; no duration is invented.
ALTER TABLE pipeline_step ADD COLUMN started_at_ms BIGINT;
ALTER TABLE pipeline_step ADD COLUMN finished_at_ms BIGINT;
ALTER TABLE pipeline_job_attempt ADD COLUMN finished_at_ms BIGINT;
