# Offline upgrade to schema 79

Upgrade all server, provider, worker and runner binaries together. Keep traffic
blocked until the new binaries pass verification. Schema 79 supports databases
at versions 68 through 78 and accepts only workflow snapshot version 10.

1. Pause incoming pushes, schedules, run requests and merge queue submissions.
   Drain leased and running attempts, pending merges and active Git writes.
   Stop the web service, background workers and providers. Confirm both queries
   return zero before proceeding.

   ```sql
   SELECT count(*) FROM pipeline_job_attempt WHERE status <> 'completed';
   SELECT count(*) FROM merge_job WHERE status IN ('pending', 'running');
   ```

2. Take a consistent backup of PostgreSQL, repositories including internal
   refs, object storage and configuration including encryption keys. Verify a
   restore on an isolated instance. Record the original image digests.
3. Start a single upgraded web service with ingress blocked. Initialization
   runs the migrations and records version 79 in one transaction. Old runs
   stay in PostgreSQL for numbering, deduplication, pin ownership and expiry.
   Old URLs and execution credentials stop working. Waiting jobs and pending
   deployments are cancelled, concurrency slots released, and current merge
   checks invalidated. New checks may require fresh approval. No Git merge
   recovery records are removed.
4. Verify the version and absence of old visible runs. Inspect an existing
   issue, repository, merge request and release. Confirm the check worker
   rediscovers checks for open requests and obsolete merge groups are retired.

   ```sql
   SELECT version FROM moonhub_schema;
   SELECT count(*) FROM pipeline_current_run WHERE definition_version <> 10;
   ```

5. Start matching workers, providers and runners. Verify one new workflow,
   logs, check results and artifact download before reopening traffic.

If initialization fails, leave traffic blocked. Confirm the transaction
rolled back and the original schema version remains. Resolve any active leases
or unfinished merges with the previous binaries, stop them and retry. After
a committed upgrade, stop all new binaries and restore the complete pre-upgrade
backup together before starting the previous images. Reverting just the
version number cannot restore credentials or queue state.
