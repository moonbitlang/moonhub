-- Schema 93: RFC 0005 Phase 2 opt-in equivalent-rebase approval carry-over
-- using server-side Git patch-id fingerprints and explicit audit columns.

ALTER TABLE branch_rule
  ADD COLUMN preserve_approvals_on_equivalent_rebase BOOLEAN NOT NULL DEFAULT FALSE;

ALTER TABLE merge_request
  ADD COLUMN review_patch_id TEXT;

ALTER TABLE merge_review
  ADD COLUMN review_patch_id TEXT,
  ADD COLUMN carried_from_commit_sha TEXT CHECK (
    carried_from_commit_sha IS NULL
    OR carried_from_commit_sha ~ '^([0-9a-f]{40}|[0-9a-f]{64})$'
  ),
  ADD COLUMN carried_from_merge_base_sha TEXT CHECK (
    carried_from_merge_base_sha IS NULL
    OR carried_from_merge_base_sha ~ '^([0-9a-f]{40}|[0-9a-f]{64})$'
  );
