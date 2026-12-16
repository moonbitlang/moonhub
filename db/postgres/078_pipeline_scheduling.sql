-- One shared keyset scan, advanced in the same transaction as its page.
CREATE TABLE pipeline_reconciliation (
  singleton BIGINT PRIMARY KEY CHECK (singleton = 1),
  after_id BIGINT NOT NULL DEFAULT 0,
  upper_id BIGINT NOT NULL DEFAULT 0,
  CHECK (after_id >= 0 AND after_id <= upper_id)
);
INSERT INTO pipeline_reconciliation (singleton) VALUES (1);

ALTER TABLE pipeline_schedule_config
  ADD COLUMN scan_revision BIGINT NOT NULL DEFAULT 0,
  ADD COLUMN rule_snapshot JSONB,
  ADD COLUMN last_scan_ms BIGINT NOT NULL DEFAULT 0;

-- Only explicitly failed minutes can be retried across a restart.
CREATE TABLE pipeline_schedule_retry (
  repository_id BIGINT NOT NULL REFERENCES pipeline_schedule_config(repository_id) ON DELETE CASCADE,
  minute BIGINT NOT NULL,
  allowed_rules JSONB,
  PRIMARY KEY (repository_id, minute)
);
