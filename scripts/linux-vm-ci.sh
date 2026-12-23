#!/usr/bin/env bash
# Run on a disposable Ubuntu VM after building the managed Ubuntu images.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
[ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]
if systemd-detect-virt --quiet --container; then
  printf '%s\n' 'Run this smoke test on a disposable Ubuntu VM.' >&2
  exit 1
fi
. /etc/os-release
[ "$ID-$VERSION_ID" = ubuntu-24.04 ]
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export GITHUB_SHA
GITHUB_SHA=$(git rev-parse HEAD)
bash deploy/package-linux-runner-release.sh "$work" ubuntu-24.04
sudo -n bash deploy/ubuntu/install-vm-runtime.sh "$work/ubuntu-24.04.tar" ubuntu-24.04
sudo -n /usr/local/libexec/moonhub-ci-host probe
# The public CI fixture has no EC2 bootstrap. Production writes this marker
# after the external controller has detached cloud access.
sudo -n install -d -m 0755 /run/moonhub-ci
printf 'linux-vm-v1\n' > "$work/profile"
sudo -n install -m 0444 "$work/profile" /run/moonhub-ci/profile
node scripts/linux-ci-smoke.cjs --vm
