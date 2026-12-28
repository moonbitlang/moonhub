#!/usr/bin/env bash
set -euo pipefail

config_dir=${MOONHUB_POSTGRES_CONFIG_DIR:?}
config=$config_dir/postgres.json
export PGHOST PGPORT PGDATABASE PGUSER PGPASSWORD PGSSLMODE
PGHOST=$(jq -er '.host | strings | select(length > 0)' "$config")
PGPORT=$(jq -er '.port // 5432' "$config")
PGDATABASE=$(jq -er '.database | strings | select(length > 0)' "$config")
PGUSER=$(jq -er '.user | strings | select(length > 0)' "$config")
PGPASSWORD=$(jq -er '.password // ""' "$config")
if jq -e '.tls == false' "$config" >/dev/null; then
  PGSSLMODE=disable
else
  PGSSLMODE=verify-full
  export PGSSLROOTCERT="$config_dir/root.crt"
fi
export PGCONNECT_TIMEOUT=10
unset PGOPTIONS PGSERVICE PGSERVICEFILE PGHOSTADDR
exec pg_dump --format=custom
