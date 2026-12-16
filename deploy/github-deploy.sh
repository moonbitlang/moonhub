#!/usr/bin/env bash
# Installed root-owned on moonhub-web; invoked only by the scoped SSM document.
set -Eeuo pipefail
umask 077
release=false
drain_only=false
runner_manifest=''
if [[ ${1:-} == --release ]]; then
  release=true
  shift
fi
if $release && [[ ${1:-} == --drain-only ]]; then
  drain_only=true
  shift
fi
if $release && [[ ${1:-} == --runner-manifest ]]; then
  [[ -z ${2:-} || ${2:-} =~ ^[0-9a-f]{64}$ ]] || { printf 'Invalid runner manifest checksum.\n' >&2; exit 2; }
  runner_manifest=$2
  shift 2
fi
$drain_only && [ -n "$runner_manifest" ] && { printf 'A drain-only command cannot carry a runner manifest.\n' >&2; exit 2; }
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
trap 'result=$?; tail -c 16000 "$log" >&3; printf "\nDeployment log: %s\n" "$log" >&3; exit "$result"' EXIT
exec >"$log" 2>&1
cd /srv/moonhub/source
[ -z "$(git status --porcelain --untracked-files=normal)" ] || { printf 'Refusing dirty source checkout.\n' >&2; exit 1; }
[ "$(git remote get-url origin)" = git@github.com:moonbitlang/moonhub.git ] || { printf 'Unexpected production origin.\n' >&2; exit 1; }
set -a
. deploy/production.env
set +a
export MOONHUB_RUNNER_RELEASE_STATE=${MOONHUB_RUNNER_RELEASE_STATE:-/var/lib/moonhub-runner/releases}
if $release; then
  if [ -n "$runner_manifest" ]; then
    export MOONHUB_SKIP_DIND_UPDATE=0
    export MOONHUB_RUNNER_RELEASE_PREPARED=1
  else
    export MOONHUB_SKIP_DIND_UPDATE=1
  fi
fi
apply_runner_release() {
  if [ -n "$runner_manifest" ]; then
    python3 deploy/production_runner_release.py apply "$revision" "$runner_manifest" || return 1
    if [ -f "$pending" ]; then
      printf 'Runner release remains pending after checkout verification: %s\n' "$pending" >&2
      return 1
    fi
    if ! verify_deployment "$@"; then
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
  [ -n "${MOONHUB_DIND_ENVIRONMENTS_FILE:-}" ] && [ -f "$MOONHUB_DIND_ENVIRONMENTS_FILE" ] || {
    printf 'Set the private DinD release image policy before approving a release.\n' >&2
    exit 1
  }
fi

verify_deployment() {
  local expected_image container service
  ./deploy/production.sh status "$@" || return 1
  if [ "$#" = 1 ]; then
    expected_image=$(docker image inspect --format '{{.Id}}' "moonhub:${revision:0:12}-ci-$1") || return 1
  fi
  for service in web ssh; do
    container=$MOONHUB_COMPOSE_PROJECT_NAME-$service-1
    [ "$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$container")" = "$revision" ] || return 1
    if [ "$#" = 1 ]; then
      [ "$(docker inspect --format '{{.Image}}' "$container")" = "$expected_image" ] || return 1
    fi
    [ "$(docker inspect --format '{{.State.Health.Status}}' "$container")" = healthy ] || return 1
  done
  [ "$(systemctl is-active moonhub-runner-controller.service)" = active ] || return 1
  curl --fail --silent --show-error --output /dev/null "${MOONHUB_SERVER:?}/-/login"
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
  wait_for_active_attempts
  printf 'MOONHUB_DRAIN_OK:%s\n' "$revision"
  exit 0
fi

pending=$MOONHUB_RUNNER_RELEASE_STATE/pending.json
if [ -f "$pending" ] && { [ -z "$runner_manifest" ] || [ "$(jq -er .revision "$pending")" != "$revision" ]; }; then
  ./deploy/production.sh recover-dind
  if [ -f "$pending" ]; then
    printf 'Resume the pending runner release before changing the production checkout: %s\n' "$pending" >&2
    exit 1
  fi
fi
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND='ssh -F /dev/null -i /etc/moonhub/github_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/moonhub/github_known_hosts'
if $release; then
  git fetch --no-tags origin "$revision"
  test "$(git rev-parse 'FETCH_HEAD^{commit}')" = "$revision"
  git merge-base --is-ancestor HEAD "$revision" || { printf 'Refusing a non-fast-forward release update.\n' >&2; exit 1; }
  git switch --no-overwrite-ignore --detach "$revision"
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
fi

# Recover an interrupted DinD transaction before preparing runner or Web state.
./deploy/production.sh recover-dind

# An approved rerun can finish publication without replacing healthy services.
receipt=$(git rev-parse --git-path moonhub-verified-deployment)
if $release && [[ -f "$receipt" ]] && read -r deployed batch < "$receipt" && [[ "$deployed" == "$revision" ]]; then
  deployed_images=()
  if [[ -n "$batch" ]]; then
    [[ "$batch" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || exit 1
    deployed_images=("$batch")
  fi
  # Bash 3 treats an empty array as unset under nounset.
  if verify_deployment ${deployed_images[@]+"${deployed_images[@]}"}; then
    if [ -n "$runner_manifest" ]; then
      export MOONHUB_RUNNER_RELEASE_PREPARED=1
      dind_manifest=$(./deploy/production.sh runner-release-manifest ${deployed_images[@]+"${deployed_images[@]}"})
      python3 deploy/production_runner_release.py prepare "$revision" "$runner_manifest" --dind-manifest "$dind_manifest"
      apply_runner_release ${deployed_images[@]+"${deployed_images[@]}"}
    fi
    printf 'MOONHUB_DEPLOY_OK:%s\n' "$revision"
    exit 0
  fi
fi
prepare_deploy_runner_release() {
  if [ -n "$runner_manifest" ]; then
    export MOONHUB_RUNNER_RELEASE_PREPARED=1
    dind_manifest=$(./deploy/production.sh runner-release-manifest "$@")
    python3 deploy/production_runner_release.py prepare "$revision" "$runner_manifest" --dind-manifest "$dind_manifest"
  fi
}

# Prepare images before recording the runner journal or pausing provider claims.
./deploy/production.sh prepare-release "$@"
export MOONHUB_PRODUCTION_IMAGES_PREPARED=1
wait_for_active_attempts
prepare_deploy_runner_release "$@"
./deploy/production.sh upgrade "$@"
if ! verify_deployment "$@"; then
  printf 'Production health check failed after the upgrade.\n' >&2
  if [ -n "$runner_manifest" ]; then
    python3 deploy/production_runner_release.py recover "$revision" "$runner_manifest" || \
      printf 'Runner recovery requires attention: %s\n' "$pending" >&2
  fi
  exit 1
fi
if $release; then
  printf '%s %s\n' "$revision" "${1:-}" > "$receipt.tmp"
  mv -f -- "$receipt.tmp" "$receipt"
fi
if ! apply_runner_release "$@"; then exit 1; fi
printf 'MOONHUB_DEPLOY_OK:%s\n' "$revision"
