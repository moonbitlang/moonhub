-- Schema 95: RFC 0004 Phase 2 Native Structured Acceptance Reports.
-- Stores validated, immutable per-(attempt_id, suite) structured acceptance
-- reports bound to the server-owned candidate commit SHA and job step.

CREATE TABLE pipeline_acceptance_report (
  attempt_id BIGINT NOT NULL REFERENCES pipeline_job_attempt(id) ON DELETE CASCADE,
  suite TEXT NOT NULL CHECK (length(suite) BETWEEN 1 AND 64),
  step_id TEXT NOT NULL CHECK (length(step_id) BETWEEN 1 AND 256),
  candidate_sha TEXT NOT NULL CHECK (length(candidate_sha) = 40),
  baseline_sha TEXT CHECK (baseline_sha IS NULL OR length(baseline_sha) = 40),
  profile TEXT NOT NULL CHECK (length(profile) BETWEEN 1 AND 64),
  summary_status TEXT NOT NULL CHECK (summary_status IN ('pass', 'fail', 'incomplete')),
  payload_hash TEXT NOT NULL,
  payload_json TEXT NOT NULL CHECK ((payload_json IS JSON) AND octet_length(payload_json) <= 262144),
  created_at TEXT NOT NULL,
  PRIMARY KEY (attempt_id, suite)
);

CREATE INDEX pipeline_acceptance_report_attempt_idx
  ON pipeline_acceptance_report (attempt_id);
