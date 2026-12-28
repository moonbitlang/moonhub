#!/usr/bin/env bash
set -euo pipefail

region=${1:?Expected the ACR region}
instance=${2:?Expected the ACR instance ID}
registry=${3:?Expected the registry hostname}
[[ "$region" =~ ^[a-z0-9]+(-[a-z0-9]+)+$ && "$instance" =~ ^cri-[a-z0-9]+$ &&
   "$registry" =~ ^[a-z0-9-]+\.${region}\.cr\.aliyuncs\.com$ ]] || {
  printf 'Invalid ACR Enterprise region, instance or registry.\n' >&2
  exit 1
}
cli=(aliyun cr GetAuthorizationToken --region "$region" --InstanceId "$instance")
if [ -n "${ALIYUN_CLI_PROFILE:-}" ]; then cli+=(--profile "$ALIYUN_CLI_PROFILE"); fi
response=$("${cli[@]}")
user=$(jq -er 'select(.IsSuccess == true) | .TempUsername | strings | select(length > 0)' <<< "$response")
jq -er '.AuthorizationToken | strings | select(length > 0)' <<< "$response" | \
  docker login --username "$user" --password-stdin "$registry"
