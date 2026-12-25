#!/usr/bin/env bash
# Export a native runtime for the Ubuntu 24.04 VM.
set -Eeuo pipefail
[ "$#" = 1 ]
output=$1
mkdir -p -- "$output"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
pin=$(sed -n 's/^ARG MOONBIT_VERSION=//p' deploy/base.Dockerfile)
[[ -n "$pin" && "$pin" != *$'\n'* ]]
docker buildx build --platform linux/amd64 --file deploy/ubuntu/Dockerfile \
  --target bundle --build-arg "MOONBIT_VERSION=$pin" --output "type=local,dest=$stage" .
tar --sort=name --mtime='UTC 1970-01-01' --owner=0 --group=0 --numeric-owner \
  -C "$stage" -cf "$output/ubuntu-24.04.tar" bin actions ci-host.sh job-tools.sh node20 node24 npm
