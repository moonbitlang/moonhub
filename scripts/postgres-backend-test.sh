#!/usr/bin/env bash
set -euo pipefail
temporary=$(mktemp -d)
chmod 700 "$temporary"
container=""
trap 'if [ -n "$container" ]; then docker stop "$container" >/dev/null; fi; rm -f "$temporary/postgres.json"; rmdir "$temporary"' EXIT
container=$(docker run --detach --rm --publish 127.0.0.1::5432 \
  --env POSTGRES_PASSWORD=fixture-password --env POSTGRES_DB=moonhub \
  "postgres:${MOONHUB_TEST_POSTGRES_VERSION:-16}-alpine")
for ((attempt=1; attempt<=60; attempt++)); do
  if docker exec "$container" pg_isready -h 127.0.0.1 -d moonhub -U postgres >/dev/null; then break; fi
  sleep 1
done
export MOONHUB_TEST_POSTGRES_PORT
MOONHUB_TEST_POSTGRES_PORT=$(docker port "$container" 5432/tcp | cut -d: -f2)
export MOONHUB_TEST_POSTGRES_CONFIG="$temporary/postgres.json"
printf '{"host":"127.0.0.1","port":%d,"user":"postgres","database":"moonhub","password":"fixture-password","tls":false}\n' \
  "$MOONHUB_TEST_POSTGRES_PORT" > "$MOONHUB_TEST_POSTGRES_CONFIG"
moon test --strip -j 1 --deny-warn database --filter 'PostgreSQL*'
moon test --strip -j 1 --deny-warn repository/ref_events_wbtest.mbt
moon test --strip -j 1 --deny-warn identity --filter 'API token scope*'
moon test --strip -j 1 --deny-warn identity/delegated_access_tokens_wbtest.mbt
moon test --strip -j 1 --deny-warn web/api/native/delegated_access_tokens_wbtest.mbt web/api/native/repositories_wbtest.mbt
moon test --strip -j 1 --deny-warn pipeline --filter 'PostgreSQL serializes competing pipeline claims'
moon test --strip -j 1 --deny-warn pipeline/runtime/display_wbtest.mbt pipeline/run_timing_wbtest.mbt
moon test --strip -j 1 --deny-warn pipeline/display_wbtest.mbt --filter 'timeout and lost*'
moon test --strip -j 1 --deny-warn pipeline/environments_wbtest.mbt pipeline/provider_scope_wbtest.mbt
moon test --strip -j 1 --deny-warn pipeline/merge_checks_wbtest.mbt --filter 'MR worker and merge worker reject changed target and revoked permissions'
moon test --strip -j 1 --deny-warn collaboration webhooks
