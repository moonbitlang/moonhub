-- Run under SchemaInit, in the same transaction as backfill-merge-actors.sql.
ALTER TABLE merge_request
  ADD COLUMN merged_by_user_id BIGINT REFERENCES "user"(id) ON DELETE RESTRICT;
