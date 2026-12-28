#!/bin/bash
set -euo pipefail
umask 077

# Cloud Assistant substitutes the last two lines. Read them as data before exec.
mapfile -t release < <(sed '1,/^# Cloud Assistant parameters$/d' "$0")
if [ "${#release[@]}" != 2 ]; then exit 2; fi
output=$(mktemp)
trap 'rm -f -- "$output"' EXIT
status=0
/usr/local/sbin/moonhub-aliyun-deploy "${release[@]}" > "$output" 2>&1 || status=$?
# Cloud Assistant caps the encoded command output. Keep the final verification.
tail -c 12000 -- "$output"
exit "$status"
# Cloud Assistant parameters
{{Revision}}
{{Digest}}
