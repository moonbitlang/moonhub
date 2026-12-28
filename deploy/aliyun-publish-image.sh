#!/usr/bin/env bash
set -euo pipefail
umask 077
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

revision=${GITHUB_SHA:?Expected a CI commit}
repository=${ALIYUN_ACR_REPOSITORY:?Expected the ACR Web/SSH repository}
[[ "$revision" =~ ^[0-9a-f]{40}$ && "${GITHUB_RUN_ID:-}" =~ ^[1-9][0-9]*$ &&
   "${GITHUB_RUN_ATTEMPT:-}" =~ ^[1-9][0-9]*$ ]] || { printf 'Invalid release CI identity.\n' >&2; exit 1; }
[[ "$repository" =~ ^[^/]+/[a-z0-9_-]+/[a-z0-9_-]+$ ]] || { printf 'Invalid ACR repository.\n' >&2; exit 1; }
test "$(git rev-parse HEAD)" = "$revision"
image=moonhub:${revision:0:12}
format='{{.Os}}/{{.Architecture}} {{index .Config.Labels "org.opencontainers.image.revision"}}'
test "$(docker image inspect -f "$format" "$image")" = "linux/amd64 $revision"
python3 deploy/production-image-release.py sources --revision "$revision" --images "[\"$image\"]"

export DOCKER_CONFIG
DOCKER_CONFIG=$(mktemp -d)
trap 'rm -rf -- "$DOCKER_CONFIG"' EXIT
bash deploy/aliyun-acr-login.sh "$ALIYUN_REGION" "$ALIYUN_ACR_INSTANCE_ID" "${repository%%/*}"
tag=$repository:$revision-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT
docker tag "$image" "$tag"
push=$(docker push "$tag")
printf '%s\n' "$push"
digest=$(awk '$2 == "digest:" {print $3}' <<< "$push")
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { printf 'ACR push did not report one manifest digest.\n' >&2; exit 1; }
printf 'digest=%s\n' "$digest" >> "${GITHUB_OUTPUT:?}"
