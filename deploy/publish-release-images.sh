#!/usr/bin/env bash
set -euo pipefail
prefix=${RELEASE_ECR_PREFIX:?Set the release ECR prefix in the publishing environment}
[[ "$prefix" =~ ^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/moonhub-release$ ]] || {
  printf 'Invalid release ECR prefix.\n' >&2
  exit 1
}
[[ "$GITHUB_SHA" =~ ^[0-9a-f]{40}$ && "$GITHUB_RUN_ID" =~ ^[1-9][0-9]*$ && "$GITHUB_RUN_ATTEMPT" =~ ^[1-9][0-9]*$ ]] || {
  printf 'Invalid release CI identity.\n' >&2
  exit 1
}
publish_runners=${PUBLISH_RUNNER_IMAGES:-true}
[[ "$publish_runners" = true || "$publish_runners" = false ]] || {
  printf 'PUBLISH_RUNNER_IMAGES must be true or false.\n' >&2
  exit 1
}
test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
tag=$GITHUB_SHA-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT
release=${GITHUB_SHA:0:12}
sources=("moonhub:$release")
repositories=(web)
destinations=(web)
suffixes=('')
if [ "$publish_runners" = true ]; then
  sources+=("moonhub-controller:$release" "moonhub-runner:$release" "moonhub-runner:$release-ubuntu-22.04" "moonhub-runner:$release-ubuntu-24.04")
  repositories+=(controller runner)
  destinations+=(controller runner runner runner)
  suffixes+=('' '' -ubuntu-22.04 -ubuntu-24.04)
fi
format='{{.Os}}/{{.Architecture}} {{index .Config.Labels "org.opencontainers.image.revision"}}'
for image in "${sources[@]}"; do
  test "$(docker image inspect -f "$format" "$image")" = "linux/amd64 $GITHUB_SHA"
done

registry=${prefix%%/*}
repository_prefix=${prefix#*/}
immutable=$(aws ecr describe-repositories --no-paginate --registry-id "${registry%%.*}" \
  --repository-names "${repositories[@]/#/$repository_prefix/}" \
  --query 'length(repositories[?imageTagMutability == `"IMMUTABLE"`])' --output text)
[ "$immutable" = "${#repositories[@]}" ] || { printf 'Release ECR repositories must have immutable tags.\n' >&2; exit 1; }

export DOCKER_CONFIG
DOCKER_CONFIG=$(mktemp -d)
trap 'rm -rf -- "$DOCKER_CONFIG"' EXIT
aws ecr get-login-password | docker login --username AWS --password-stdin "$registry"
for i in "${!sources[@]}"; do
  destination=$prefix/${destinations[i]}:$tag${suffixes[i]}
  docker tag "${sources[i]}" "$destination"
  docker push "$destination"
done
