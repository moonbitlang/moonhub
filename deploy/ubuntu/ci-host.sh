#!/bin/bash
# Install as root-owned 0755 /usr/local/libexec/moonhub-ci-host in a dedicated AMI.
# SSM fetches only this instance's tagged bootstrap, then starts this service.
set -Eeuo pipefail
umask 077
[ "$(id -u)" = 0 ]
# Released Linux guest bundles support Ubuntu 24.04 AMD64.
. /etc/os-release
[ "$ID-$VERSION_ID" = ubuntu-24.04 ] && [ "$(uname -m)" = x86_64 ]
if [ "${1:-}" = probe ]; then
  [ "$#" = 1 ] && [ -f /etc/moonhub/linux-vm ]
  docker_cgroups=$(/usr/sbin/runuser --user moonhub-job -- /usr/bin/env -i \
    DOCKER_HOST=unix:///var/run/docker.sock DOCKER_CONFIG=/run/moonhub-ci/client \
    /usr/bin/docker info --format '{{.CgroupDriver}}/{{.CgroupVersion}}')
  [ "$docker_cgroups" = systemd/2 ]
  exec /usr/sbin/runuser --user moonhub-job -- /usr/local/bin/moonhub-runner execute --probe-environment
fi
if [ "${1:-}" = execute ]; then
  [ "$#" = 6 ] || { [ "$#" = 7 ] && [ "$7" = --allow-http ]; }
  [[ "$2" =~ ^[1-9][0-9]{0,18}$ && "$5" =~ ^[1-9][0-9]{0,2}$ && "$6" =~ ^[1-9][0-9]{2,6}m$ ]]
  [ "$(cat /run/moonhub-ci/profile)" = linux-vm-v1 ]
  [ ! -e /run/moonhub-runner/bootstrap.json ]
  root=/var/lib/moonhub-job/$2
  mkdir -- "$root"
  chmod 0755 "$root"
  install -m 0444 -- "$3" "$root/assignment.json"
  install -d -o moonhub-job -g moonhub-job -m 0700 "$root/workspace"
  # Buildx writes state beneath DOCKER_CONFIG. Allow writes to that subtree
  # without making the parent Docker client config writable to the job user.
  install -d -m 0755 /run/moonhub-ci/client
  install -d -o moonhub-job -g moonhub-job -m 0700 /run/moonhub-ci/client/buildx
  # The guest Docker Engine uses the same slice as its default cgroup parent.
  # Apply task limits to the slice so Docker workloads share the Runner's budget.
  /usr/bin/systemctl set-property --runtime moonhub-job.slice \
    "CPUQuota=$(($5 * 100))%" "MemoryMax=${6%m}M" TasksMax=512
  # systemd owns the service cgroup even if its launcher exits unexpectedly.
  # --pipe sends the credential on stdin. No token enters the unit properties.
  exec /usr/bin/systemd-run --quiet --wait --pipe --unit="moonhub-linux-job-$2.service" \
    --uid=moonhub-job --gid=moonhub-job --service-type=exec --slice=moonhub-job.slice \
    --property=KillMode=control-group --property=TimeoutStopSec=10s --property=LimitCORE=0 \
    /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$root/workspace" \
    /usr/local/bin/moonhub-runner execute --linux-vm --workspace "$root/workspace" \
      --assignment "$root/assignment.json" --server "$4" "${@:7}"
fi
[ "$#" = 1 ] && [ "$1" = /run/moonhub-runner/bootstrap.json ]
[ ! -L "$1" ] && [ -f "$1" ]
# An outside controller disables IMDS and independently arms the server-side
# claim gate. Do not use a task-editable firewall as the metadata boundary.
for attempt in $(seq 1 120); do
  if ! curl --noproxy '*' --silent --fail --max-time 1 --request PUT \
    --header X-aws-ec2-metadata-token-ttl-seconds:60 \
    http://169.254.169.254/latest/api/token >/dev/null 2>&1; then
    break
  fi
  [ "$attempt" != 120 ] || exit 125
  sleep 1
done
# Drop management services and cached registry login before untrusted execution.
# The instance role must still be limited to own-instance bootstrap/ECR/SSM;
# previously issued STS credentials are not revoked by disabling metadata.
for service in amazon-ssm-agent snap.amazon-ssm-agent.amazon-ssm-agent; do
  if systemctl is-active --quiet "$service.service"; then
    systemctl stop "$service.service"
    if systemctl is-active --quiet "$service.service"; then exit 125; fi
  fi
done
if [ -f /root/.docker/config.json ]; then
  docker logout >/dev/null 2>&1 || true
  rm -- /root/.docker/config.json
fi
if [ -f /etc/moonhub/linux-vm ]; then
  # SSM Agent can cache temporary credentials on disk on some base AMIs.
  rm -f -- /root/.aws/credentials /var/lib/amazon/ssm/credentials
  install -d -m 0755 /run/moonhub-ci
  printf 'linux-vm-v1\n' > /run/moonhub-ci/profile
  chmod 0444 /run/moonhub-ci/profile
fi
exec /usr/local/bin/moonhub-runner worker --bootstrap-file "$1"
