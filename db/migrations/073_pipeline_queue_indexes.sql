CREATE INDEX IF NOT EXISTS pipeline_run_active ON pipeline_run(id)
    WHERE status IN ('queued', 'running');

CREATE INDEX IF NOT EXISTS pipeline_concurrency_unadmitted_run ON pipeline_concurrency_slot(run_id, job_id)
    WHERE admitted = 0;
