#!/usr/bin/env bash
# Test the release bundle on a disposable Ubuntu VM.
set -Eeuo pipefail

configure_ci_apt() {
  local apt_dir=${1:-/etc/apt}
  local staging=${2:-$(mktemp -d)}
  local own_staging=0
  [ "$#" -ge 2 ] || own_staging=1
  local -a run_as=()
  [ "$(id -u)" = 0 ] || [ "$apt_dir" != /etc/apt ] || run_as=(sudo -n)
  if [ -f "$apt_dir/apt-mirrors.txt" ] && grep -Fq 'azure.archive.ubuntu.com' "$apt_dir/apt-mirrors.txt"; then
    printf 'https://archive.ubuntu.com/ubuntu/\tpriority:1\nhttp://archive.ubuntu.com/ubuntu/\tpriority:2\nhttp://azure.archive.ubuntu.com/ubuntu/\tpriority:3\n' \
      > "$staging/apt-mirrors.txt"
    ${run_as[@]+"${run_as[@]}"} install -m 0644 "$staging/apt-mirrors.txt" "$apt_dir/apt-mirrors.txt"
  fi
  for source_file in "$apt_dir/sources.list" "$apt_dir/sources.list.d/ubuntu.sources"; do
    if [ -f "$source_file" ] && grep -Fq 'azure.archive.ubuntu.com' "$source_file"; then
      sed -E 's|https?://azure\.archive\.ubuntu\.com/ubuntu|https://archive.ubuntu.com/ubuntu|g' \
        "$source_file" > "$staging/apt-source"
      ${run_as[@]+"${run_as[@]}"} install -m 0644 "$staging/apt-source" "$source_file"
    fi
  done
  ${run_as[@]+"${run_as[@]}"} install -d -m 0755 "$apt_dir/apt.conf.d"
  printf '%s\n' \
    'Acquire::Languages "none";' \
    'Acquire::http::Timeout "30";' \
    'Acquire::https::Timeout "30";' \
    > "$staging/99moonhub-ci-apt"
  ${run_as[@]+"${run_as[@]}"} install -m 0644 "$staging/99moonhub-ci-apt" "$apt_dir/apt.conf.d/99moonhub-ci-apt"
  [ "$own_staging" = 0 ] || rm -rf -- "$staging"
}

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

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
# GitHub-hosted Ubuntu runners prioritize azure.archive.ubuntu.com via
# /etc/apt/apt-mirrors.txt, which can throttle to ~100 kB/s and stall VM
# runtime setup. Prefer archive.ubuntu.com with Azure kept as a fallback.
configure_ci_apt /etc/apt "$work"
sudo -n bash deploy/ubuntu/install-vm-runtime.sh "$1" ubuntu-24.04
sudo -n /usr/local/libexec/moonhub-ci-host probe
# The public CI fixture has no EC2 bootstrap. Production writes this marker
# after the external controller has detached cloud access.
sudo -n install -d -m 0755 /run/moonhub-ci
printf 'linux-vm-v1\n' > "$work/profile"
sudo -n install -m 0444 "$work/profile" /run/moonhub-ci/profile
node scripts/linux-ci-smoke.cjs
