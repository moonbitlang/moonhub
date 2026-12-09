CREATE TABLE delegated_access_token (
  token_id BIGINT PRIMARY KEY REFERENCES access_token(id) ON DELETE CASCADE,
  parent_token_id BIGINT REFERENCES access_token(id) ON DELETE SET NULL,
  repository_id BIGINT REFERENCES repository(id) ON DELETE SET NULL,
  CHECK (token_id <> parent_token_id)
);

CREATE INDEX delegated_access_token_parent ON delegated_access_token(parent_token_id);
CREATE INDEX delegated_access_token_repository ON delegated_access_token(repository_id);
