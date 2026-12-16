#!/usr/bin/env bash
# Source from the integration suite, or run on an ephemeral GitHub runner.
set -euo pipefail
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  : "${GITHUB_ENV:?Run through scripts/postgres-backend-test.sh outside GitHub Actions}"
fi
temporary=$(mktemp -d)
chmod 700 "$temporary"
# Concurrent DROP SCHEMA CASCADE operations lock entire test schemas at once.
container=$(docker run --detach --rm --publish 127.0.0.1::5432 \
  --env POSTGRES_PASSWORD=fixture-password --env POSTGRES_DB=moonhub \
  "postgres:${MOONHUB_TEST_POSTGRES_VERSION:-16}-alpine" \
  -c max_locks_per_transaction=512)
for ((attempt=1; attempt<=60; attempt++)); do
  if docker exec "$container" pg_isready -h 127.0.0.1 -d moonhub -U postgres >/dev/null; then break; fi
  if ((attempt == 60)); then echo "PostgreSQL startup timed out" >&2; exit 1; fi
  sleep 1
done
MOONHUB_TEST_POSTGRES_PORT=$(docker port "$container" 5432/tcp | cut -d: -f2)
export MOONHUB_TEST_CLONE_DATABASES=1
export MOONHUB_TEST_POSTGRES_CONFIG="$temporary/postgres.json"
printf '{"host":"127.0.0.1","port":%d,"user":"postgres","database":"moonhub","password":"fixture-password","tls":false}\n' \
  "$MOONHUB_TEST_POSTGRES_PORT" > "$MOONHUB_TEST_POSTGRES_CONFIG"

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "MOONHUB_TEST_CLONE_DATABASES=1" >> "$GITHUB_ENV"
  echo "MOONHUB_TEST_POSTGRES_CONFIG=$MOONHUB_TEST_POSTGRES_CONFIG" >> "$GITHUB_ENV"
fi
