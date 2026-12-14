CREATE INDEX IF NOT EXISTS merge_request_merged_sha
    ON merge_request(repository_id, merged_sha) WHERE merged_sha IS NOT NULL;

CREATE INDEX IF NOT EXISTS merge_revision_source_sha
    ON merge_revision(source_sha, merge_request_id, version);

CREATE INDEX IF NOT EXISTS pipeline_run_commit_workflow
    ON pipeline_run(repository_id, commit_sha, workflow_path, number DESC)
    WHERE merge_check_id IS NULL;
