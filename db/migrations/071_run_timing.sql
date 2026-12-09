-- Historical terminal times remain unknown; only future transitions record them.
ALTER TABLE pipeline_run ADD COLUMN finished_at_ms BIGINT;
