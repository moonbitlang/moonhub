#!/usr/bin/env bash
# Test the release bundle on a disposable Ubuntu VM.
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
[ "$#" = 1 ]
sudo -n bash deploy/ubuntu/install-vm-runtime.sh "$1" ubuntu-24.04
sudo -n /usr/local/libexec/moonhub-ci-host probe
# The public CI fixture has no EC2 bootstrap. Production writes this marker
# after the external controller has detached cloud access.
sudo -n install -d -m 0755 /run/moonhub-ci
printf 'linux-vm-v1\n' > "$work/profile"
sudo -n install -m 0444 "$work/profile" /run/moonhub-ci/profile
node scripts/linux-ci-smoke.cjs
