#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
builder=${1:?Usage: bash deploy/build-production-images.sh BUILDER [BAKE_ARGUMENTS...]}
shift
revision=$(git rev-parse HEAD)
release=${revision:0:12}
stage=$(mktemp -d /tmp/moonhub-production-build.XXXXXX)
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
context=$stage/source
mkdir "$context"
# Keep the staging directory private while preserving service-readable source files.
git -c tar.umask=0022 archive "$revision" | (umask 022; tar -xf - -C "$context")

jq -n --arg context "$context" --arg revision "$revision" --arg release "$release" \
  --arg fingerprint "$(python3 "$ROOT/deploy/production-image-release.py" fingerprint)" \
  --arg arguments "$(python3 "$ROOT/deploy/production-image-release.py" arguments)" \
  --arg cn "${MOONHUB_USE_CN_MIRRORS:-0}" --arg moon "${MOONBIT_VERSION:-}" '
  def app($target; $tag): {
    context: $context, dockerfile: "Dockerfile", target: $target,
    contexts: {"moonhub-base:local": "target:dependency-base"},
    args: {MOONHUB_BASE_IMAGE: "moonhub-base:local"},
    platforms: ["linux/amd64"], tags: [$tag], output: ["type=docker"],
    labels: {"org.opencontainers.image.revision": $revision, "io.moonhub.build.arguments": $fingerprint, "io.moonhub.build.arguments.json": $arguments}
  };
  {
    group: {default: {targets: ["web", "controller"]}},
    target: {
      "dependency-base": {
        context: $context, dockerfile: "deploy/base.Dockerfile", platforms: ["linux/amd64"],
        args: ({MOONHUB_USE_CN_MIRRORS: $cn} + if $moon == "" then {} else {MOONBIT_VERSION: $moon} end)
      },
      web: app("runtime"; "moonhub:" + $release),
      controller: app("runner-controller"; "moonhub-controller:" + $release)
    }
  }' > "$stage/bake.json"
docker buildx bake --allow="fs.read=$context" --builder "$builder" --file "$stage/bake.json" --progress plain "$@"
