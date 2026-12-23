#!/usr/bin/env bash
set -euo pipefail
# An earlier setup failure can leave the always-run step without a cluster.
if [[ -z "${MOONHUB_TEST_POSTGRES_CONTAINER:-}" ]]; then exit 0; fi
: "${GITHUB_STEP_SUMMARY:?Expected a job summary}"
# Return only numbers and fixed labels. Never export statement text or parameters.
docker exec -i "$MOONHUB_TEST_POSTGRES_CONTAINER" psql -XAtq -v ON_ERROR_STOP=1 -U postgres moonhub <<'SQL' | tee -a "$GITHUB_STEP_SUMMARY"
SELECT '### PostgreSQL ' || current_setting('server_version') || ' performance';
SELECT '';
SELECT '| Metric | Count |';
SELECT '| --- | ---: |';
SELECT '| SQL calls | ' || sum(calls) || ' |' FROM pg_stat_statements;
SELECT '| Advisory lock queries | ' || coalesce(sum(calls),0) || ' |' FROM pg_stat_statements WHERE query ~* '^\s*WITH resource AS .*pg_advisory_xact_lock';
SELECT '| Statistics eviction batches | ' || dealloc || ' |' FROM pg_stat_statements_info;
SELECT '| One-second samples | ' || count(*) || ' |' FROM wait_samples;
SELECT '| Waiting sessions summed across samples | ' || coalesce(sum(waiting),0) || ' |' FROM wait_samples;
SELECT '| Advisory waiters summed across samples | ' || coalesce(sum(advisory),0) || ' |' FROM wait_samples;
SELECT '| Peak advisory waiters | ' || coalesce(max(advisory),0) || ' |' FROM wait_samples;
SELECT '';
SELECT '| Scenario | ms | Chunks | SQL calls | Authorization checks | Advisory lock queries |';
SELECT '| --- | ---: | ---: | ---: | ---: | ---: |';
SELECT format('| %s | %s | %s | %s | %s | %s |', scenario, elapsed_ms, chunks, calls, checks, locks)
FROM fixture_times WHERE scenario IN ('Template initialization','65 MiB archive','256 block upload') ORDER BY scenario;
SQL
