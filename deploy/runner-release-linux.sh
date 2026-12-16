#!/usr/bin/env bash
# Installs the release runtime on a dedicated, never-enrolled Linux AMI base.
set -Eeuo pipefail
bundle=$1 base=$2 image=$3 revision=$4
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
[ ! -e /run/moonhub-runner/bootstrap.json ]
[ ! -e /root/.docker/config.json ]
[ -z "$(docker ps -aq)" ]
[ -z "$(docker volume ls -q)" ]
[ "$(docker inspect --type image --format '{{index .Config.Labels "io.moonhub.runner.execution"}}' "$base")" = linux-ci-v1 ]
tar -xf "$bundle" -C "$work"
# Remove the inherited runtime directory before copying so removed modules and
# dependencies cannot survive the upgrade. Restore the base image's user.
base_user=$(docker inspect --type image --format '{{if .Config.User}}{{.Config.User}}{{else}}0{{end}}' "$base")
[[ "$base_user" =~ ^[a-zA-Z0-9_:-]+$ ]]
cat > "$work/Dockerfile" <<DOCKERFILE
FROM $base
LABEL org.opencontainers.image.revision=$revision
USER 0
RUN rm -rf /usr/local/lib/moonhub/actions
COPY bin/ /usr/local/bin/
COPY actions/ /usr/local/lib/moonhub/actions/
USER $base_user
DOCKERFILE
DOCKER_BUILDKIT=0 docker build --network none --pull=false --tag "$image" "$work"
install -D -m 0755 "$work/bin/moonhub-runner" /usr/local/bin/moonhub-runner
install -D -m 0755 "$work/ci-host.sh" /usr/local/libexec/moonhub-ci-host
