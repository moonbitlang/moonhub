#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

revision=${1:-}
digest=${2:-}
if [[ "$#" != 2 || ! "$revision" =~ ^[0-9a-f]{40}$ || ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  printf 'Expected a full release SHA and an ACR manifest digest.\n' >&2
  exit 2
fi

settings=${MOONHUB_ALIYUN_CONFIG_FILE:-/etc/moonhub/aliyun.env}
export MOONHUB_DEPLOY_ENV_FILE="$settings"
set -a
# shellcheck source=/dev/null
. "$settings"
set +a
state=${ALIYUN_DEPLOY_STATE_DIR:-/var/lib/moonhub/aliyun-deploy}
mkdir -m 700 -p -- "$state"
exec 9>"$state/lock"
flock -n 9 || { printf 'Another Alibaba Cloud deployment is running.\n' >&2; exit 1; }

cd -- "${ALIYUN_SOURCE_DIR:?Set the Alibaba Cloud release checkout}"
case "$(git remote get-url origin)" in
  https://github.com/moonbitlang/moonhub.git|git@github.com:moonbitlang/moonhub.git) ;;
  *) printf 'Invalid MoonHub release checkout origin.\n' >&2; exit 1 ;;
esac
[ -z "$(git status --porcelain)" ] || { printf 'Release checkout must be clean.\n' >&2; exit 1; }
git fetch --no-tags origin refs/heads/development
git merge-base --is-ancestor "$revision" FETCH_HEAD
git merge-base --is-ancestor HEAD "$revision" || {
  printf 'Release would move the checkout backwards or to a divergent commit.\n' >&2
  exit 1
}
git switch --no-overwrite-ignore --detach "$revision"

repository=${ALIYUN_ACR_REPOSITORY:?Set the ACR Web/SSH repository}
[[ "$repository" =~ ^[^/]+/[a-z0-9_-]+/[a-z0-9_-]+$ ]] || { printf 'Invalid ACR repository.\n' >&2; exit 1; }
image=$repository@$digest
if [[ -n "${MOONHUB_IMAGE+x}${MOONHUB_BUILD_IMAGES+x}${MOONHUB_PULL+x}" ]]; then
  printf 'The Alibaba Cloud deployment sets its own image and build options.\n' >&2
  exit 1
fi
export MOONHUB_IMAGE="$image" MOONHUB_BUILD_IMAGES=0 MOONHUB_PULL=0
export MOONHUB_SWITCH_MARKER="$state/switch-pending"

if ! docker image inspect "$image" >/dev/null 2>&1; then
  export DOCKER_CONFIG
  DOCKER_CONFIG=$(mktemp -d)
  trap 'rm -rf -- "$DOCKER_CONFIG"' EXIT
  bash deploy/aliyun-acr-login.sh "$ALIYUN_REGION" "$ALIYUN_ACR_INSTANCE_ID" "${repository%%/*}"
  docker pull --platform linux/amd64 "$image"
  rm -rf -- "$DOCKER_CONFIG"
  trap - EXIT
  unset DOCKER_CONFIG
fi
format='{{.Os}}/{{.Architecture}} {{index .Config.Labels "org.opencontainers.image.revision"}}'
test "$(docker image inspect -f "$format" "$image")" = "linux/amd64 $revision"
image_id=$(docker image inspect -f '{{.Id}}' "$image")
[[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]]
python3 deploy/production-image-release.py sources --revision "$revision" --images "[\"$image\"]"

project=${MOONHUB_COMPOSE_PROJECT_NAME:?Set the Alibaba Cloud Compose project}
verified_ssh_container() {
  local service id installed
  for service in web ssh; do
    id=$(docker ps -q --filter "label=com.docker.compose.project=$project" \
      --filter "label=com.docker.compose.service=$service") || return 1
    [ -n "$id" ] || return 1
    installed=$(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$id") || return 1
    [ "$installed" = "$image_id healthy" ] || return 1
  done
  printf '%s\n' "$id"
}

if [ -f "$MOONHUB_SWITCH_MARKER" ] || ! verified_ssh_container >/dev/null; then
  export MOONHUB_POSTGRES_BACKUP_COMMAND="$PWD/deploy/aliyun-postgres-backup.sh"
  bash deploy/deploy.sh upgrade
fi
ssh=$(verified_ssh_container) || { printf 'Web or Git SSH is unhealthy or uses a different image.\n' >&2; exit 1; }
fingerprint=$(docker exec "$ssh" ssh-keygen -E sha256 -lf /var/lib/moonhub/ssh/ssh_host_ed25519_key.pub | awk '{print $2}')
[[ "$fingerprint" =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]]
printf 'MOONHUB_ALIYUN_OK:%s:%s %s\n' "$revision" "$digest" "$fingerprint"
