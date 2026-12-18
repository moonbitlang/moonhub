#!/usr/bin/env bash
# Extract the runtime from the exact Ubuntu images verified by release CI.
set -Eeuo pipefail
[[ ${GITHUB_SHA:-} =~ ^[0-9a-f]{40}$ ]]
[ "$#" = 1 ]
mkdir -p -- "$1"
output=$(CDPATH='' cd -- "$1" && pwd)
stage=$(mktemp -d)
container=''
cleanup() {
  if [ -n "$container" ]; then docker rm "$container" >/dev/null || true; fi
  rm -rf -- "$stage"
}
trap cleanup EXIT
for version in 22.04 24.04; do
  selector=ubuntu-$version
  image=moonhub-runner:${GITHUB_SHA:0:12}-$selector
  format='{{.Os}}/{{.Architecture}} {{index .Config.Labels "org.opencontainers.image.revision"}} {{index .Config.Labels "io.moonhub.runner.environment"}}'
  test "$(docker image inspect -f "$format" "$image")" = "linux/amd64 $GITHUB_SHA $selector"
  root=$stage/$selector
  mkdir -p "$root/bin" "$root/actions"
  container=$(docker create "$image")
  docker cp "$container:/usr/local/bin/moonhub-runner" "$root/bin/"
  docker cp "$container:/usr/local/bin/moonhub-runner-step" "$root/bin/"
  docker cp "$container:/usr/bin/xxd" "$root/bin/"
  docker cp "$container:/usr/local/lib/moonhub/actions/." "$root/actions/"
  docker rm "$container" >/dev/null
  container=''
  install -m 0755 deploy/ubuntu/ci-host.sh "$root/ci-host.sh"
  install -m 0755 deploy/ubuntu/ci-entrypoint.sh "$root/ci-entrypoint.sh"
  tar --sort=name --mtime='UTC 1970-01-01' --owner=0 --group=0 --numeric-owner \
    -C "$root" -cf "$output/$selector.tar" bin actions ci-host.sh ci-entrypoint.sh
done
