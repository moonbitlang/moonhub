#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
revision=$(git rev-parse HEAD)
fingerprint=$(python3 deploy/production-dind-release.py fingerprint)
label_args=(--label "org.opencontainers.image.revision=$revision" --label "io.moonhub.build.arguments=$fingerprint")
# Build exactly the production source, userspace and runner targets.
docker build --platform linux/amd64 -f deploy/base.Dockerfile -t moonhub-base:local \
  --build-arg "MOONBIT_VERSION=${MOONBIT_VERSION:-1.0.0-rc1+3c0520448}" \
  --build-arg "MOONHUB_USE_CN_MIRRORS=${MOONHUB_USE_CN_MIRRORS:-0}" .
docker build --platform linux/amd64 --target runner "${label_args[@]}" \
  -t "moonhub-runner:${revision:0:12}" .
python3 scripts/managed-image-acceptance.py --selector debian-12 --image "moonhub-runner:${revision:0:12}"
for version in 22.04 24.04; do
  image=moonhub-runner:${revision:0:12}-ubuntu-$version
  docker build --platform linux/amd64 -f deploy/ubuntu/Dockerfile --target runner \
    --build-arg "UBUNTU_VERSION=$version" \
    --build-arg "MOONBIT_VERSION=${MOONBIT_VERSION:-1.0.0-rc1+3c0520448}" \
    "${label_args[@]}" -t "$image" .
  python3 scripts/managed-image-acceptance.py --selector "ubuntu-$version" --image "$image"
done
