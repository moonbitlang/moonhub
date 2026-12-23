#!/usr/bin/env bash
set -euo pipefail
if [[ -z "${MOONHUB_TEST_POSTGRES_CONFIG:-}" ]]; then
  cleanup_postgres() {
    local status=$?
    if [[ -n "${MOONHUB_TEST_POSTGRES_CONTAINER:-}" ]]; then
      bash scripts/postgres-summary.sh || status=1
    fi
    if [[ -n "${container:-}" ]]; then docker stop "$container" >/dev/null; fi
    if [[ -n "${temporary:-}" ]]; then rm -f "$temporary/postgres.json"; rmdir "$temporary"; fi
    exit "$status"
  }
  trap cleanup_postgres EXIT
  source scripts/start-test-postgres.sh
fi
moon -C moonhub_server test --strip --deny-warn database
moon -C moonhub_server test --strip --deny-warn repository/ref_events_wbtest.mbt
moon -C moonhub_server test --strip --deny-warn identity --filter 'API token scope*'
moon -C moonhub_server test --strip --deny-warn identity/login_wbtest.mbt
moon -C moonhub_server test --strip --deny-warn identity/delegated_access_tokens_wbtest.mbt
moon -C moonhub_server test --strip --deny-warn web/api/native/delegated_access_tokens_wbtest.mbt web/api/native/repositories_wbtest.mbt web/api/native/branch_protection_wbtest.mbt web/api/native/mirrors_wbtest.mbt
moon -C moonhub_server test --strip --deny-warn web/api/native/api_wbtest.mbt --filter 'write tokens cannot implicitly approve*'
moon -C moonhub_server test --strip --deny-warn pipeline --filter 'PostgreSQL *'
moon -C moonhub_server test --strip --deny-warn pipeline/runtime/display_wbtest.mbt pipeline/run_timing_wbtest.mbt
moon -C moonhub_server test --strip --deny-warn pipeline/display_wbtest.mbt --filter 'timeout and lost*'
moon -C moonhub_server test --strip --deny-warn pipeline/environments_wbtest.mbt pipeline/provider_scope_wbtest.mbt
moon -C moonhub_server test --strip --deny-warn pipeline/merge_checks_wbtest.mbt --filter 'MR worker and merge worker reject changed target and revoked permissions'
moon -C moonhub_server test --strip --deny-warn collaboration webhooks mail/notifications_wbtest.mbt
