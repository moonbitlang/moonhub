#!/usr/bin/env bash
# Source from the integration suite, or run on an ephemeral GitHub runner.
set -euo pipefail
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  : "${GITHUB_ENV:?Run through scripts/postgres-backend-test.sh outside GitHub Actions}"
fi
temporary=$(mktemp -d)
chmod 700 "$temporary"
# Disposable test container: disable crash-recovery durability overhead.
options=(
  -c max_locks_per_transaction=512
  -c fsync=off
  -c synchronous_commit=off
  -c full_page_writes=off
  -c checkpoint_timeout=30min
  -c max_wal_size=1GB
)
test_metrics=${TEST_POSTGRES_METRICS:-${MOONHUB_TEST_METRICS:-}}
if [[ "${GITHUB_ACTIONS:-}" == true && "$test_metrics" == 1 ]]; then
  options+=(-c shared_preload_libraries=pg_stat_statements -c pg_stat_statements.max=150000
    -c pg_stat_statements.track_utility=off -c pg_stat_statements.save=off)
fi
image="postgres:${TEST_POSTGRES_VERSION:-${MOONHUB_TEST_POSTGRES_VERSION:-16}}-alpine"
if ! docker image inspect "$image" >/dev/null 2>&1; then
  for ((attempt=1; attempt<=4; attempt++)); do
    if docker pull "$image" >&2; then break; fi
    if ((attempt == 4)); then echo "Docker pull $image failed after 4 attempts" >&2; exit 1; fi
    echo "Docker pull $image failed (attempt $attempt/4), retrying in 5s..." >&2
    sleep 5
  done
fi
container=$(docker run --detach --rm --publish 127.0.0.1::5432 \
  --tmpfs /tmp/pgdata-root:rw,size=2g \
  --env PGDATA=/tmp/pgdata-root/data \
  --env POSTGRES_PASSWORD=fixture-password --env POSTGRES_DB=moonhub \
  "$image" \
  "${options[@]}")
for ((attempt=1; attempt<=60; attempt++)); do
  if docker exec "$container" pg_isready -h 127.0.0.1 -d moonhub -U postgres >/dev/null; then break; fi
  if ((attempt == 60)); then echo "PostgreSQL startup timed out" >&2; exit 1; fi
  sleep 1
done
if [[ "${GITHUB_ACTIONS:-}" == true && "$test_metrics" == 1 ]]; then
  export MOONHUB_TEST_POSTGRES_CONTAINER="$container"
  docker exec -i "$container" psql -Xq -v ON_ERROR_STOP=1 -U postgres moonhub <<'SQL'
CREATE EXTENSION pg_stat_statements;
CREATE UNLOGGED TABLE fixture_times (scenario text, elapsed_ms bigint, chunks bigint, calls bigint, checks bigint, locks bigint);
CREATE UNLOGGED TABLE wait_samples (waiting bigint, advisory bigint);
SQL
  # Keep the sampler inside the disposable container across workflow steps.
  docker exec -i "$container" sh -c 'cat > /tmp/sample.sql' <<'SQL'
INSERT INTO wait_samples
SELECT count(*), count(*) FILTER (WHERE wait_event='advisory')
FROM pg_stat_activity WHERE wait_event_type='Lock'
\watch 1
SQL
  docker exec -d "$container" psql -Xq -v ON_ERROR_STOP=1 -U postgres moonhub -f /tmp/sample.sql
  if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "MOONHUB_TEST_POSTGRES_CONTAINER=$container" >> "$GITHUB_ENV"
  fi
fi
MOONHUB_TEST_POSTGRES_PORT=$(docker port "$container" 5432/tcp | cut -d: -f2)
export MOONHUB_TEST_CLONE_DATABASES=1
export MOONHUB_TEST_POSTGRES_CONFIG="$temporary/postgres.json"
printf '{"host":"127.0.0.1","port":%d,"user":"postgres","database":"moonhub","password":"fixture-password","tls":false}\n' \
  "$MOONHUB_TEST_POSTGRES_PORT" > "$MOONHUB_TEST_POSTGRES_CONFIG"

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "MOONHUB_TEST_CLONE_DATABASES=1" >> "$GITHUB_ENV"
  echo "MOONHUB_TEST_POSTGRES_CONFIG=$MOONHUB_TEST_POSTGRES_CONFIG" >> "$GITHUB_ENV"
fi
