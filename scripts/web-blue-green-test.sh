#!/bin/bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
PROJECT=fixture
RECOVERY_TOOL_REVISION=$(git rev-parse HEAD)
WAIT_TIMEOUT=0
RUNTIME_IMAGE=moonhub:candidate
OIDC_FILE=''
STORAGE_FILE=''
STORAGE_AWS_DIR=''
. deploy/web-blue-green.sh
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
MOONHUB_HTTP_PORT=18080
MOONHUB_WEB_BRIDGE_PORT=18081
MOONHUB_NGINX_WEB_UPSTREAM_FILE=$work/upstream
WEB_ROLLBACK=$MOONHUB_NGINX_WEB_UPSTREAM_FILE.rollback
MOONHUB_SERVER=https://fixture.invalid
MOONHUB_POSTGRES_CONFIG_DIR=$work
ROOT_PASSWORD_FILE=$work/root_password
touch "$work/postgres.json" "$ROOT_PASSWORD_FILE"
old=$(printf 'sha256:%064d' 1)
new=$(printf 'sha256:%064d' 2)
hash=$(printf '%064d' 3)

compose=(fixture_compose)
fixture_compose() {
  case "$1" in
    config)
      if [ "$2" = --hash ]; then printf 'web %s\n' "$hash"; else printf '{}\n'; fi ;;
    run) printf '%s\n' "$new" > "$work/bridge" ;;
    up)
      [ "$(cat "$work/route")" = bridge ] || [ -e "$work/no-endpoints" ] || return 1
      printf '%s\n' "$MOONHUB_IMAGE" > "$work/primary"
      if [ -e "$work/fail" ] && [ "$MOONHUB_IMAGE" = "$new" ]; then return 1; fi
      ;;
    *) return 1 ;;
  esac
}

build_images() { :; }
validate_oidc() { :; }
validate_storage() { [ -z "$STORAGE_FILE" ] || [ -f "$STORAGE_FILE" ]; }
verify_oidc() { :; }
validate_upgrade() { [ "$1" = blue-green ]; }
curl() { [ "$(cat "$work/route")" = primary ]; }

web_route() {
  case "$1" in
    verify) [ "$(cat "$work/route")" = "$2" ] ;;
    switch)
      [ -f "$work/$2" ] || return 1
      printf '%s\n' "$2" > "$work/route"
      ;;
    *) return 1 ;;
  esac
}

docker() {
  case "$1 $2" in
    'exec -i')
      if [ "$6" = cmp ]; then
        [ "$7" = -s ] && [ "$8" = /run/moonhub/blob-storage.json ] &&
          [ ! -f "$work/storage-mismatch" ] && cmp -s "$STORAGE_FILE" -
      elif [ "$6" = node ]; then
        cat >/dev/null && [ ! -f "$work/storage-unavailable" ] &&
          { [ "$5" != fixture-web-bridge ] || [ ! -f "$work/storage-denied" ]; }
      else
        return 1
      fi
      return
      ;;
    'image inspect') printf '%s\n' "$new"; return ;;
    'container inspect') [ -f "$work/bridge" ]; return ;;
    'update --restart') touch "$work/restart-policy"; return ;;
    'start fixture-web-bridge') rm -f "$work/stopped"; return ;;
    'stop fixture-web-bridge') return 0 ;;
    'rm fixture-web-bridge') unlink "$work/bridge"; return ;;
  esac
  [ "$1" = inspect ] && [ "$2" = -f ] || return 1
  case "$3" in
    '{{.Image}} {{.State.Health.Status}}')
      local slot=primary
      if [ "$4" = fixture-web-bridge ]; then
        [ ! -e "$work/stopped" ] || return 1
        slot=bridge
      fi
      printf '%s healthy\n' "$(cat "$work/$slot")"
      ;;
    '{{.Image}}')
      if [ "$4" = fixture-web-bridge ]; then cat "$work/bridge"; else cat "$work/primary"; fi ;;
    '{{.State.Health.Status}}') printf 'healthy\n' ;;
    '{{.Config.Image}}') printf 'moonhub:installed\n' ;;
    *'org.opencontainers.image.revision'*) printf '%s\n' "$RECOVERY_TOOL_REVISION" ;;
    *'com.docker.compose.config-hash'*) printf '%s\n' "$hash" ;;
    *'com.docker.compose.oneoff'*) printf 'fixture True web\n' ;;
    *) return 1 ;;
  esac
}

