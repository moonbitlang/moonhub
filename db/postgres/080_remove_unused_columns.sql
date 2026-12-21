ALTER TABLE session DROP COLUMN IF EXISTS last_seen_at;
ALTER TABLE merge_request DROP COLUMN IF EXISTS reviews_poll_after;
ALTER TABLE email_outbox DROP COLUMN IF EXISTS payload;
ALTER TABLE repository
  DROP COLUMN IF EXISTS display_name,
  DROP COLUMN IF EXISTS git_path;
