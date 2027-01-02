-- Schema 108: Organization/service-scoped CAS bindings, scoped CAS download tokens,
-- and CAS-backed repository attachments.

CREATE TABLE org_cas_object (
  organization_id BIGINT NOT NULL REFERENCES organization(id) ON DELETE CASCADE,
  service TEXT NOT NULL CHECK (service ~ '^[a-z0-9][a-z0-9_-]{0,31}$'),
  oid TEXT NOT NULL CHECK (oid ~ '^[0-9a-f]{64}$'),
  storage_scope TEXT NOT NULL CHECK (length(storage_scope) BETWEEN 1 AND 128),
  size BIGINT NOT NULL CHECK (size >= 0),
  created_by_user_id BIGINT REFERENCES "user"(id) ON DELETE SET NULL,
  created_at BIGINT NOT NULL,
  PRIMARY KEY (organization_id, service, oid),
  FOREIGN KEY (storage_scope, oid) REFERENCES cas_object(storage_scope, oid) ON DELETE RESTRICT
);

CREATE INDEX org_cas_object_scope_oid_idx ON org_cas_object (storage_scope, oid);

ALTER TABLE cas_upload_session
  ALTER COLUMN repository_id DROP NOT NULL,
  ADD COLUMN organization_id BIGINT REFERENCES organization(id) ON DELETE CASCADE,
  ADD COLUMN service TEXT CHECK (service IS NULL OR service ~ '^[a-z0-9][a-z0-9_-]{0,31}$'),
  ADD CONSTRAINT cas_upload_session_owner_check CHECK (
    (repository_id IS NOT NULL AND organization_id IS NULL AND service IS NULL)
    OR (repository_id IS NULL AND organization_id IS NOT NULL AND service IS NOT NULL)
  );

CREATE INDEX cas_upload_session_org_idx
  ON cas_upload_session (organization_id, service, oid)
  WHERE organization_id IS NOT NULL AND completed_at_ms IS NULL;

CREATE TABLE cas_scope_token (
  token_hash TEXT PRIMARY KEY CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  storage_scope TEXT NOT NULL CHECK (length(storage_scope) BETWEEN 1 AND 128),
  oid TEXT NOT NULL CHECK (oid ~ '^[0-9a-f]{64}$'),
  actor_id BIGINT REFERENCES "user"(id) ON DELETE CASCADE,
  expires_at_ms BIGINT NOT NULL
);

CREATE INDEX cas_scope_token_expires_idx ON cas_scope_token (expires_at_ms);

ALTER TABLE attachment
  ADD COLUMN cas_storage_scope TEXT
    CHECK (cas_storage_scope IS NULL OR length(cas_storage_scope) BETWEEN 1 AND 128);

CREATE INDEX attachment_cas_scope_sha256_idx
  ON attachment (cas_storage_scope, sha256)
  WHERE cas_storage_scope IS NOT NULL;

CREATE OR REPLACE FUNCTION mh_attachment_storage_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.cas_storage_scope IS NULL THEN
    INSERT INTO attachment_file_garbage(id) VALUES(OLD.id) ON CONFLICT DO NOTHING;
  END IF;
  RETURN OLD;
END;
$$;
