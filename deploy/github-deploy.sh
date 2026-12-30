#!/usr/bin/env bash
# Installed root-owned on moonhub-web; invoked only by the scoped SSM document.
set -Eeuo pipefail
umask 077
release=false
drain_only=false
runner_only=false
runner_manifest=''
web_blue_green=false
web_preflight=false
if [[ ${1:-} == --release ]]; then
  release=true
  shift
fi
if $release && [[ ${1:-} == --drain-only ]]; then
  drain_only=true
  shift
fi
if $release && [[ ${1:-} == --runner-only ]]; then
  runner_only=true
  shift
fi
if $release && [[ ${1:-} == --web-blue-green ]]; then
  web_blue_green=true
  shift
  if [[ ${1:-} == --preflight ]]; then
    web_preflight=true
    shift
  fi
fi
if $release && [[ ${1:-} == --runner-manifest ]]; then
  [[ -z ${2:-} || ${2:-} =~ ^[0-9a-f]{64}$ ]] || { printf 'Invalid runner manifest checksum.\n' >&2; exit 2; }
  runner_manifest=$2
  shift 2
fi
$drain_only && [ -n "$runner_manifest" ] && { printf 'A drain-only command cannot carry a runner manifest.\n' >&2; exit 2; }
$runner_only && [ -z "$runner_manifest" ] && { printf 'A rolling runner refresh requires a manifest.\n' >&2; exit 2; }
$drain_only && $runner_only && { printf 'A drain-only command cannot refresh runners.\n' >&2; exit 2; }
if $web_blue_green && { $drain_only || $runner_only || [ -n "$runner_manifest" ]; }; then
  printf 'Blue-green Web deployment requires an application release.\n' >&2; exit 2