git() {
  if [ "$1" = cat-file ] && [[ "$3" = *:moonhub_server/web/schedule_epoch.mbt ]]; then
    [ ! -e "$work/legacy-scheduler" ]
  else
    command git "$@"
  fi
}

reset_primary() {
  printf 'primary\n' > "$work/route"
  printf '%s\n' "$old" > "$work/primary"
}

reset_primary
touch "$work/legacy-scheduler"
set +e
(set -e; web_blue_green)
status=$?
set -e
[ "$status" -ne 0 ] && [ "$(cat "$work/primary")" = "$old" ] && [ ! -e "$WEB_ROLLBACK" ]
unlink "$work/legacy-scheduler"
web_blue_green
[ "$(cat "$work/primary")" = "$new" ]
[ "$(cat "$work/route")" = primary ]
[ -e "$work/restart-policy" ]
[ ! -e "$work/bridge" ] && [ ! -e "$WEB_ROLLBACK" ]

reset_primary
touch "$work/fail"
if web_blue_green; then exit 1; fi
[ "$(cat "$work/primary")" = "$old" ]
[ "$(cat "$work/route")" = primary ]
[ ! -e "$work/bridge" ] && [ ! -e "$WEB_ROLLBACK" ]

unlink "$work/fail"
printf '%s %s %s %s\n' "$old" "$new" "$RECOVERY_TOOL_REVISION" "$(web_settings_digest "$old")" > "$WEB_ROLLBACK"
printf 'bridge\n' > "$work/route"
printf '%s\n' "$new" > "$work/bridge"
printf '%s\n' "$new" > "$work/primary"
touch "$work/stopped"
printf 'drift\n' > "$work/postgres.json"
if recover_web_rollout; then exit 1; fi
[ "$(cat "$work/route")" = bridge ] && [ -e "$work/stopped" ]
: > "$work/postgres.json"
web_blue_green
[ ! -e "$work/stopped" ]
[ "$(cat "$work/primary")" = "$new" ]
[ "$(cat "$work/route")" = primary ]
[ ! -e "$work/bridge" ] && [ ! -e "$WEB_ROLLBACK" ]
reset_primary
STORAGE_FILE=$work/storage.json
STORAGE_AWS_DIR=$work/storage-aws
mkdir "$STORAGE_AWS_DIR"
printf '{"artifacts":"fixture"}\n' > "$STORAGE_FILE"
printf 'profile\n' > "$STORAGE_AWS_DIR/config"
touch "$work/storage-mismatch"
set +e
(set -e; web_blue_green)
status=$?
set -e
[ "$status" -ne 0 ] && [ "$(cat "$work/primary")" = "$old" ] && [ ! -e "$WEB_ROLLBACK" ]
unlink "$work/storage-mismatch"
touch "$work/storage-denied"
if web_blue_green; then exit 1; fi
[ "$(cat "$work/primary")" = "$old" ] && [ "$(cat "$work/route")" = primary ] && [ ! -e "$WEB_ROLLBACK" ]
unlink "$work/storage-denied"
MOONHUB_WEB_DEFER_FINALIZE=1 web_blue_green
printf '{}\n' > "$STORAGE_FILE"
if recover_web_rollout; then exit 1; fi
[ "$(cat "$work/primary")" = "$new" ] && [ -e "$WEB_ROLLBACK" ]
printf '{"artifacts":"fixture"}\n' > "$STORAGE_FILE"
printf 'renewed credential\n' > "$STORAGE_AWS_DIR/config"
touch "$work/storage-unavailable"
if recover_web_rollout; then exit 1; fi
[ "$(cat "$work/primary")" = "$old" ] && [ "$(cat "$work/route")" = primary ] && [ -e "$WEB_ROLLBACK" ]
unlink "$work/storage-unavailable"
recover_web_rollout
[ "$(cat "$work/primary")" = "$old" ] && [ ! -e "$WEB_ROLLBACK" ]
printf 'Web rollout cutover, rollback and recovery passed.\n'
