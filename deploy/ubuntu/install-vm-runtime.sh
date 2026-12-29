#!/bin/bash
# Install a verified release bundle onto a clean and dedicated Ubuntu EC2 base.
set -Eeuo pipefail
umask 022
[ "$(id -u)" = 0 ]
[ "$#" = 2 ]
bundle=$1 selector=$2
fail() { printf '%s\n' "$1" >&2; exit 1; }
. /etc/os-release
case "$selector" in ubuntu-24.04) ;; *) fail 'Unsupported Ubuntu release selector.' ;; esac
[ "$ID-$VERSION_ID" = "$selector" ] && [ "$(uname -m)" = x86_64 ] || fail 'Linux VM base must match the release Ubuntu distribution and AMD64 architecture.'
for path in /run/moonhub-runner/bootstrap.json /root/.docker/config.json \
  /root/.aws/credentials /var/lib/amazon/ssm/credentials; do
  [ ! -e "$path" ] && [ ! -L "$path" ] || fail 'Linux VM base contains credentials.'
done
[ "$(docker --host unix:///var/run/docker.sock info --format '{{.CgroupDriver}}/{{.CgroupVersion}}')" = systemd/2 ] || fail 'Linux VM Docker requires the systemd cgroup driver and cgroup v2.'
containers=$(docker --host unix:///var/run/docker.sock ps -aq)
volumes=$(docker --host unix:///var/run/docker.sock volume ls -q)
[ -z "$containers" ] && [ -z "$volumes" ] || fail 'Linux VM base contains Docker containers or volumes.'
[ "$(stat -c %G /var/run/docker.sock)" = docker ] || fail 'The local Docker socket must be owned by the docker group.'
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
tar -xf "$bundle" -C "$work"
# Restore the tool baseline of the retired Ubuntu task image on the guest.
apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any update
export DEBIAN_FRONTEND=noninteractive
# A boot-time package update can hold the dpkg lock on the build VM.
apt-get -o Acquire::Retries=3 -o DPkg::Lock::Timeout=300 install -y --no-install-recommends \
  bash ca-certificates tzdata curl wget git git-lfs gh openssh-client openssl rsync jq \
  build-essential clang clang-format clang-tidy lld llvm cmake ninja-build meson \
  pkg-config autoconf automake libtool libtool-bin bison flex ccache libssl-dev zlib1g-dev \
  python3 python3-dev python3-pip python3-venv python-is-python3 xxd \
  zip unzip tar gzip bzip2 xz-utils zstd file patch diffutils findutils procps util-linux ripgrep \
  gosu openssh-server tini \
  sudo iptables iproute2 kmod libnspr4 libnss3 libasound2-dev libgtk-3-dev libx11-dev
rm -f /etc/ssh/ssh_host_*
# The dedicated guest daemon defaults all containers and Docker builds to the
# job slice. Preserve unrelated Docker settings on the base image.
python3 - "$work/docker-daemon.json" <<'PYTHON'
import json
import sys
from pathlib import Path

path = Path('/etc/docker/daemon.json')
settings = json.loads(path.read_text()) if path.exists() else {}
settings['cgroup-parent'] = 'moonhub-job.slice'
Path(sys.argv[1]).write_text(json.dumps(settings, indent=2) + '\n')
PYTHON
/usr/bin/dockerd --validate --config-file "$work/docker-daemon.json"
install -D -m 0644 "$work/docker-daemon.json" /etc/docker/daemon.json
printf '[Unit]\nDescription=MoonHub Linux VM job workloads\n' > "$work/moonhub-job.slice"
install -m 0644 "$work/moonhub-job.slice" /etc/systemd/system/moonhub-job.slice
systemctl daemon-reload
systemctl restart docker.service
for executable in moonhub-runner moonhub-runner-step xxd; do
  install -m 0755 "$work/bin/$executable" /usr/local/bin/
done
install -m 0755 "$work/node24/bin/node" /usr/local/bin/node
install -D -m 0755 "$work/node20/bin/node" /opt/actions/node20/bin/node
install -d -m 0755 /usr/local/lib/node_modules
rm -rf -- /usr/local/lib/moonhub/actions /usr/local/lib/node_modules/npm
install -d -m 0755 /usr/local/lib/moonhub/actions
cp -a "$work/actions/." /usr/local/lib/moonhub/actions/
cp -a "$work/npm" /usr/local/lib/node_modules/npm
ln -sfn ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm
ln -sfn ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx
if ! getent passwd moonhub-job >/dev/null; then
  groupadd --gid 10001 moonhub-job
  useradd --uid 10001 --gid moonhub-job --groups docker --no-create-home \
    --home-dir /var/lib/moonhub-job --shell /usr/sbin/nologin moonhub-job
fi
[ "$(id -u moonhub-job)" = 10001 ] && [ "$(id -g moonhub-job)" = 10001 ] || fail 'Unexpected UID or GID for moonhub-job.'
install -d -m 0755 /var/lib/moonhub-job
[ -z "$(ls -A /var/lib/moonhub-job)" ] || fail 'Linux VM base contains prior job state.'
printf 'moonhub-job ALL=(ALL) NOPASSWD: ALL\n' > "$work/sudoers"
visudo -cf "$work/sudoers"
install -m 0440 "$work/sudoers" /etc/sudoers.d/moonhub-job
install -D -m 0755 "$work/ci-host.sh" /usr/local/libexec/moonhub-ci-host
install -D -m 0755 "$work/job-tools.sh" /usr/local/libexec/moonhub-job-tools
install -D -m 0444 /dev/null /etc/moonhub/linux-vm