fi
[[ $# -ge 1 && $# -le 2 && $1 =~ ^[0-9a-f]{40}$ ]] || { printf 'Expected a full commit SHA.\n' >&2; exit 2; }
revision=$1
shift
if [ "$#" = 1 ]; then
  [[ "$1" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || { printf 'Invalid release image set.\n' >&2; exit 2; }
fi
exec 9>/run/lock/moonhub-github-deploy.lock
if $drain_only; then flock -w 300 9; else flock -w 6600 9; fi
mkdir -p /var/log/moonhub
log=$(mktemp /var/log/moonhub/deploy-"$revision".XXXXXX)
# SSM only returns the first 24 KB. Keep the full build log on the host and
# return its tail, including the final verification marker, to Actions.
exec 3>&1
runner_source=''
runner_env_file=''
restore_checkout=''
preflight_checkout=''
checkout_lock_held=false
take_checkout_lock() {
  if ! $checkout_lock_held; then
    exec 8>>"$production_lock"
    flock -n 8 || { printf 'Another production operation is running: %s\n' "$production_lock" >&2; return 1; }
    checkout_lock_held=true
  fi
}
release_checkout_lock() {
  exec 8>&-
  checkout_lock_held=false
}
finish() {
  local result=$?
  if [ -n "$preflight_checkout" ]; then
    if ! take_checkout_lock || ! git switch --no-overwrite-ignore --detach "$preflight_checkout" || ! rm -- "$preflight_journal"; then result=1; fi
    if [ "$result" -eq 0 ]; then printf 'MOONHUB_WEB_BLUE_GREEN_PREFLIGHT_OK:%s\n' "$revision"; fi
  elif [ "$result" -ne 0 ] && [ -n "$restore_checkout" ] && [ ! -f "$web_rollback" ] &&
    [ "$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}} {{.State.Health.Status}}' "$MOONHUB_COMPOSE_PROJECT_NAME-web-1")" = "$restore_checkout healthy" ]; then
    take_checkout_lock && git switch --no-overwrite-ignore --detach "$restore_checkout" ||
      printf 'Could not restore the verified production checkout.\n' >&2
  fi
  if [ -n "$runner_env_file" ]; then rm -f -- "$runner_env_file" || true; fi
  if [ -n "$runner_source" ]; then rm -rf -- "$runner_source" || true; fi
  tail -c 16000 "$log" >&3
  printf '\nDeployment log: %s\n' "$log" >&3
  exit "$result"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
exec >"$log" 2>&1
cd /srv/moonhub/source
[ -z "$(git status --porcelain --untracked-files=normal)" ] || { printf 'Refusing dirty source checkout.\n' >&2; exit 1; }
[ "$(git remote get-url origin)" = git@github.com:moonbitlang/moonhub.git ] || { printf 'Unexpected production origin.\n' >&2; exit 1; }
set -a
. deploy/production.env
set +a
preflight_journal=$(git rev-parse --git-path moonhub-web-preflight-checkout)
# Serialize checkout and unfinished-preflight repair with direct production
# operations. Child production commands take the same lock independently.
production_lock=${MOONHUB_PRODUCTION_LOCK_DIR:-/run/lock/$MOONHUB_COMPOSE_PROJECT_NAME-production.lock}
take_checkout_lock
[ -z "$(git status --porcelain --untracked-files=normal)" ] || { printf 'Refusing dirty source checkout.\n' >&2; exit 1; }
if [ -f "$preflight_journal" ]; then
  read -r interrupted_checkout < "$preflight_journal"
  [[ "$interrupted_checkout" =~ ^[a-f0-9]{40}$ ]] || { printf 'Invalid Web preflight checkout receipt.\n' >&2; exit 1; }
  git switch --no-overwrite-ignore --detach "$interrupted_checkout"
  rm -- "$preflight_journal"
fi
export MOONHUB_RUNNER_RELEASE_STATE=${MOONHUB_RUNNER_RELEASE_STATE:-/var/lib/moonhub-runner/releases}
apply_runner_release() {
  if [ -n "$runner_manifest" ]; then
    python3 deploy/production_runner_release.py apply "$revision" "$runner_manifest" || return 1
    if [ -f "$pending" ]; then
      printf 'Runner release remains pending after checkout verification: %s\n' "$pending" >&2
      return 1
    fi
    if ! verify_deployment "$revision" "${ssh_image:-}" "$@"; then
      printf 'Production health check failed after runner checkout verification.\n' >&2
      python3 deploy/production_runner_release.py recover "$revision" "$runner_manifest" || \
        printf 'Runner recovery requires attention: %s\n' "$pending" >&2
      return 1
    fi
    printf 'MOONHUB_RUNNERS_OK:%s:%s\n' "$revision" "$runner_manifest"
  fi
}

if [ -n "$runner_manifest" ]; then
  if [ -z "${MOONHUB_AWS_REGION:-}" ]; then
    printf 'Missing AWS region for the approved runner release.\n' >&2
    exit 1
  fi
  export AWS_DEFAULT_REGION=$MOONHUB_AWS_REGION
  : "${MOONHUB_RUNNER_RELEASE_FILE:?Set the private runner release policy before approving a release.}"
fi

verify_deployment() {
  local revision=$1 ssh_image=$2 expected_image container service
  shift 2
  ./deploy/production.sh status "$@" || return 1
  if [ "$#" = 1 ]; then
    expected_image=$(docker image inspect --format '{{.Id}}' "moonhub:${revision:0:12}-ci-$1") || return 1
  fi
  for service in web ssh; do
    container=$MOONHUB_COMPOSE_PROJECT_NAME-$service-1
    if [ "$service" = ssh ] && [ -n "$ssh_image" ]; then
      [ "$(docker inspect --format '{{.Image}}' "$container")" = "$ssh_image" ] || return 1
    else
      [ "$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$container")" = "$revision" ] || return 1
      if [ "$#" = 1 ]; then
        [ "$(docker inspect --format '{{.Image}}' "$container")" = "$expected_image" ] || return 1
      fi
    fi
    [ "$(docker inspect --format '{{.State.Health.Status}}' "$container")" = healthy ] || return 1
  done
  if [ -n "$ssh_image" ]; then ./deploy/production.sh check-web-route || return 1; fi
  systemctl is-active --quiet moonhub-runner-controller.service || return 1
  curl --fail --silent --show-error --output /dev/null "${MOONHUB_SERVER:?}/-/login"
}

read_deployment_receipt() {
  local extra
  read -r deployed batch deployed_ssh extra < "$receipt" || return 1
  [[ "$deployed" =~ ^[0-9a-f]{40}$ && -z "$extra" ]] || return 1
  if [ "$batch" = '-' ]; then batch=''; fi
  [[ -z "$batch" || "$batch" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] &&
    [[ -z "$deployed_ssh" || "$deployed_ssh" =~ ^sha256:[0-9a-f]{64}$ ]]
}

wait_for_active_attempts() {
  local deadline active
  local timeout=1200
  if $drain_only; then timeout=5700; fi
  [[ "$timeout" =~ ^[0-9]+$ ]] || { printf 'Invalid release drain timeout.\n' >&2; return 1; }
  deadline=$((SECONDS + timeout))
  while :; do
    active=$(docker exec -i --user git "$MOONHUB_COMPOSE_PROJECT_NAME-web-1" node --no-warnings - < deploy/active-attempts.cjs)
    [[ "$active" =~ ^[0-9]+$ ]] || { printf 'Invalid active attempt count.\n' >&2; return 1; }
    [ "$active" -eq 0 ] && return 0
    [ "$SECONDS" -lt "$deadline" ] || { printf 'Timed out waiting for active pipeline attempts.\n' >&2; return 1; }
    printf 'Waiting for %s active pipeline attempts before switching.\n' "$active"
    sleep 15
  done
}

if $drain_only; then
  release_checkout_lock
  wait_for_active_attempts
  printf 'MOONHUB_DRAIN_OK:%s\n' "$revision"
  exit 0
fi

pending=$MOONHUB_RUNNER_RELEASE_STATE/pending.json
if ! $runner_only && [ -f "$pending" ] && { [ -z "$runner_manifest" ] || [ "$(jq -er .revision "$pending")" != "$revision" ]; }; then
  if [ -f "$pending" ]; then
    printf 'Resume the pending runner release before changing the production checkout: %s\n' "$pending" >&2
    exit 1
  fi
fi
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND='ssh -F /dev/null -i /etc/moonhub/github_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/moonhub/github_known_hosts'
receipt=$(git rev-parse --git-path moonhub-verified-deployment)
web_rollback=$(git rev-parse --git-path moonhub-web-rollout)
checkout=$(git rev-parse HEAD)
if [ -f "$web_rollback" ] && { ! $web_blue_green || [ "$checkout" != "$revision" ]; }; then
  printf 'Resume the interrupted blue-green Web deployment at %s before changing production.\n' "$checkout" >&2
  exit 1
fi
if $release; then
  git fetch --no-tags origin "$revision"
  test "$(git rev-parse 'FETCH_HEAD^{commit}')" = "$revision"
  if $runner_only; then
    release_checkout_lock
    read_deployment_receipt || { printf 'Runner refresh requires a valid deployment receipt.\n' >&2; exit 1; }
    deployed_sha=$deployed
    deployed_batch=$batch
    [ "$(git rev-parse HEAD)" = "$deployed_sha" ] || { printf 'Runner refresh checkout differs from the last verified Web deployment.\n' >&2; exit 1; }
    if ! verify_deployment "$deployed_sha" "$deployed_ssh" ${deployed_batch:+"$deployed_batch"}; then
      printf 'Runner refresh requires the previously verified Web and SSH deployment to remain healthy.\n' >&2
      exit 1
    fi
    git merge-base --is-ancestor "$deployed_sha" "$revision" || { printf 'Refusing a non-fast-forward runner refresh update.\n' >&2; exit 1; }
  else
    git merge-base --is-ancestor HEAD "$revision" || { printf 'Refusing a non-fast-forward release update.\n' >&2; exit 1; }
    if $web_preflight; then
      # The installed wrapper may preflight from a checkout older than this helper.
      python3 - "$preflight_journal" "$checkout" <<'PY'
import os, sys
from pathlib import Path

path = Path(sys.argv[1])
temporary = path.with_suffix('.tmp')
with temporary.open('w') as receipt:
    receipt.write(sys.argv[2] + '\n')
    receipt.flush()
    os.fsync(receipt.fileno())
temporary.replace(path)
directory = os.open(path.parent, os.O_RDONLY)
try:
    os.fsync(directory)
finally:
    os.close(directory)
PY
      preflight_checkout=$checkout
    elif $web_blue_green && [ -f "$receipt" ] && read_deployment_receipt && [ "$deployed" != "$revision" ]; then
      restore_checkout=$deployed
    fi
    git switch --no-overwrite-ignore --detach "$revision"
    release_checkout_lock
  fi
else
  # SSM document versions 1 and 2 retain the former production push contract.
  branch=production
  if git ls-remote --exit-code origin refs/heads/production >/dev/null; then
    :
  else
    status=$?
    [ "$status" = 2 ] || exit "$status"
    branch=master
  fi
  git fetch --no-tags origin "refs/heads/$branch:refs/remotes/origin/$branch"
  if [ "$(git rev-parse "refs/remotes/origin/$branch")" != "$revision" ]; then
    printf 'MOONHUB_DEPLOY_SKIPPED:%s (%s has advanced)\n' "$revision" "$branch"
    exit 0
  fi
  git merge-base --is-ancestor HEAD "$revision" || { printf 'Refusing a non-fast-forward production update.\n' >&2; exit 1; }
  if git show-ref --verify --quiet "refs/heads/$branch"; then
    git switch "$branch"
  else
    git switch -c "$branch"
  fi
  git merge --ff-only "$revision"
  release_checkout_lock
fi

if $runner_only; then
  [ -n "$runner_manifest" ] || exit 2
  runner_source=$(mktemp -d /tmp/moonhub-runner-release.XXXXXX)
  git archive "$revision" deploy | tar -x -C "$runner_source"
  if [ -n "$deployed_batch" ]; then
    runner_env_file=$(mktemp /tmp/moonhub-runner-release-env.XXXXXX)
    printf 'RELEASE_IMAGE_SET=%s\n' "$deployed_batch" > "$runner_env_file"
    chmod 600 "$runner_env_file"
    set -a
    . "$runner_env_file"
    set +a
    rm -f -- "$runner_env_file"
    runner_env_file=''
  fi
  runner_script=$runner_source/deploy/production_runner_release.py
  runner_prepare() { python3 "$runner_script" prepare "$revision" "$runner_manifest" --rolling; }
  runner_apply() { python3 "$runner_script" apply "$revision" "$runner_manifest"; }
  runner_recover() { python3 "$runner_script" recover "$revision" "$runner_manifest"; }
  if ! runner_prepare; then exit 1; fi
  if ! runner_apply; then
    runner_recover || \
      printf 'Runner recovery requires attention: %s\n' "$pending" >&2
    exit 1
  fi
  if [ -f "$pending" ]; then
    printf 'Runner refresh remains pending after checkout verification: %s\n' "$pending" >&2
    exit 1
  fi
  printf 'MOONHUB_RUNNERS_OK:%s:%s\n' "$revision" "$runner_manifest"
  printf 'MOONHUB_RUNNER_REFRESH_OK:%s:%s\n' "$revision" "$runner_manifest"
  printf 'MOONHUB_DEPLOY_OK:%s\n' "$revision"
  exit 0
fi

prepare_deploy_runner_release() {
  if [ -n "$runner_manifest" ]; then
    export MOONHUB_RUNNER_RELEASE_PREPARED=1
    python3 deploy/production_runner_release.py prepare "$revision" "$runner_manifest"
  fi
}

if $web_preflight; then
  # Retry may find traffic on the journaled bridge or a completed cutover.
  # The deployment command rechecks and recovers under the host locks.
  if [ -f "$web_rollback" ] ||
    { [ -f "$receipt" ] && read_deployment_receipt && [ "$deployed" = "$revision" ] &&
      [ -n "$deployed_ssh" ] && verify_deployment "$revision" "$deployed_ssh" ${batch:+"$batch"}; }; then
    exit 0
  fi
  ./deploy/production.sh prepare-release "$@"
  ./deploy/production.sh check-upgrade-web "$@"
  exit 0
fi

# An approved rerun can finish publication without replacing healthy services.
if $release && [[ -f "$receipt" ]] && read_deployment_receipt && [[ "$deployed" == "$revision" ]]; then
  ssh_image=$deployed_ssh
  if { { $web_blue_green && [ -n "$ssh_image" ]; } || { ! $web_blue_green && [ -z "$ssh_image" ]; }; } &&
    verify_deployment "$revision" "$ssh_image" ${batch:+"$batch"}; then
    if [ -n "$runner_manifest" ]; then
      prepare_deploy_runner_release
      apply_runner_release ${batch:+"$batch"}
    fi
    if $web_blue_green; then
      if [ -f "$web_rollback" ]; then ./deploy/production.sh finalize-web; fi
      printf 'MOONHUB_WEB_BLUE_GREEN_OK:%s\n' "$revision"
    fi
    printf 'MOONHUB_DEPLOY_OK:%s\n' "$revision"
    exit 0
  fi
fi

# Prepare images before recording the runner journal or pausing provider claims.
if $web_blue_green && [ -f "$web_rollback" ]; then
  ./deploy/production.sh recover-web
fi
./deploy/production.sh prepare-release "$@"
export MOONHUB_PRODUCTION_IMAGES_PREPARED=1
ssh_image=''
if $web_blue_green; then
  ssh_container=$MOONHUB_COMPOSE_PROJECT_NAME-ssh-1
  ssh_image=$(docker inspect --format '{{.Image}}' "$ssh_container")
  [[ "$ssh_image" =~ ^sha256:[a-f0-9]{64}$ ]]
  [ "$(docker inspect --format '{{.State.Health.Status}}' "$ssh_container")" = healthy ]
  MOONHUB_WEB_DEFER_FINALIZE=1 ./deploy/production.sh upgrade-web "$@"
else
  wait_for_active_attempts
  prepare_deploy_runner_release
  ./deploy/production.sh upgrade "$@"
fi
if ! verify_deployment "$revision" "$ssh_image" "$@"; then
  printf 'Production health check failed after the upgrade.\n' >&2
  if $web_blue_green; then
    ./deploy/production.sh recover-web || printf 'Web rollout recovery needs attention: %s\n' "$web_rollback" >&2
  fi
  if [ -n "$runner_manifest" ]; then
    python3 deploy/production_runner_release.py recover "$revision" "$runner_manifest" || \
      printf 'Runner recovery requires attention: %s\n' "$pending" >&2
  fi
  exit 1
fi
if $release; then
  if $web_blue_green; then
    printf '%s %s %s\n' "$revision" "${1:--}" "$ssh_image" |
      python3 deploy/production-image-release.py durable-text --output "$receipt"
  else
    printf '%s %s\n' "$revision" "${1:-}" > "$receipt.tmp"
    mv -f -- "$receipt.tmp" "$receipt"
  fi
fi
if ! apply_runner_release "$@"; then exit 1; fi
if $web_blue_green; then
  if [ -f "$web_rollback" ]; then ./deploy/production.sh finalize-web; fi
  printf 'MOONHUB_WEB_BLUE_GREEN_OK:%s\n' "$revision"
fi
if $release; then
  python3 deploy/production-image-release.py prune-images \
    --keep "${MOONHUB_KEEP_RELEASE_IMAGES:-5}" >/dev/null 2>&1 || true
fi
printf 'MOONHUB_DEPLOY_OK:%s\n' "$revision"
