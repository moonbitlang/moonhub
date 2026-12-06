-- Personal progress follows immutable path/mode/blob identity across versions.
CREATE TABLE merge_viewed_file (
  user_id INTEGER NOT NULL REFERENCES "user"(id) ON DELETE CASCADE,
  merge_request_id INTEGER NOT NULL REFERENCES merge_request(id) ON DELETE CASCADE,
  file_id TEXT NOT NULL CHECK (length(file_id) = 64),
  viewed_at TEXT NOT NULL DEFAULT (datetime('now')),
  PRIMARY KEY (user_id, merge_request_id, file_id)
) WITHOUT ROWID;
CREATE INDEX merge_viewed_file_request ON merge_viewed_file(merge_request_id);

-- File-local discussion cursors avoid scanning a PR's global conversation.
CREATE INDEX merge_discussion_file_cursor ON merge_discussion(
  merge_request_id,
  json_extract(anchor, '$.base_sha'),
  json_extract(anchor, '$.head_sha'),
  json_extract(anchor, '$.old_path'),
  json_extract(anchor, '$.new_path'),
  id
);
