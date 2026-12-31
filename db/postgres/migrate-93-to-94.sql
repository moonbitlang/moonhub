-- Schema 94: RFC 0005 Phase 3 Stack-Aware Merge Queue + Single-CI Batch & Bisect.
-- Adds opt-in queue_mode ('speculative' | 'batched', default 'speculative'),
-- stack-aware atomic entry linkage, and bounded binary-bisect state.

ALTER TABLE branch_rule
  ADD COLUMN queue_mode TEXT NOT NULL DEFAULT 'speculative'
    CHECK (queue_mode IN ('speculative', 'batched'));

ALTER TABLE merge_queue_entry
  ADD COLUMN queue_target_branch TEXT,
  ADD COLUMN stack_root_entry_id BIGINT REFERENCES merge_queue_entry(id) ON DELETE SET NULL,
  ADD COLUMN bisect_group_id BIGINT,
  ADD COLUMN bisect_round INTEGER NOT NULL DEFAULT 0 CHECK (bisect_round >= 0),
  ADD COLUMN bisect_sequential BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN queued_at BIGINT NOT NULL DEFAULT floor(extract(epoch FROM clock_timestamp()))::bigint;

CREATE INDEX merge_queue_entry_stack_root_idx
  ON merge_queue_entry (stack_root_entry_id)
  WHERE stack_root_entry_id IS NOT NULL AND active = TRUE;

ALTER TABLE merge_queue_group
  ADD COLUMN batch_members TEXT;
