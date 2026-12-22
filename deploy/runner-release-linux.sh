#!/usr/bin/env bash
# Installs the release runtime on a dedicated, never-enrolled Linux AMI base.
set -Eeuo pipefail
bundle=$1 base=$2 image=$3 revision=$4
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { printf '%s\n' "$1" >&2; exit 1; }
[ ! -e /run/moonhub-runner/bootstrap.json ] || fail 'Base AMI already has a runner bootstrap file.'
[ ! -e /root/.docker/config.json ] || fail 'Base AMI has a Docker configuration at /root/.docker/config.json.'
containers=$(docker ps -aq)
[ -z "$containers" ] || fail 'Base AMI contains Docker containers.'
volumes=$(docker volume ls -q)
[ -z "$volumes" ] || fail 'Base AMI contains Docker volumes.'
execution=$(docker inspect --type image --format '{{index .Config.Labels "io.moonhub.runner.execution"}}' "$base")
[ "$execution" = linux-ci-v1 ] || fail "Base task image $base is missing the linux-ci-v1 execution label."
tar -xf "$bundle" -C "$work"
# Remove the inherited runtime directory before copying so removed modules and
# dependencies cannot survive the upgrade. Restore the base image's user.
base_user=$(docker inspect --type image --format '{{if .Config.User}}{{.Config.User}}{{else}}0{{end}}' "$base")
[[ "$base_user" =~ ^[a-zA-Z0-9_:-]+$ ]] || fail "Base task image $base has an unsupported Docker user."
cat > "$work/Dockerfile" <<DOCKERFILE
FROM $base
LABEL org.opencontainers.image.revision=$revision
USER 0
RUN rm -rf /usr/local/lib/moonhub/actions
COPY bin/ /usr/local/bin/
COPY actions/ /usr/local/lib/moonhub/actions/
COPY ci-entrypoint.sh /usr/local/libexec/moonhub-ci-entrypoint
USER $base_user
DOCKERFILE
DOCKER_BUILDKIT=0 docker build --network none --pull=false --tag "$image" "$work"
if [ "$image" != moonhub-linux-ci:current ]; then
  docker tag "$image" moonhub-linux-ci:current
fi
install -D -m 0755 "$work/bin/moonhub-runner" /usr/local/bin/moonhub-runner
install -D -m 0755 "$work/ci-host.sh" /usr/local/libexec/moonhub-ci-host
