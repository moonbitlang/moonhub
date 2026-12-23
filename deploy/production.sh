#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
SETTINGS=${MOONHUB_PRODUCTION_ENV_FILE:-$ROOT/deploy/production.env}
[ -f "$SETTINGS" ] || { printf 'Missing production settings: %s\n' "$SETTINGS" >&2; exit 1; }
set -a
# shellcheck disable=SC1090
. "$SETTINGS"
set +a
: "${MOONHUB_COMPOSE_PROJECT_NAME:?}" "${MOONHUB_AWS_REGION:?}" "${MOONHUB_ECR_REPOSITORY:?}"
PROJECT=$MOONHUB_COMPOSE_PROJECT_NAME
[[ "$PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || exit 1
REVISION=$(git rev-parse HEAD)
RELEASE=${REVISION:0:12}
IMAGE_SET=''
case "${1:-help}" in
  pull-release|prepare-release|runner-release-manifest|upgrade|status)
    [ "$#" -le 2 ] || exit 2
    if [ "$#" = 2 ]; then
      [[ "$2" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || { printf 'Invalid release image set.\n' >&2; exit 2; }
      IMAGE_SET=$2
    fi
    ;;
esac
IMAGE_TAG=$RELEASE${IMAGE_SET:+-ci-$IMAGE_SET}
WEB_IMAGE=moonhub:$IMAGE_TAG
CONTROLLER_IMAGE=moonhub-controller:$IMAGE_TAG
LOCAL_RUNNER_IMAGE=moonhub-runner:$IMAGE_TAG
TASK_IMAGE=$MOONHUB_ECR_REPOSITORY:$RELEASE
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
DIND_PREFLIGHT=''
DIND_MANIFEST=''
cleanup() {
  local result=$?
  if [ "$BUILD_STARTED" = 1 ]; then docker stop "$BUILDER" >/dev/null 2>&1 || true; fi
  if [ -n "$BUILDX" ]; then docker buildx rm "$BUILDX" >/dev/null 2>&1 || true; fi
  if [ -n "$DIND_PREFLIGHT" ]; then rm -f -- "$DIND_PREFLIGHT"; fi
  if [ -n "$CONTROLLER_STAGE" ]; then rm -rf -- "$CONTROLLER_STAGE"; fi
  if [ -n "$IMAGE_AUTH_DIR" ]; then rm -rf -- "$IMAGE_AUTH_DIR"; fi
  if [ -n "$IMAGE_RECEIPT_STAGE" ]; then rm -f -- "$IMAGE_RECEIPT_STAGE"; fi
  if [ -n "${MOONHUB_SWITCH_MARKER:-}" ] && [ -f "$MOONHUB_SWITCH_MARKER" ]; then
    printf 'Web switch incomplete. Leave claims paused and controllers stopped. Recovery journal: %s\n' "$PROVIDER_STATE_FILE" >&2
    return 1
  fi
  if [ "$DIND_KEEP_PAUSED" = 1 ] && [ -n "$DIND_BACKUP" ] && [ -f "$DIND_STATE/pending-release.json" ]; then
    recover_dind || result=1
  fi
  if [ "$RESTORE_PROVIDER" = 1 ] && ! restore_provider; then
    printf 'Provider pause state could not be restored; recovery journal: %s\n' "$PROVIDER_STATE_FILE" >&2
    result=1
  fi
  if [ "$DIND_KEEP_PAUSED" = 1 ]; then
    dind_state pause "$DIND_PROVIDER_ID" || printf 'Could not confirm Docker provider pause.\n' >&2
    printf 'Incomplete Docker controller switch; recovery backup: %s\n' "$DIND_BACKUP" >&2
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
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
clean_checkout() {
  [ -z "$(git status --porcelain --untracked-files=normal)" ] || { printf 'Refusing dirty source checkout.\n' >&2; return 1; }
}
matching_images() {
  if [ -n "$IMAGE_SET" ]; then
    local images
    if [ "$DIND_UPDATE" = 1 ]; then
      images=$(jq -nc --arg w "$WEB_IMAGE" --arg r "$LOCAL_RUNNER_IMAGE" --arg c "$CONTROLLER_IMAGE" '[$w,$c,$r]')
    else
      images=$(jq -nc --arg w "$WEB_IMAGE" '[$w]')
    fi
    local -a runner_requirement=()
    if [ "$DIND_UPDATE" = 1 ]; then runner_requirement+=(--runner-image "$LOCAL_RUNNER_IMAGE"); fi
    python3 "$ROOT/deploy/production-dind-release.py" sources --revision "$REVISION" \
      ${runner_requirement[@]+"${runner_requirement[@]}"} \
      --images "$images" >/dev/null
    return
  fi
  local image fingerprint
  fingerprint=$(python3 "$ROOT/deploy/production-dind-release.py" fingerprint)
  local -a images=("$WEB_IMAGE")
  local -a runner_image=()
  if [ "$DIND_UPDATE" = 1 ]; then
    images=("$WEB_IMAGE" "$CONTROLLER_IMAGE" "$LOCAL_RUNNER_IMAGE")
    runner_image=(--runner-image "$LOCAL_RUNNER_IMAGE")
  fi
  python3 "$ROOT/deploy/production-dind-release.py" sources --revision "$REVISION" \
    ${runner_image[@]+"${runner_image[@]}"} \
    --images "$(printf '%s\n' "${images[@]}" | jq -Rsc 'split("\n")[:-1]')" >/dev/null
  for image in "${images[@]}"; do
    [ "$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image" 2>/dev/null)" = "$REVISION" ] || return 1
    [ "$(docker image inspect -f '{{index .Config.Labels "io.moonhub.build.arguments"}}' "$image" 2>/dev/null)" = "$fingerprint" ] || return 1
  done
  if [ -n "$DIND_PREFLIGHT" ]; then
    python3 "$ROOT/deploy/production-dind-release.py" cache --revision "$REVISION" --preflight "$DIND_PREFLIGHT" || return 1
  fi
}
build() {
  clean_checkout
  preflight_dind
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
  MOONHUB_DIND_PREFLIGHT="$DIND_PREFLIGHT" MOONHUB_BUILD_RUNNER_IMAGE="$DIND_UPDATE" \
    bash "$ROOT/deploy/build-production-images.sh" "$BUILDX"
  matching_images
  docker stop "$BUILDER" >/dev/null
  BUILD_STARTED=0
}
publish() {
  preflight_dind
  matching_images
  if [ "$DIND_UPDATE" = 1 ]; then
    local registry=${MOONHUB_ECR_REPOSITORY%%/*}
    "$AWS" ecr get-login-password --region "$MOONHUB_AWS_REGION" | docker login --username AWS --password-stdin "$registry"
    docker tag "$LOCAL_RUNNER_IMAGE" "$TASK_IMAGE"
    docker push "$TASK_IMAGE"
  fi
  if [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then
    DIND_MANIFEST=$DIND_STATE/release-$REVISION-$(python3 "$ROOT/deploy/production-dind-release.py" fingerprint).json
    python3 "$ROOT/deploy/production-dind-release.py" publish --revision "$REVISION" --repository "$MOONHUB_ECR_REPOSITORY" --preflight "$DIND_PREFLIGHT" --output "$DIND_MANIFEST"
  fi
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
  preflight_dind
  local registry=${prefix%%/*} repository_prefix=${prefix#*/}
  local receipt_dir=$STATE/release-images receipt tag=$REVISION-$IMAGE_SET
  receipt=$receipt_dir/$tag.json
  install -d -m 700 "$receipt_dir"
  IMAGE_RECEIPT_STAGE=$(mktemp "$receipt_dir/.release.XXXXXX")
  if [ -f "$receipt" ]; then
    jq -e --arg prefix "$prefix" --arg tag "$tag" \
      'select(.prefix == $prefix and .tag == $tag and (((.environment_digests // {}) | length == 0) or ((.environment_digests["debian-12"] // .digests.runner) == .digests.runner))) | .environment_digests //= {}' "$receipt" > "$IMAGE_RECEIPT_STAGE"
  else
    jq -n --arg prefix "$prefix" --arg tag "$tag" \
      '{prefix:$prefix,tag:$tag,digests:{},environment_digests:{}}' > "$IMAGE_RECEIPT_STAGE"
  fi
  local name digest reference selector repository remote_tag i
  local -a names=(web) selectors=('')
  local -a references=() local_images=("$WEB_IMAGE")
  if [ "$DIND_UPDATE" = 1 ]; then
    names+=(runner)
    selectors+=(debian-12)
    local_images+=("$LOCAL_RUNNER_IMAGE")
  fi
  if [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then
    local required_selectors
    required_selectors=$(jq -r '. as $p | [.before.environments[] | select(.id as $id | $p.managed | index($id)) | .environment.selector] | unique[] | select(. != "debian-12")' "$DIND_PREFLIGHT")
    while IFS= read -r selector; do
      [ -n "$selector" ] || continue
      names+=(runner)
      selectors+=("$selector")
      local_images+=("$LOCAL_RUNNER_IMAGE-$selector")
    done <<< "$required_selectors"
  fi
  if [ "$DIND_UPDATE" = 1 ]; then
    names+=(controller)
    selectors+=('')
    local_images+=("$CONTROLLER_IMAGE")
  fi
  for i in "${!names[@]}"; do
    name=${names[i]}; selector=${selectors[i]}; repository=$repository_prefix/$name; remote_tag=$tag
    if [ "$selector" = '' ] || { [ "$name" = runner ] && [ "$selector" = debian-12 ]; }; then
      digest=$(jq -r --arg name "$name" '.digests[$name] // empty' "$IMAGE_RECEIPT_STAGE")
      # Preserve every image digest already captured for this release attempt.
      [ ! -f "$receipt" ] || [ -n "$digest" ] || return 1
    elif [ "$name" = runner ]; then
      remote_tag=$tag-$selector
      digest=$(jq -r --arg selector "$selector" '.environment_digests[$selector] // empty' "$IMAGE_RECEIPT_STAGE")
    else
      printf 'Unexpected release image entry: %s (%s).\n' "$name" "$selector" >&2
      return 1
    fi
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
    local updated
    local original=0
    if [ "$name" != runner ] || [ "$selector" = debian-12 ]; then original=1; fi
    updated=$(jq --arg name "$name" --arg selector "$selector" --arg digest "$digest" --argjson original "$original" \
      'if $original == 1 then .digests[$name]=$digest else . end | if $selector != "" then .environment_digests[$selector]=$digest else . end' "$IMAGE_RECEIPT_STAGE")
    printf '%s\n' "$updated" > "$IMAGE_RECEIPT_STAGE"
  done
  local -a source_runner_requirement=()
  if [ "$DIND_UPDATE" = 1 ]; then source_runner_requirement=(--runner-image "${references[1]}"); fi
  python3 "$ROOT/deploy/production-dind-release.py" sources --revision "$REVISION" \
    ${source_runner_requirement[@]+"${source_runner_requirement[@]}"} \
    --images "$(printf '%s\n' "${references[@]}" | jq -Rsc 'split("\n")[:-1]')" >/dev/null
  for i in "${!references[@]}"; do
    docker tag "${references[i]}" "${local_images[i]}"
    printf 'Prepared %s from %s\n' "${local_images[i]}" "${references[i]}"
  done
  if [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then
    DIND_MANIFEST=$DIND_STATE/release-$REVISION-ci-$IMAGE_SET.json
    python3 "$ROOT/deploy/production-dind-release.py" from-images --revision "$REVISION" --image-set "$IMAGE_SET" \
      --preflight "$DIND_PREFLIGHT" --output "$DIND_MANIFEST" --images <(jq --arg prefix "$prefix" --arg local "$LOCAL_RUNNER_IMAGE" \
      '.environment_digests | with_entries(.value={image:($prefix+"/runner@"+.value),local_image:($local+(if .key=="debian-12" then "" else "-"+.key end))})' "$IMAGE_RECEIPT_STAGE")
  fi
  python3 "$ROOT/deploy/production-dind-release.py" durable --output "$receipt" < "$IMAGE_RECEIPT_STAGE"
  rm -f "$IMAGE_RECEIPT_STAGE"
  IMAGE_RECEIPT_STAGE=''
  if [ "$DIND_UPDATE" = 1 ]; then
  TASK_IMAGE=${references[1]}
  fi
}
web_deploy() {
  local settings
  settings=$(mktemp /tmp/moonhub-web-settings.XXXXXX)
  # production.env is operator-owned shell configuration, never a build input.
  cat "$SETTINGS" > "$settings"
  printf '\nMOONHUB_IMAGE=%q\nMOONHUB_BUILD_IMAGES=0\nMOONHUB_ENABLE_PIPELINES=0\nMOONHUB_SHARED_HOST=0\nMOONHUB_PULL=0\n' "$WEB_IMAGE" >> "$settings"
  local result=0
  MOONHUB_DEPLOY_ENV_FILE=$settings "$ROOT/deploy/deploy.sh" "$@" || result=$?
  rm -f -- "$settings"
  return "$result"
}
prepare_controller() {
  [ "$DIND_UPDATE" = 1 ] || return 0
  [ -z "$CONTROLLER_STAGE" ] || return 0
  : "${MOONHUB_SERVER:?}" "${MOONHUB_ASG:?}" "${MOONHUB_LAUNCH_TEMPLATE:?}" "${MOONHUB_INSTANCE_TYPES:?}" "${MOONHUB_PARAMETER_PREFIX:?}"
  : "${MOONHUB_ASG_RUNNER_IMAGE:?}"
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
    if [ "$DIND_KEEP_PAUSED" = 1 ] && [ "$DIND_VERIFIED" = 0 ]; then
      states=$(jq --arg name "$DIND_NAME" '.providers |= map(select(.name != $name))' <<< "$states")
    fi
    if [ "${1:-}" = handoff ] && [ "${MOONHUB_RUNNER_RELEASE_PREPARED:-}" = 1 ] && [ -f "$MOONHUB_RUNNER_RELEASE_STATE/pending.json" ]; then
      # Leave release-managed ASGs paused across the Web cutover. The runner
      # rollout resumes claims after the controllers apply the new versions.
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
  if [ "$DIND_UPDATE" = 1 ]; then prepare_controller; fi
  install -d -m 700 "$(dirname "$TOKEN")" "$STATE"
  if [ ! -f "$STATE/registered.json" ]; then
    if [ ! -f "$TOKEN" ]; then openssl rand -hex 32 > "$TOKEN"; chmod 600 "$TOKEN"; fi
    docker exec -i --user git "$PROJECT-web-1" sh -eu -c '
      umask 077; token=$(mktemp); trap '\''rm -f "$token"'\'' EXIT; cat > "$token"
      moonhub pipeline-provider-ensure --preserve-existing --name "$1" --token-file "$token" --labels "$2" --scope all --admin "$3"
    ' register "${MOONHUB_PROVIDER_NAME:-asg}" "${MOONHUB_PROVIDER_LABELS:-self-hosted,linux,moonhub-build}" "${MOONHUB_ROOT_USER:-root}" < "$TOKEN"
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
upgrade() {
  clean_checkout
  if [ "${MOONHUB_PRODUCTION_IMAGES_PREPARED:-}" = 1 ]; then
    preflight_dind
    matching_images || { printf 'Prepared production images are missing or invalid.\n' >&2; return 1; }
    if [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then
      if [ -n "$IMAGE_SET" ]; then
        DIND_MANIFEST=$DIND_STATE/release-$REVISION-ci-$IMAGE_SET.json
      else
        DIND_MANIFEST=$DIND_STATE/release-$REVISION-$(python3 "$ROOT/deploy/production-dind-release.py" fingerprint).json
      fi
      [ -f "$DIND_MANIFEST" ] || { printf 'Prepared DinD release manifest is missing.\n' >&2; return 1; }
    fi
  elif [ -n "$IMAGE_SET" ]; then
    pull_release
  else
    build
    publish
  fi
  prepare_controller
  web_deploy check-upgrade
  if [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then prepare_dind; fi
  local backup unchanged=0
  local drain_timeout=${MOONHUB_PRODUCTION_DRAIN_TIMEOUT:-600}
  [[ "$drain_timeout" =~ ^[0-9]+$ ]] && [ "$drain_timeout" -le 3600 ] || { printf 'Drain timeout must be 0 through 3600 seconds.\n' >&2; return 1; }
  if [ "$DIND_UPDATE" = 0 ] || controller_unchanged; then
    unchanged=1
  fi
  local backup_root=${MOONHUB_BACKUP_DIR:-$ROOT/backups}
  mkdir -m 700 -p "$backup_root"
  backup=$(mktemp -d "$backup_root/controller-$(date -u +%Y%m%d-%H%M%S)-$RELEASE.XXXXXX")
  PROVIDER_STATE_FILE=$backup/provider-state.json
  if [ "$unchanged" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then
    stop_controller
  fi
  RESTORE_PROVIDER=1
  # Pause every provider atomically: a Docker provider may coexist with ASG.
  # Builds and publication finish first, keeping the pause window short.
  local primary=${MOONHUB_PROVIDER_NAME:-asg}
  if [ "$DIND_UPDATE" = 0 ]; then primary=; fi
  local pause_args=(pause-all "$primary")
  if [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then
    pause_args+=("$DIND_NAME" "$DIND_PROVIDER_ID")
  fi
  docker exec -i --user git "$PROJECT-web-1" node --no-warnings - "${pause_args[@]}" < "$ROOT/deploy/production-provider-state.cjs" > "$PROVIDER_STATE_FILE"
  printf 'All provider claims paused for production switch.\n'
  if [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then stop_dind; fi
  local readiness=("$primary")
  if [ "$unchanged" = 1 ]; then
    readiness+=(--allow-idle-workers)
    printf 'Waiting for paused workers to finish task cleanup.\n'
  else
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
  if [ "$DIND_UPDATE" = 1 ] && systemctl cat "$SERVICE" >/dev/null 2>&1; then
    if [ "$unchanged" = 0 ]; then
      stop_controller
    fi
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
  if [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then
    install_dind
    start_dind
  fi
  if [ "$unchanged" = 1 ]; then
    if [ "${MOONHUB_RUNNER_RELEASE_PREPARED:-}" = 1 ]; then
      if [ "$DIND_UPDATE" = 1 ]; then systemctl start "$SERVICE"; fi
      restore_provider handoff
    else
      # Restore claims before starting an unchanged controller so its first
      # sync does not retire workers because of the temporary deployment pause.
      restore_provider
      if [ "$DIND_UPDATE" = 1 ]; then systemctl start "$SERVICE"; fi
    fi
  else
    restore_provider handoff
  fi
  RESTART_CONTROLLER=0
  if [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ]; then
    rm -f "$DIND_STATE/pending-release.json"
    DIND_KEEP_PAUSED=0
    dind_image_retention prune "$DIND_TARGET_IMAGE" || printf 'DinD old-image pruning failed after verified switch; it will be retried during a later release preflight.\n' >&2
  fi
  if [ "$DIND_UPDATE" = 1 ]; then
    printf 'Production checkout %s; task image %s; controller backup %s\n' "$REVISION" "$TASK_IMAGE" "$backup"
  else
    printf 'Production checkout %s; runner images retained; controller backup %s\n' "$REVISION" "$backup"
  fi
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
runner_release_manifest() {
  preflight_dind
  [ "$DIND_ENABLED" = 1 ] && [ "$DIND_UPDATE" = 1 ] || {
    printf 'A runner release requires the production DinD controller.\n' >&2
    return 1
  }
  if [ -n "$IMAGE_SET" ]; then
    DIND_MANIFEST=$DIND_STATE/release-$REVISION-ci-$IMAGE_SET.json
  else
    DIND_MANIFEST=$DIND_STATE/release-$REVISION-$(python3 "$ROOT/deploy/production-dind-release.py" fingerprint).json
  fi
  [ -f "$DIND_MANIFEST" ] || { printf 'Prepared DinD release manifest is missing.\n' >&2; return 1; }
  printf '%s\n' "$DIND_MANIFEST"
}
recover_interrupted_dind() {
  discover_dind
  if [ "$DIND_ENABLED" = 1 ] && [ -f "$DIND_STATE/pending-release.json" ]; then
    recover_dind
  fi
}
# shellcheck source=deploy/production-dind.sh
. "$ROOT/deploy/production-dind.sh"
case "${1:-help}" in
  checkout)
    [ "$#" = 2 ] || exit 2
    clean_checkout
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
  runner-release-manifest) runner_release_manifest ;;
  recover-dind) recover_interrupted_dind ;;
  controller) install_controller ;;
  upgrade) upgrade ;;
  inventory)
    discover_dind
    [ "$DIND_ENABLED" = 1 ] || { printf 'No local DinD controller installed.\n' >&2; exit 1; }
    dind_state inventory
    ;;
  status)
    web_deploy status || exit 1
    if [ "$DIND_UPDATE" = 1 ]; then
      systemctl show "$SERVICE" -p ActiveState -p SubState
      discover_dind
      if [ "$DIND_ENABLED" = 1 ]; then
        [ ! -f "$DIND_STATE/pending-release.json" ] || { printf 'Unfinished DinD recovery: %s/pending-release.json\n' "$DIND_STATE" >&2; exit 1; }
        verify_dind_status
      fi
    fi
    ;;
  *) printf 'Usage: deploy/production.sh checkout BRANCH | build | publish | pull-release IMAGE_SET | controller | upgrade [IMAGE_SET] | inventory | status [IMAGE_SET]\n';;
esac
