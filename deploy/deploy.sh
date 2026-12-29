#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
# shellcheck source=deploy/recovery.sh
. "$ROOT/deploy/recovery.sh"
# shellcheck source=deploy/base-image.sh
. "$ROOT/deploy/base-image.sh"
if [ "${1:-}" = restore ]; then
  shift
  restore_backup "$@"
  exit
fi
RECOVERY_TOOL_REVISION=$(git rev-parse HEAD)
if [ "$#" -gt 1 ]; then
  printf 'Commands do not accept additional options.\n' >&2
  exit 2
fi

DEPLOY_ENV=${MOONHUB_DEPLOY_ENV_FILE:-$ROOT/deploy/deploy.env}
if [ -n "${MOONHUB_DEPLOY_ENV_FILE:-}" ] && [ ! -f "$DEPLOY_ENV" ]; then
  printf 'Deployment settings file is missing: %s\n' "$DEPLOY_ENV" >&2
  exit 1
fi
if [ -f "$DEPLOY_ENV" ]; then
# Operator-owned deployment settings and backup path.
  set -a
  # shellcheck disable=SC1090
  . "$DEPLOY_ENV"
  set +a
fi

PROJECT=${MOONHUB_COMPOSE_PROJECT_NAME:-moonhub}
[[ "$PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { printf 'Invalid Compose project name\n' >&2; exit 1; }
WAIT_TIMEOUT=${MOONHUB_DEPLOY_WAIT_TIMEOUT:-300}
BACKUP_ROOT=${MOONHUB_BACKUP_DIR:-$ROOT/backups}
BACKUP_KEEP=${MOONHUB_BACKUP_KEEP:-2}
[[ "$BACKUP_KEEP" =~ ^[0-9]+$ ]] && [ "$BACKUP_KEEP" -le 1000 ] || {
  printf 'MOONHUB_BACKUP_KEEP must be an integer from 0 through 1000\n' >&2; exit 1;
}
ROOT_PASSWORD_FILE=${MOONHUB_ROOT_PASSWORD_FILE:-$ROOT/deploy/secrets/root_password}
RELEASE=${MOONHUB_RELEASE_TAG:-$(git rev-parse --short=12 HEAD)}
RUNTIME_IMAGE=${MOONHUB_IMAGE:-moonhub:$RELEASE}
PULL_IMAGES=${MOONHUB_PULL:-1}
BUILD_IMAGES=${MOONHUB_BUILD_IMAGES:-1}
USE_CN_MIRRORS=${MOONHUB_USE_CN_MIRRORS:-0}
REBUILD_BASE=${MOONHUB_BASE_REBUILD:-0}
OIDC_FILE=${MOONHUB_OIDC_CONFIG_FILE:-}
STORAGE_FILE=${MOONHUB_STORAGE_CONFIG_FILE:-}
STORAGE_AWS_DIR=${MOONHUB_STORAGE_AWS_DIR:-}
WEB_ROLLBACK=$(git rev-parse --git-path moonhub-web-rollout)
# shellcheck source=deploy/web-blue-green.sh
. "$ROOT/deploy/web-blue-green.sh"

compose=(docker compose --env-file /dev/null --project-name "$PROJECT"
  -f "$ROOT/compose.yaml")
if [ -n "$OIDC_FILE" ]; then
  compose+=( -f "$ROOT/deploy/compose.oidc.yaml" )
fi
if [ -n "$STORAGE_FILE" ]; then
  compose+=( -f "$ROOT/deploy/compose.storage.yaml" )
fi
if [ -n "$STORAGE_AWS_DIR" ]; then
  [ -n "$STORAGE_FILE" ] || { printf 'AWS storage credentials require storage configuration.\n' >&2; exit 1; }
  compose+=( -f "$ROOT/deploy/compose.storage-aws.yaml" )
fi
for toggle in "$PULL_IMAGES" "$BUILD_IMAGES" "$REBUILD_BASE"; do
  [[ "$toggle" = 0 || "$toggle" = 1 ]] || { printf 'Deployment switches must be 0 or 1\n' >&2; exit 1; }
done
[[ "$USE_CN_MIRRORS" = 0 || "$USE_CN_MIRRORS" = 1 ]] || {
  printf 'MOONHUB_USE_CN_MIRRORS must be 0 or 1\n' >&2; exit 1;
}

lock_dir=${MOONHUB_DEPLOY_LOCK_DIR:-/tmp/moonhub-deploy.lock}
if ! mkdir "$lock_dir" 2>/dev/null; then
  printf 'Another deployment is already running: %s\n' "$lock_dir" >&2
  exit 1
fi
BUILD_STAGE=''
SWITCH_STARTED=0
cleanup_lock() {
  local status=$?
  if [ -n "${BACKUP_DIR:-}" ] && [[ "$(basename "$BACKUP_DIR")" = .partial-* ]]; then
    rm -rf -- "$BACKUP_DIR"
  fi
  if [ -n "$BUILD_STAGE" ]; then rm -rf -- "$BUILD_STAGE"; fi
  rmdir "$lock_dir" 2>/dev/null || true
  return "$status"
}
trap cleanup_lock EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export MOONHUB_IMAGE="$RUNTIME_IMAGE"
export MOONHUB_ROOT_PASSWORD_FILE="$ROOT_PASSWORD_FILE"
export MOONHUB_USE_CN_MIRRORS="$USE_CN_MIRRORS"
export MOONHUB_OIDC_CONFIG_FILE="$OIDC_FILE"
export MOONHUB_STORAGE_CONFIG_FILE="$STORAGE_FILE"
export MOONHUB_STORAGE_AWS_DIR="$STORAGE_AWS_DIR"

usage() {
  cat <<'EOF'
Usage: deploy/deploy.sh <command>

Commands:
  upgrade   Build first, back up, then switch Web and SSH.
  upgrade-web Switch compatible Web images through Nginx while serving requests.
  check-upgrade-web Verify that a prepared release qualifies for a blue-green switch.
  check-web-route Verify Nginx routes to the primary Web container.
  build     Build application images only; running services are untouched.
  build-base Build the dependency base only, or reuse it if already present.
  backup    Back up the stopped Web and SSH services.
  restore <backup> [--replace] [--project NAME --http-port PORT --ssh-port PORT]
            --postgres-config-dir DIR
            Restore exact saved images and data; --replace first backs up the target.
  status    Show Compose service status.
  config    Validate the resolved Compose configuration.
  check-upgrade Check an existing site's mounts and database with the candidate Web image.
  check-oidc Validate the optional OIDC configuration with the matching Web image.

Set MOONHUB_USE_CN_MIRRORS=1 for domestic Debian/MoonBit sources (default: 0).
Set MOONHUB_BASE_REBUILD=1 to refresh the dependency base, including security updates.
Set MOONHUB_DEPLOY_ENV_FILE to an operator-owned env file for persistent settings.
The default settings file is deploy/deploy.env (ignored by Git).
EOF
}

require_file() {
  local path=$1 label=$2
  if [ ! -f "$path" ]; then
    printf '%s is missing: %s\n' "$label" "$path" >&2
    exit 1
  fi
}

validate_inputs() {
  [[ "${MOONHUB_POSTGRES_CONFIG_DIR:-}" = /* ]] || {
    printf 'Set MOONHUB_POSTGRES_CONFIG_DIR to an absolute PostgreSQL configuration directory.\n' >&2
    exit 1
  }
  require_file "$MOONHUB_POSTGRES_CONFIG_DIR/postgres.json" "PostgreSQL configuration"
  require_file "$ROOT_PASSWORD_FILE" "root password secret"
  if [ -n "$OIDC_FILE" ]; then
    [[ "$OIDC_FILE" = /* && "$OIDC_FILE" != *','* && "$OIDC_FILE" != *$'\n'* && "$OIDC_FILE" != *$'\r'* && ! -L "$OIDC_FILE" ]] || {
      printf 'OIDC configuration must be an absolute, regular non-symlink file path.\n' >&2; exit 1;
    }
    require_file "$OIDC_FILE" "OIDC configuration"
  fi
  if [ -n "$STORAGE_FILE" ]; then
    [[ "$STORAGE_FILE" = /* && "$STORAGE_FILE" != *','* && "$STORAGE_FILE" != *$'\n'* && "$STORAGE_FILE" != *$'\r'* && ! -L "$STORAGE_FILE" ]] || {
      printf 'Storage configuration must be an absolute, regular non-symlink file path.\n' >&2; exit 1;
    }
    require_file "$STORAGE_FILE" "storage configuration"
  fi
  if [ -n "$STORAGE_AWS_DIR" ]; then
    [[ "$STORAGE_AWS_DIR" = /* && "$STORAGE_AWS_DIR" != *','* && "$STORAGE_AWS_DIR" != *$'\n'* && "$STORAGE_AWS_DIR" != *$'\r'* && ! -L "$STORAGE_AWS_DIR" && -d "$STORAGE_AWS_DIR" ]] || {
      printf 'AWS storage credentials must use an absolute, existing non-symlink directory.\n' >&2; exit 1;
    }
    require_file "$STORAGE_AWS_DIR/config" "AWS storage profile"
  fi
  "$@"
}

validate_oidc() {
  [ -n "$OIDC_FILE" ] || return 0
  docker run --rm --network none --read-only --pids-limit 64 --memory 128m --cpus 1 \
    --mount "type=bind,src=$OIDC_FILE,dst=/run/secrets/workflow_oidc,readonly" \
    --entrypoint moonhub "$RUNTIME_IMAGE" oidc-check /run/secrets/workflow_oidc
}

validate_storage() {
  [ -n "$STORAGE_FILE" ] || return 0
  docker run --rm --network none --read-only --pids-limit 64 --memory 256m --cpus 1 \
    --user git \
    --mount "type=bind,src=$STORAGE_FILE,dst=/run/secrets/blob_storage,readonly" \
    --entrypoint moonhub "$RUNTIME_IMAGE" storage-check /run/secrets/blob_storage
}

verify_oidc() {
  [ -n "$OIDC_FILE" ] || return 0
  local command=("${compose[@]}" exec -T --user git web)
  if [ "$#" = 1 ]; then command=(docker exec -i --user git "$1"); fi
  "${command[@]}" node --no-warnings - <<'JS'
const fs = require('node:fs');
const crypto = require('node:crypto');
(async () => {
  const config = JSON.parse(fs.readFileSync('/run/moonhub/workflow-oidc.json', 'utf8'));
  const publicKey = crypto.createPublicKey(config.private_key);
  const kid = crypto.createHash('sha256').update(publicKey.export({type:'spki',format:'der'})).digest('base64url');
  const request = async path => {
    const response = await fetch('http://127.0.0.1:8080' + path, {signal:AbortSignal.timeout(10000)});
    if (!response.ok) throw Error('OIDC endpoint unavailable');
    return response.json();
  };
  const discovery = await request('/.well-known/openid-configuration');
  const jwks = await request('/-/oidc/jwks');
  if (discovery.issuer !== config.issuer || discovery.jwks_uri !== config.issuer + '/-/oidc/jwks' ||
      !jwks.keys.some(key => key.kid === kid && key.alg === 'RS256' && !key.d)) throw Error('OIDC identity mismatch');
  console.log('Workflow OIDC issuer and signing key verified');
})().catch(() => { console.error('Workflow OIDC verification failed'); process.exitCode = 1; });
JS
}

validate_compose() {
  "${compose[@]}" config --quiet
}

validate_upgrade() {
  local ids target web live candidate network postgres ssh_identity
  target=$("${compose[@]}" config --format json | jq -ce '{
    data: .volumes.data.name, keys: .volumes["ssh-host-keys"].name,
    network: .networks.default.name,
    postgres: (.services.web.volumes[] | select(.target == "/run/secrets/moonhub-postgres").source)
  }')
  network=$(jq -er '.network' <<< "$target")
  postgres=$(jq -er '.postgres' <<< "$target")
  ids=$(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT")
  if [ -z "$ids" ]; then
    [ "$1" = allow-install ] && return 0
    printf 'No existing deployment found for upgrade. Check the Compose project.\n' >&2
    return 1
  fi
  # A restore creates new volumes under the same Compose project. Inspect the
  # actual containers before trusting the controller backup's production.env.
  # shellcheck disable=SC2086
  web=$(docker inspect $ids | jq -er --argjson target "$target" '
    def service($name): map(select(.Config.Labels["com.docker.compose.service"] == $name))
      | if length == 1 then .[0] else error("Expected one " + $name + " container") end;
    def mounted($path; $name): any(.Mounts[]; .Type == "volume" and .Destination == $path and .Name == $name);
    service("web") as $web | service("ssh") as $ssh |
    if all(($web, $ssh);
      mounted("/data"; $target.data) and
      any(.Mounts[]; .Type == "bind" and .Destination == "/run/secrets/moonhub-postgres"
          and .RW == false and .Source == $target.postgres))
      and ($ssh | mounted("/var/lib/moonhub/ssh"; $target.keys))
    then $web.Id
    else error("Web and SSH must both use PostgreSQL and match the configured mounts. Check MOONHUB_POSTGRES_CONFIG_DIR, MOONHUB_DATA_VOLUME and MOONHUB_SSH_KEYS_VOLUME against the restored upgrade.env.")
    end')
  live=$(docker exec -i --user git "$web" node --no-warnings - < "$ROOT/deploy/upgrade-identity.cjs")
  if [ "$1" = blue-green ]; then
    ssh_identity=$(docker exec -i --user git "$PROJECT-ssh-1" node --no-warnings - < "$ROOT/deploy/upgrade-identity.cjs") || return 1
    [ "$ssh_identity" = "$live" ] || {
      printf 'Running Web and SSH resolve different PostgreSQL databases. Use the drained upgrade.\n' >&2; return 1;
    }
  fi
  candidate=$(docker run --rm -i --pull never --network "$network" \
    --mount "type=bind,src=$postgres,dst=/run/secrets/moonhub-postgres,readonly" \
    "$RUNTIME_IMAGE" node --no-warnings - < "$ROOT/deploy/upgrade-identity.cjs")
  if [[ ! "$live" =~ ^[a-f0-9]{64}$ || "$live" != "$candidate" ]]; then
    printf 'Candidate PostgreSQL database or schema differs from running Web. Refusing upgrade.\n' >&2
    return 1
  fi
}

build_images() {
  validate_inputs true
  validate_compose
  if [ "$BUILD_IMAGES" != 1 ]; then
    printf 'Using prebuilt Web and SSH image: %s\n' "$RUNTIME_IMAGE"
    docker image inspect "$RUNTIME_IMAGE" >/dev/null
    return
  fi
  [ -z "$(git status --porcelain --untracked-files=normal)" ] || {
    printf 'Refusing image build from a dirty worktree.\n' >&2; return 1;
  }
  ensure_base_image
  printf 'Building Web/SSH image: %s\n' "$RUNTIME_IMAGE"
  # Never pull a local base tag from a registry during an application build.
  "${compose[@]}" build web
}

wait_running() {
  local service=$1 id status
  id=$("${compose[@]}" ps -q "$service")
  [ -n "$id" ] || { printf 'Service has no container: %s\n' "$service" >&2; return 1; }
  status=$(docker inspect -f '{{.State.Status}}' "$id")
  [ "$status" = running ] || { printf 'Service is not running: %s (%s)\n' "$service" "$status" >&2; return 1; }
}

start_services() {
  "${compose[@]}" up -d --no-build --pull never --force-recreate \
    --remove-orphans web ssh --wait --wait-timeout "$WAIT_TIMEOUT"
  wait_running web
  wait_running ssh
  verify_oidc
}

upgrade() {
  if [ -f "$WEB_ROLLBACK" ] || [ -f "$(git rev-parse --git-path moonhub-web-preflight-checkout)" ]; then
    printf 'Recover the interrupted blue-green Web deployment before a full upgrade.\n' >&2
    return 1
  fi
  [ -z "$(git status --porcelain --untracked-files=normal)" ] || {
    printf 'Refusing deployment from a dirty worktree. Commit or stash changes first.\n' >&2
    exit 1
  }
  local migration_timeout=${MOONHUB_MIGRATION_TIMEOUT:-600}
  [[ "$migration_timeout" =~ ^[1-9][0-9]{0,6}$ ]] && [ "$migration_timeout" -le 2147483 ] || {
    printf 'MOONHUB_MIGRATION_TIMEOUT must be an integer from 1 through 2147483 seconds\n' >&2
    return 1
  }
  recovery_requirements
  build_images
  validate_oidc
  validate_storage
  validate_upgrade allow-install
  prepare_backup
  printf 'All images ready. Stopping Web and SSH for backup and switch...\n'
  if [ -n "${MOONHUB_SWITCH_MARKER:-}" ]; then touch "$MOONHUB_SWITCH_MARKER"; fi
  SWITCH_STARTED=1
  "${compose[@]}" stop
  finish_backup
  printf 'Migrating PostgreSQL with %s before starting services...\n' "$RUNTIME_IMAGE"
  "${compose[@]}" run --rm --no-deps --pull never -T web moonhub migrate --timeout-seconds "$migration_timeout"
  start_services
  if [ -n "${MOONHUB_SWITCH_MARKER:-}" ]; then rm -f -- "$MOONHUB_SWITCH_MARKER"; fi
  prune_backups
  "${compose[@]}" ps
  printf 'Deployment running Web/SSH=%s (checkout %s)\n' "$RUNTIME_IMAGE" "$RECOVERY_TOOL_REVISION"
}

backup() {
  validate_inputs true
  validate_compose
  prepare_backup
  finish_backup
  prune_backups
}

status() {
  validate_compose
  "${compose[@]}" ps
  verify_oidc
}

config() {
  validate_inputs true
  "${compose[@]}" config
}

case "${1:-upgrade}" in
  upgrade) upgrade ;;
  upgrade-web) web_blue_green ;;
  check-upgrade-web) check_web_rollout ;;
  recover-web) if [ -f "$WEB_ROLLBACK" ]; then validate_web_rollout_inputs; recover_web_rollout; fi ;;
  finalize-web) web_route verify primary; finish_web_rollout ;;
  check-web-route) web_route verify primary ;;
  build) build_images ;;
  build-base) ensure_base_image ;;
  backup) backup ;;
  status) status ;;
  config) config ;;
  check-upgrade) validate_inputs true; validate_oidc; validate_upgrade existing ;;
  check-oidc) validate_inputs true; validate_oidc ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
