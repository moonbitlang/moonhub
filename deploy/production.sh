#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
WEB_ROLLBACK=$(git rev-parse --git-path moonhub-web-rollout)
WEB_PREFLIGHT_CHECKOUT=$(git rev-parse --git-path moonhub-web-preflight-checkout)
SETTINGS=${MOONHUB_PRODUCTION_ENV_FILE:-$ROOT/deploy/production.env}
[ -f "$SETTINGS" ] || { printf 'Missing production settings: %s\n' "$SETTINGS" >&2; exit 1; }
set -a
# shellcheck disable=SC1090
. "$SETTINGS"
set +a
: "${MOONHUB_COMPOSE_PROJECT_NAME:?}" "${MOONHUB_AWS_REGION:?}"
PROJECT=$MOONHUB_COMPOSE_PROJECT_NAME
[[ "$PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || exit 1
IMAGE_SET=''
case "${1:-help}" in
  pull-release|prepare-release|upgrade|upgrade-web|check-upgrade-web|status)
    [ "$#" -le 2 ] || exit 2
    if [ "$#" = 2 ]; then
      [[ "$2" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || { printf 'Invalid release image set.\n' >&2; exit 2; }
      IMAGE_SET=$2
    fi
    ;;
esac
SERVICE=moonhub-runner-controller.service
STATE=${MOONHUB_CONTROLLER_STATE_DIR:-/var/lib/moonhub-runner/controller}
TOKEN=${MOONHUB_REGISTRATION_TOKEN_FILE:-/etc/moonhub-runner/registration-token}
AWS=${MOONHUB_AWS_CLI:-/usr/local/bin/aws}
BUILDER=${MOONHUB_BUILD_CONTAINER:-$PROJECT-buildkit}
CACHE=${MOONHUB_BUILD_CACHE:-$PROJECT-buildkit-cache}
BUILDER_LABEL=${MOONHUB_BUILD_OWNER:-$PROJECT}
CONTROLLER_STAGE=''
IMAGE_AUTH_DIR=''
IMAGE_RECEIPT_STAGE=''
PROVIDER_STATE_FILE=''
RESTORE_PROVIDER=0
BUILDX=''
BUILD_STARTED=0
RESTART_CONTROLLER=0
cleanup() {
  local result=$?
  if [ "$BUILD_STARTED" = 1 ]; then docker stop "$BUILDER" >/dev/null 2>&1 || true; fi
  if [ -n "$BUILDX" ]; then docker buildx rm "$BUILDX" >/dev/null 2>&1 || true; fi
  if [ -n "$CONTROLLER_STAGE" ]; then rm -rf -- "$CONTROLLER_STAGE"; fi
  if [ -n "$IMAGE_AUTH_DIR" ]; then rm -rf -- "$IMAGE_AUTH_DIR"; fi
  if [ -n "$IMAGE_RECEIPT_STAGE" ]; then rm -f -- "$IMAGE_RECEIPT_STAGE"; fi
  if [ -n "${MOONHUB_SWITCH_MARKER:-}" ] && [ -f "$MOONHUB_SWITCH_MARKER" ]; then
    printf 'Web switch incomplete. Leave claims paused and controllers stopped. Recovery journal: %s\n' "$PROVIDER_STATE_FILE" >&2
    return 1
  fi
  if [ "$RESTORE_PROVIDER" = 1 ] && ! restore_provider; then
    printf 'Provider pause state could not be restored; recovery journal: %s\n' "$PROVIDER_STATE_FILE" >&2
    result=1
  fi
  if [ "$RESTART_CONTROLLER" = 1 ]; then systemctl start "$SERVICE" || result=1; fi
  return "$result"
}
LOCK=${MOONHUB_PRODUCTION_LOCK_DIR:-/run/lock/$PROJECT-production.lock}
# Preserve the lock inode so all processes arbitrate on the same file. The
# kernel releases the lock even when a timed-out operation cannot run traps.
exec 8>>"$LOCK"
flock -n 8 || { printf 'Another production operation is running: %s\n' "$LOCK" >&2; exit 1; }
REVISION=$(git rev-parse HEAD)
RELEASE=${REVISION:0:12}
IMAGE_TAG=$RELEASE${IMAGE_SET:+-ci-$IMAGE_SET}
WEB_IMAGE=moonhub:$IMAGE_TAG
CONTROLLER_IMAGE=moonhub-controller:$IMAGE_TAG
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
clean_checkout() {
  [ -z "$(git status --porcelain --untracked-files=normal)" ] || { printf 'Refusing dirty source checkout.\n' >&2; return 1; }
}
matching_images() {
  local image fingerprint
  local -a images=("$WEB_IMAGE" "$CONTROLLER_IMAGE")
  python3 "$ROOT/deploy/production-image-release.py" sources --revision "$REVISION" \
    --images "$(printf '%s\n' "${images[@]}" | jq -Rsc 'split("\n")[:-1]')" >/dev/null || return 1
  # CI batches carry their own recorded build arguments.
  [ -z "$IMAGE_SET" ] || return 0
  fingerprint=$(python3 "$ROOT/deploy/production-image-release.py" fingerprint)
  for image in "${images[@]}"; do
    [ "$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image" 2>/dev/null)" = "$REVISION" ] || return 1
    [ "$(docker image inspect -f '{{index .Config.Labels "io.moonhub.build.arguments"}}' "$image" 2>/dev/null)" = "$fingerprint" ] || return 1
  done
}
build() {
  clean_checkout
  if matching_images; then printf 'Matching committed images already exist: %s\n' "$REVISION"; return; fi
  local platform
  platform=$(docker info --format '{{.OSType}}/{{.Architecture}}')
  case "$platform" in linux/x86_64|linux/amd64) ;; *) printf 'Production ASG build currently requires x86_64 Linux.\n' >&2; return 1 ;; esac
  [ "$(df -Pk "$ROOT" | awk 'NR == 2 {print $4}')" -ge 12582912 ] || { printf 'Need 12 GiB free build/backup headroom.\n' >&2; return 1; }
  if docker inspect "$BUILDER" >/dev/null 2>&1; then
    docker inspect "$BUILDER" | jq -e --arg owner "$BUILDER_LABEL" '
      .[0] | .Config.Labels["io.moonhub.builder"] == $owner and
      (.HostConfig | .NanoCpus == 2000000000 and .Memory == 4294967296 and
      .MemorySwap == 4294967296 and .PidsLimit == 512 and
      ((.PortBindings // {}) | length == 0) and
      ([.Binds[]? | select(contains("docker.sock"))] | length == 0)) and
      all(.Mounts[]; (.Destination == "/var/lib/buildkit" and .Type == "volume") or (.Destination == "/etc/buildkit/buildkitd.toml" and .Type == "bind" and .RW == false))' >/dev/null || { printf 'Existing builder ownership/limits do not match.\n' >&2; return 1; }
    docker start "$BUILDER" >/dev/null
  else
    docker run -d --name "$BUILDER" --label "io.moonhub.builder=$BUILDER_LABEL" \
      --privileged --cpus 2 --memory 4g --memory-swap 4g --pids-limit 512 \
      --log-opt max-size=10m --log-opt max-file=3 \
      --mount "type=volume,src=$CACHE,dst=/var/lib/buildkit" \
      --mount "type=bind,src=$ROOT/deploy/buildkitd.toml,dst=/etc/buildkit/buildkitd.toml,readonly" \
      "${MOONHUB_BUILDKIT_IMAGE:-moby/buildkit:buildx-stable-1}" --config /etc/buildkit/buildkitd.toml >/dev/null
  fi
  BUILD_STARTED=1
  BUILDX=$PROJECT-production-$$
  docker buildx create --name "$BUILDX" --driver remote "docker-container://$BUILDER" >/dev/null
  docker buildx inspect "$BUILDX" --bootstrap >/dev/null
  bash "$ROOT/deploy/build-production-images.sh" "$BUILDX"
  matching_images
  docker stop "$BUILDER" >/dev/null
  BUILD_STARTED=0
}
publish() {
  matching_images
  printf 'Verified production images for %s\n' "$REVISION"
}
release_auth() {
  [ -z "$IMAGE_AUTH_DIR" ] || return 0
  IMAGE_AUTH_DIR=$(mktemp -d /tmp/moonhub-release-auth.XXXXXX)
  "$AWS" ecr get-login-password --region "$MOONHUB_AWS_REGION" | \
    docker --config "$IMAGE_AUTH_DIR" login --username AWS --password-stdin "$1"
}
pull_release() {
  local prefix=${MOONHUB_RELEASE_ECR_PREFIX:?Set the release ECR prefix in production.env}
  [[ "$prefix" =~ ^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/moonhub-release$ ]] || {
    printf 'Invalid release ECR prefix.\n' >&2; return 1;
  }
  clean_checkout
  local registry=${prefix%%/*} repository_prefix=${prefix#*/}
  local receipt_dir=$STATE/release-images receipt tag=$REVISION-$IMAGE_SET
  receipt=$receipt_dir/$tag.json
  install -d -m 700 "$receipt_dir"
  IMAGE_RECEIPT_STAGE=$(mktemp "$receipt_dir/.release.XXXXXX")
  if [ -f "$receipt" ]; then
    jq -e --arg prefix "$prefix" --arg tag "$tag" 'select(.prefix == $prefix and .tag == $tag)' \
      "$receipt" > "$IMAGE_RECEIPT_STAGE"
  else
    jq -n --arg prefix "$prefix" --arg tag "$tag" '{prefix:$prefix,tag:$tag,digests:{}}' > "$IMAGE_RECEIPT_STAGE"
  fi
  local name digest reference repository remote_tag i
  local -a names=(web controller) local_images=("$WEB_IMAGE" "$CONTROLLER_IMAGE")
  local -a references=()
  for i in "${!names[@]}"; do
    name=${names[i]}; repository=$repository_prefix/$name; remote_tag=$tag
    digest=$(jq -r --arg name "$name" '.digests[$name] // empty' "$IMAGE_RECEIPT_STAGE")
    [ ! -f "$receipt" ] || [ -n "$digest" ] || return 1
    if [ -z "$digest" ]; then
      digest=$("$AWS" ecr describe-images --no-paginate --region "$MOONHUB_AWS_REGION" \
        --registry-id "${registry%%.*}" --repository-name "$repository" --image-ids "imageTag=$remote_tag" \
        --query 'imageDetails[0].imageDigest' --output text)
    fi
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { printf 'Invalid %s release digest.\n' "$remote_tag" >&2; return 1; }
    reference=$prefix/$name@$digest
    if ! docker image inspect "$reference" >/dev/null 2>&1; then
      release_auth "$registry"
      docker --config "$IMAGE_AUTH_DIR" pull --platform linux/amd64 "$reference"
    fi
    references+=("$reference")
    local updated_receipt
    updated_receipt=$(jq --arg name "$name" --arg digest "$digest" '.digests[$name]=$digest' "$IMAGE_RECEIPT_STAGE")
    printf '%s\n' "$updated_receipt" > "$IMAGE_RECEIPT_STAGE"
  done
  python3 "$ROOT/deploy/production-image-release.py" sources --revision "$REVISION" \
    --images "$(printf '%s\n' "${references[@]}" | jq -Rsc 'split("\n")[:-1]')" >/dev/null
  for i in "${!references[@]}"; do
    docker tag "${references[i]}" "${local_images[i]}"
    printf 'Prepared %s from %s\n' "${local_images[i]}" "${references[i]}"
  done
  python3 "$ROOT/deploy/production-image-release.py" durable --output "$receipt" < "$IMAGE_RECEIPT_STAGE"
  rm -f "$IMAGE_RECEIPT_STAGE"
  IMAGE_RECEIPT_STAGE=''
}
web_deploy() {
  local settings
  settings=$(mktemp /tmp/moonhub-web-settings.XXXXXX)
  # production.env is operator-owned shell configuration, never a build input.
  cat "$SETTINGS" > "$settings"
  printf '\nMOONHUB_IMAGE=%q\nMOONHUB_BUILD_IMAGES=0\nMOONHUB_PULL=0\n' "$WEB_IMAGE" >> "$settings"
  local result=0
  MOONHUB_DEPLOY_ENV_FILE=$settings "$ROOT/deploy/deploy.sh" "$@" || result=$?
  rm -f -- "$settings"
  return "$result"
}
prepare_controller() {
  [ -z "$CONTROLLER_STAGE" ] || return 0
  : "${MOONHUB_SERVER:?}" "${MOONHUB_ASG:?}" "${MOONHUB_LAUNCH_TEMPLATE:?}" "${MOONHUB_INSTANCE_TYPES:?}" "${MOONHUB_PARAMETER_PREFIX:?}"
  matching_images
  CONTROLLER_STAGE=$(mktemp -d /tmp/moonhub-production-controller.XXXXXX)
  local container result=0
  container=$(docker create --entrypoint /bin/true "$CONTROLLER_IMAGE")
  docker cp "$container:/usr/local/bin/moonhub-runner" "$CONTROLLER_STAGE/moonhub-runner" || result=$?
  docker rm "$container" >/dev/null
  [ "$result" = 0 ] || return "$result"
  export MOONHUB_CONTROLLER_STATE_DIR=$STATE MOONHUB_REGISTRATION_TOKEN_FILE=$TOKEN
  python3 "$ROOT/deploy/controller-unit.py" > "$CONTROLLER_STAGE/controller.service"
}
controller_unchanged() {
  [ -f "$STATE/registered.json" ] &&
    [ -f /etc/systemd/system/$SERVICE ] &&
    [ -f /usr/local/bin/moonhub-runner ] &&
    cmp -s "$CONTROLLER_STAGE/moonhub-runner" /usr/local/bin/moonhub-runner &&
    python3 "$ROOT/deploy/controller-unit.py" --matches /etc/systemd/system/$SERVICE
}
stop_controller() {
  local state
  state=$(systemctl show "$SERVICE" -p ActiveState --value)
  # A controller waiting for RestartSec is activating, not active. Stopping it
  # cancels that retry, so failed upgrades must restart it as well.
  case "$state" in active|activating|reloading) RESTART_CONTROLLER=1 ;; esac
  systemctl stop "$SERVICE"
}
restore_provider() {
  if [ -s "$PROVIDER_STATE_FILE" ]; then
    local states
    states=$(cat "$PROVIDER_STATE_FILE")
    if [ "${1:-}" = handoff ] && [ "${MOONHUB_RUNNER_RELEASE_PREPARED:-}" = 1 ] && [ -f "$MOONHUB_RUNNER_RELEASE_STATE/pending.json" ]; then
      states=$(jq --slurpfile journal "$MOONHUB_RUNNER_RELEASE_STATE/pending.json" \
        '.providers |= map(select(.id as $id | all($journal[0].before[]; .id != $id)))' <<< "$states") || return 1
    fi
    docker exec -i --user git "$PROJECT-web-1" node --no-warnings - restore "$states" < "$ROOT/deploy/production-provider-state.cjs" || return 1
  fi
  RESTORE_PROVIDER=0
}
asgs_empty() {
  local groups=("$MOONHUB_ASG")
  if [ -n "${MOONHUB_SPOT_ASG:-}" ]; then groups+=("$MOONHUB_SPOT_ASG"); fi
  "$AWS" autoscaling describe-auto-scaling-groups --region "$MOONHUB_AWS_REGION" \
    --auto-scaling-group-names "${groups[@]}" --output json --no-cli-pager | \
    jq -e --argjson count "${#groups[@]}" '.AutoScalingGroups | length == $count and all(.[]; .DesiredCapacity == 0 and (.Instances | length == 0))' >/dev/null
}
install_controller() {
  : "${MOONHUB_SERVER:?}" "${MOONHUB_ASG:?}" "${MOONHUB_LAUNCH_TEMPLATE:?}" "${MOONHUB_INSTANCE_TYPES:?}" "${MOONHUB_PARAMETER_PREFIX:?}"
  [ "${MOONHUB_PROVIDER_SCOPE:-all}" = all ] || { printf 'Production provider must authorize all repositories.\n' >&2; return 1; }
  [ -z "${MOONHUB_PROVIDER_REPOSITORIES:-}" ] || { printf 'All-repository scope cannot include selected repositories.\n' >&2; return 1; }
  prepare_controller
  install -d -m 700 "$(dirname "$TOKEN")" "$STATE"
  if [ ! -f "$STATE/registered.json" ]; then
    if [ ! -f "$TOKEN" ]; then openssl rand -hex 32 > "$TOKEN"; chmod 600 "$TOKEN"; fi
    docker exec -i --user git "$PROJECT-web-1" sh -eu -c '
      umask 077; token=$(mktemp); trap '\''rm -f "$token"'\'' EXIT; cat > "$token"
      moonhub pipeline-provider-ensure --preserve-existing --name "$1" --token-file "$token" --labels "$2" --scope all --admin "$3"
    ' register "${MOONHUB_PROVIDER_NAME:-linux-vm-asg}" "${MOONHUB_PROVIDER_LABELS:-self-hosted,linux,moonhub-build,x64,ubuntu-24.04,ubuntu-latest}" "${MOONHUB_ROOT_USER:-root}" < "$TOKEN"
  fi
  install -m 755 "$CONTROLLER_STAGE/moonhub-runner" /usr/local/bin/moonhub-runner.new
  mv /usr/local/bin/moonhub-runner.new /usr/local/bin/moonhub-runner
  install -m 644 "$CONTROLLER_STAGE/controller.service" /etc/systemd/system/$SERVICE.new
  mv /etc/systemd/system/$SERVICE.new /etc/systemd/system/$SERVICE
  systemctl daemon-reload
  systemctl enable "$SERVICE"
  systemctl restart "$SERVICE"
  systemctl show "$SERVICE" -p ActiveState -p SubState
}
require_no_web_rollout() {
  if [ -f "$WEB_ROLLBACK" ] || [ -f "$WEB_PREFLIGHT_CHECKOUT" ]; then
    printf 'Recover the interrupted blue-green Web deployment before changing production.\n' >&2
    return 1
  fi
}
upgrade() {
  clean_checkout
  require_no_web_rollout
  if [ "${MOONHUB_PRODUCTION_IMAGES_PREPARED:-}" = 1 ]; then
    matching_images || { printf 'Prepared production images are missing or invalid.\n' >&2; return 1; }
  elif [ -n "$IMAGE_SET" ]; then
    pull_release
  else
    build
  fi
  prepare_controller
  web_deploy check-upgrade
  local backup unchanged=0
  local drain_timeout=${MOONHUB_PRODUCTION_DRAIN_TIMEOUT:-600}
  [[ "$drain_timeout" =~ ^[0-9]+$ ]] && [ "$drain_timeout" -le 3600 ] || { printf 'Drain timeout must be 0 through 3600 seconds.\n' >&2; return 1; }
  if controller_unchanged; then unchanged=1; fi
  local backup_root=${MOONHUB_BACKUP_DIR:-$ROOT/backups}
  mkdir -m 700 -p "$backup_root"
  backup=$(mktemp -d "$backup_root/controller-$(date -u +%Y%m%d-%H%M%S)-$RELEASE.XXXXXX")
  PROVIDER_STATE_FILE=$backup/provider-state.json
  if [ "$unchanged" = 1 ]; then stop_controller; fi
  RESTORE_PROVIDER=1
  docker exec -i --user git "$PROJECT-web-1" node --no-warnings - pause-all < "$ROOT/deploy/production-provider-state.cjs" > "$PROVIDER_STATE_FILE"
  printf 'All provider claims paused for production switch.\n'
  local readiness=()
  if [ "$unchanged" = 1 ]; then
    readiness+=(--allow-idle-workers)
    printf 'Waiting for paused workers to finish task cleanup.\n'
  else
    readiness+=("${MOONHUB_PROVIDER_NAME:-linux-vm-asg}")
    printf 'Controller changed; waiting for paused ASG workers and both ASGs to drain.\n'
  fi
  local deadline=$((SECONDS + drain_timeout))
  while ! {
    docker exec -i --user git "$PROJECT-web-1" node --no-warnings - "${readiness[@]}" < "$ROOT/deploy/production-readiness.cjs" > /dev/null 2> "$backup/readiness.log" &&
      { [ "$unchanged" = 1 ] || asgs_empty; }
  }; do
    [ "$SECONDS" -lt "$deadline" ] || {
      cat "$backup/readiness.log" >&2
      printf 'Timed out waiting for worker cleanup/ASG drain; Web remains unchanged.\n' >&2; return 1;
    }
    sleep 5
  done
  if systemctl cat "$SERVICE" >/dev/null 2>&1; then
    if [ "$unchanged" = 0 ]; then stop_controller; fi
    cp /etc/systemd/system/$SERVICE "$backup/"
  fi
  if [ -d "$STATE" ]; then cp -a "$STATE" "$backup/state"; fi
  if [ -f /usr/local/bin/moonhub-runner ]; then cp /usr/local/bin/moonhub-runner "$backup/"; fi
  cp "$SETTINGS" "$backup/production.env"
  docker exec -i --user git "$PROJECT-web-1" node --no-warnings - "${readiness[@]}" < "$ROOT/deploy/production-readiness.cjs"
  if [ "$unchanged" = 0 ]; then
    asgs_empty || { printf 'Drain both ASGs to zero before production switch.\n' >&2; return 1; }
  fi
  export MOONHUB_SWITCH_MARKER=$backup/web-switch-pending
  web_deploy upgrade
  if [ "$unchanged" = 0 ]; then install_controller; fi
  if [ "$unchanged" = 1 ]; then
    if [ "${MOONHUB_RUNNER_RELEASE_PREPARED:-}" = 1 ]; then
      systemctl start "$SERVICE"
      restore_provider handoff
    else
      restore_provider
      systemctl start "$SERVICE"
    fi
  else
    restore_provider handoff
  fi
  RESTART_CONTROLLER=0
  printf 'Production checkout %s; Linux VM controller backup %s\n' "$REVISION" "$backup"
}
upgrade_web() {
  clean_checkout
  if [ "$1" = upgrade-web ] && [ -f "$WEB_PREFLIGHT_CHECKOUT" ]; then
    printf 'Recover the interrupted blue-green Web preflight before deployment.\n' >&2; return 1;
  fi
  matching_images
  prepare_controller
  controller_unchanged && systemctl is-active --quiet "$SERVICE" || {
    printf 'Use the drained upgrade when the installed controller needs replacement.\n' >&2; return 1;
  }
  web_deploy "$1"
}

prepare_release() {
  clean_checkout
  if [ -n "$IMAGE_SET" ]; then
    pull_release
  else
    build
    publish
  fi
}
case "${1:-help}" in
  checkout)
    [ "$#" = 2 ] || exit 2
    clean_checkout
    require_no_web_rollout
    git check-ref-format --branch "$2" >/dev/null
    origin=$(git remote get-url origin)
    if [[ "$origin" = /* ]] && [ -d "$origin" ]; then
      git -c "safe.directory=$origin" fetch --no-tags origin "refs/heads/$2:refs/remotes/origin/$2"
    else
      git fetch --no-tags origin "refs/heads/$2:refs/remotes/origin/$2"
    fi
    git switch "$2"
    git merge --ff-only "refs/remotes/origin/$2"
    git rev-parse HEAD
    ;;
  build) build ;;
  publish) publish ;;
  pull-release) [ -n "$IMAGE_SET" ] || exit 2; pull_release ;;
  prepare-release) prepare_release ;;
  controller) require_no_web_rollout; install_controller ;;
  upgrade) upgrade ;;
  upgrade-web|check-upgrade-web) upgrade_web "$1" ;;
  check-web-route|recover-web|finalize-web) web_deploy "$1" ;;
  status)
    web_deploy status || exit 1
    systemctl show "$SERVICE" -p ActiveState -p SubState
    ;;
  *) printf 'Usage: deploy/production.sh checkout BRANCH | build | publish | pull-release IMAGE_SET | controller | upgrade [IMAGE_SET] | upgrade-web [IMAGE_SET] | status [IMAGE_SET]\n';;
esac
