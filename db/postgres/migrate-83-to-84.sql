CREATE SEQUENCE pipeline_cleanup_token;
ALTER TABLE pipeline_blob_garbage ADD COLUMN claim_token bigint;
CREATE INDEX webhook_pending_due ON webhook_delivery(next_attempt_at,id) WHERE status='pending';
CREATE INDEX webhook_sending_expiry ON webhook_delivery(locked_at,id) WHERE status='sending';
CREATE TABLE issue_counter (
  scope_id bigint PRIMARY KEY REFERENCES repository(id) ON DELETE CASCADE,
  last_number bigint NOT NULL CHECK (last_number > 0)
);
CREATE TABLE merge_request_counter (
  scope_id bigint PRIMARY KEY REFERENCES repository(id) ON DELETE CASCADE,
  last_number bigint NOT NULL CHECK (last_number > 0)
);
CREATE TABLE pipeline_run_counter (
  scope_id bigint PRIMARY KEY REFERENCES repository(id) ON DELETE CASCADE,
  last_number bigint NOT NULL CHECK (last_number > 0)
);
CREATE TABLE run_attempt_counter (
  scope_id bigint PRIMARY KEY REFERENCES pipeline_run(id) ON DELETE CASCADE,
  last_number bigint NOT NULL CHECK (last_number > 0)
);
CREATE TABLE job_attempt_counter (
  scope_id bigint PRIMARY KEY REFERENCES pipeline_job(id) ON DELETE CASCADE,
  last_number bigint NOT NULL CHECK (last_number > 0)
);

INSERT INTO issue_counter SELECT repository_id, MAX(number) FROM issue GROUP BY 1;
INSERT INTO merge_request_counter SELECT repository_id, MAX(number) FROM merge_request GROUP BY 1;
INSERT INTO pipeline_run_counter SELECT repository_id, MAX(number) FROM pipeline_run GROUP BY 1;
INSERT INTO run_attempt_counter SELECT COALESCE(public_run_id, id), MAX(run_attempt) FROM pipeline_run GROUP BY 1;
INSERT INTO job_attempt_counter SELECT job_id, MAX(number) FROM pipeline_job_attempt GROUP BY 1;
