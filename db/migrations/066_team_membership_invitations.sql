ALTER TABLE invitation ADD COLUMN invited_user_id INTEGER REFERENCES "user"(id) ON DELETE CASCADE
  CHECK (invited_user_id IS NULL OR kind = 'team_member')
  CHECK (email <> '-' OR invited_user_id IS NOT NULL);

-- Account setup reserves a username and email globally. An existing account
-- can have a separate pending membership invitation from each team.
DROP INDEX invitation_sent_name_key_index;
DROP INDEX invitation_sent_email_index;
CREATE UNIQUE INDEX invitation_sent_name_key_index
  ON invitation (name_key) WHERE status = 'sent' AND invited_user_id IS NULL;
CREATE UNIQUE INDEX invitation_sent_email_index
  ON invitation (email) WHERE status = 'sent' AND invited_user_id IS NULL;
CREATE UNIQUE INDEX invitation_sent_team_user_index
  ON invitation (invited_user_id, team_id) WHERE status = 'sent' AND invited_user_id IS NOT NULL;
