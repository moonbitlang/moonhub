-- Schema 92: Single-repository external collaborators / intern permissions.
-- Allows granting scoped per-repository access ('read', 'write', 'maintain')
-- to active users without adding them to the owning team or exposing sibling
-- private repositories.

CREATE TABLE repository_collaborator (
  repository_id BIGINT NOT NULL REFERENCES repository(id) ON DELETE CASCADE,
  user_id BIGINT NOT NULL REFERENCES "user"(id) ON DELETE CASCADE,
  role TEXT NOT NULL CHECK (role IN ('read', 'write', 'maintain')),
  added_by_user_id BIGINT REFERENCES "user"(id) ON DELETE SET NULL,
  created_at TEXT NOT NULL DEFAULT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
  PRIMARY KEY (repository_id, user_id)
);

CREATE INDEX repository_collaborator_user_idx ON repository_collaborator (user_id, repository_id);

CREATE OR REPLACE VIEW collaboration_access AS
SELECT r.id AS repository_id, u.id AS user_id,
       ((u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member') OR rc.role IN ('write', 'maintain'))) AS contributor
FROM repository r JOIN "user" u ON u.status = 'active'
LEFT JOIN team_member tm ON tm.team_id = r.team_id AND tm.user_id = u.id
LEFT JOIN repository_collaborator rc ON rc.repository_id = r.id AND rc.user_id = u.id
WHERE r.ready = TRUE AND (
  u.is_site_admin = TRUE
  OR tm.role IN ('owner', 'admin', 'member')
  OR rc.role IN ('read', 'write', 'maintain')
  OR r.visibility = 'public'
);
