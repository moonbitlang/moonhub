-- Schema 100: Pull request assignee separate from reviewers.

ALTER TABLE merge_request
  ADD COLUMN assignee_id BIGINT REFERENCES "user"(id);

CREATE INDEX merge_request_assignee
  ON merge_request(repository_id, assignee_id, status, id)
  WHERE assignee_id IS NOT NULL;
