#!/bin/bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
PROJECT=fixture
RECOVERY_TOOL_REVISION=$(git rev-parse HEAD)
WAIT_TIMEOUT=0
RUNTIME_IMAGE=moonhub:candidate
. deploy/web-blue-green.sh
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
MOONHUB_HTTP_PORT=18080
MOONHUB_WEB_BRIDGE_PORT=18081
MOONHUB_NGINX_WEB_UPSTREAM_FILE=$work/upstream
WEB_ROLLBACK=$MOONHUB_NGINX_WEB_UPSTREAM_FILE.rollback
MOONHUB_SERVER=https://fixture.invalid
old=$(printf 'sha256:%064d' 1)
new=$(printf 'sha256:%064d' 2)
hash=$(printf '%064d' 3)

compose=(fixture_compose)
fixture_compose() {
  case "$1" in
    config) printf 'web %s\n' "$hash" ;;
    run) printf '%s\n' "$new" > "$work/bridge" ;;
    up)
      [ "$(cat "$work/route")" = bridge ]
      printf '%s\n' "$MOONHUB_IMAGE" > "$work/primary"
      if [ -e "$work/fail" ] && [ "$MOONHUB_IMAGE" = "$new" ]; then return 1; fi
      ;;
    *) return 1 ;;
  esac
}

build_images() { :; }
validate_oidc() { :; }
validate_storage() { :; }
verify_oidc() { :; }
validate_upgrade() { [ "$1" = existing ]; }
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
    'image inspect') printf '%s\n' "$new"; return ;;
    'container inspect') [ -f "$work/bridge" ]; return ;;
    'stop fixture-web-bridge') return 0 ;;
    'rm fixture-web-bridge') unlink "$work/bridge"; return ;;
  esac
  [ "$1" = inspect ] && [ "$2" = -f ] || return 1
  case "$3" in
    '{{.Image}} {{.State.Health.Status}}')
      local slot=primary
      if [ "$4" = fixture-web-bridge ]; then slot=bridge; fi
      printf '%s healthy\n' "$(cat "$work/$slot")"
      ;;
    '{{.Image}}') cat "$work/primary" ;;
    '{{.Config.Image}}') printf 'moonhub:installed\n' ;;
    *'org.opencontainers.image.revision'*) printf '%s\n' "$RECOVERY_TOOL_REVISION" ;;
    *'com.docker.compose.config-hash'*) printf '%s\n' "$hash" ;;
    *'com.docker.compose.oneoff'*) printf 'fixture True\n' ;;
    *) return 1 ;;
  esac
}

reset_primary() {
  printf 'primary\n' > "$work/route"
  printf '%s\n' "$old" > "$work/primary"
}

reset_primary
web_blue_green
[ "$(cat "$work/primary")" = "$new" ]
[ "$(cat "$work/route")" = primary ]
[ ! -e "$work/bridge" ] && [ ! -e "$WEB_ROLLBACK" ]

reset_primary
touch "$work/fail"
if web_blue_green; then exit 1; fi
[ "$(cat "$work/primary")" = "$old" ]
[ "$(cat "$work/route")" = primary ]
[ ! -e "$work/bridge" ] && [ ! -e "$WEB_ROLLBACK" ]

unlink "$work/fail"
printf '%s %s\n' "$old" "$new" > "$WEB_ROLLBACK"
printf 'bridge\n' > "$work/route"
printf '%s\n' "$new" > "$work/bridge"
printf '%s\n' "$new" > "$work/primary"
web_blue_green
[ "$(cat "$work/primary")" = "$new" ]
[ "$(cat "$work/route")" = primary ]
[ ! -e "$work/bridge" ] && [ ! -e "$WEB_ROLLBACK" ]
printf 'Web rollout cutover, rollback and recovery passed.\n'
