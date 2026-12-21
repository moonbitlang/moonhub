-- Provider names remain unique among active providers while allowing a
-- replacement to reuse the name of a revoked historical provider.
ALTER TABLE pipeline_provider DROP CONSTRAINT pipeline_provider_name_key;
CREATE UNIQUE INDEX pipeline_provider_active_name ON pipeline_provider(name)
WHERE revoked = FALSE;
