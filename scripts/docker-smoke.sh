#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
repo=$PWD
tmp=$(mktemp -d "${TMPDIR:-/tmp}/moonhub-smoke.XXXXXXXX")
project="moonhub-smoke-$(date +%s)-$$"
export MOONHUB_POSTGRES_CONFIG_DIR
MOONHUB_POSTGRES_CONFIG_DIR=$(node scripts/fixtures/docker-postgres.cjs "$tmp")
unset MOONHUB_DATA_VOLUME MOONHUB_SSH_KEYS_VOLUME
export MOONHUB_SMOKE_SECRET="$tmp/root_password"
export MOONHUB_SSH_IMPORT_DIR="$tmp/ssh-import"
export MOONHUB_OIDC_CONFIG_FILE="$tmp/workflow-oidc.json"
export MOONHUB_STORAGE_CONFIG_FILE="$tmp/storage.json"
mkdir -p "$MOONHUB_SSH_IMPORT_DIR"
printf '%s\n' 'bootstrapSmokePassword123' > "$MOONHUB_SMOKE_SECRET"
chmod 600 "$MOONHUB_SMOKE_SECRET"
cat > "$MOONHUB_STORAGE_CONFIG_FILE" <<'JSON'
{
  "artifacts": "smoke",
  "caches": "smoke",
  "backends": {"smoke": {"type": "s3", "region": "us-west-2", "bucket": "moonhub-smoke", "prefix": "ci"}}
}
JSON
chmod 644 "$MOONHUB_STORAGE_CONFIG_FILE"
node - "$MOONHUB_OIDC_CONFIG_FILE" <<'JS'
const fs = require('node:fs'), crypto = require('node:crypto');
const {privateKey} = crypto.generateKeyPairSync('rsa', {modulusLength:2048});
fs.writeFileSync(process.argv[2], JSON.stringify({issuer:'https://issuer.example',private_key:privateKey.export({type:'pkcs8',format:'pem'})}), {mode:0o600});
JS
compose=(docker compose --env-file /dev/null --project-name "$project"
  -f "$repo/compose.yaml" -f "$repo/deploy/compose.smoke.yaml" -f "$repo/deploy/compose.oidc.yaml"
  -f "$repo/deploy/compose.storage.yaml")

cleanup() {
  result=$?
  trap - EXIT
  if [ "$result" -ne 0 ]; then
    "${compose[@]}" logs --no-color --tail 100 || true
  fi
  if [ -S "$tmp/control" ]; then
    ssh -S "$tmp/control" -O exit git@127.0.0.1 >/dev/null 2>&1 || true
  fi
  "${compose[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$tmp"
  exit "$result"
}
trap cleanup EXIT
trap 'printf "Smoke test failed at line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

refresh_endpoints() {
  http_address=$("${compose[@]}" port web 8080)
  ssh_address=$("${compose[@]}" port ssh 2222)
  ssh_port=${ssh_address##*:}
  http="http://$http_address"
  url="ssh://git@127.0.0.1:$ssh_port/root/demo.git"
  ssh_opts=(-F /dev/null -i "$tmp/key" -p "$ssh_port" -o IdentitiesOnly=yes
    -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$tmp/known_hosts")
  if [ -d "$tmp/source/.git" ]; then
    git -C "$tmp/source" remote set-url origin "$url"
  fi
}

settings_value() {
  python3 -c '
import sys
import shlex
from html.parser import HTMLParser

class SettingsParser(HTMLParser):
    value = None
    action = None
    capturing = False
    def handle_starttag(self, tag, attributes):
        attributes = dict(attributes)
        if tag == "form":
            self.action = attributes.get("action")
        if (sys.argv[1] == "csrf" and tag == "input" and attributes.get("name") == "csrf_token"
                and (len(sys.argv) == 2 or self.action == sys.argv[2])):
            self.value = attributes.get("value")
        if (sys.argv[1] == "field" and self.action == sys.argv[2]
                and tag == "input" and attributes.get("name") == sys.argv[3]):
            self.value = attributes.get("value")
        if sys.argv[1] == "revoke" and tag == "a":
            href = attributes.get("href", "")
            if href.startswith("/-/settings/ssh-keys/") and href.endswith("/revoke"):
                self.value = href
        if sys.argv[1] == "status" and tag == "p" and "repository-job-state" in attributes.get("class", ""):
            self.capturing = True
        if sys.argv[1] == "first-push" and tag == "code":
            self.capturing = True
    def handle_endtag(self, tag):
        if tag == "form":
            self.action = None
        if tag in ("p", "code"):
            self.capturing = False
    def handle_data(self, data):
        if self.capturing:
            if sys.argv[1] == "first-push":
                if data.startswith("git push -- "):
                    command = shlex.split(data)
                    if len(command) != 5 or command[:3] != ["git", "push", "--"] or command[3] != sys.argv[2]:
                        raise SystemExit("unexpected first push command")
                    self.value = command[4]
            else:
                self.value = data

parser = SettingsParser()
parser.feed(sys.stdin.read())
if not parser.value:
    raise SystemExit("missing form value: " + sys.argv[-1])
print(parser.value)
' "$@"
}

wait_repository_operation() {
  local name=$1 expected=$2 code state
  for _ in $(seq 1 60); do
    code=$(curl --silent --show-error --output "$tmp/operation" --write-out '%{http_code}' \
      -b "$tmp/cookies" "$http/smoke-team/-/repositories/$name/status")
    if [ "$code" = 303 ] && [ "$expected" = Ready ]; then return; fi
    if [ "$code" = 200 ]; then
      state=$(settings_value status < "$tmp/operation")
      if [ "$state" = "$expected" ]; then return; fi
      if [ "$state" = Failed ]; then
        printf 'Repository operation failed: %s\n' "$name" >&2
        cat "$tmp/operation" >&2
        return 1
      fi
    fi
    sleep 1
  done
  printf 'Repository operation did not reach %s: %s\n' "$expected" "$name" >&2
  return 1
}

if [ "${MOONHUB_SMOKE_SKIP_BUILD:-0}" != 1 ]; then
  bash deploy/deploy.sh build-base
  "${compose[@]}" build web
fi
"${compose[@]}" up -d --wait --wait-timeout 180 postgres
"${compose[@]}" run --rm --no-deps --pull never -T web python3 scripts/pr-sha-refs.py upgrade
"${compose[@]}" up --no-build -d --wait --wait-timeout 180
refresh_endpoints

expected_git_version=$(sed -n 's/^version=//p' "$repo/deploy/install-server-git.sh")
test -n "$expected_git_version"
for service in web ssh; do
  "${compose[@]}" exec -T -e "EXPECTED_GIT_VERSION=$expected_git_version" --user git "$service" sh -eu <<'SH'
test "$(git --version)" = "git version $EXPECTED_GIT_VERSION"
test "$(PATH=/usr/bin:/bin git --version)" = "git version $EXPECTED_GIT_VERSION"
test "$(/usr/bin/git --version)" = "git version $EXPECTED_GIT_VERSION"
test "$(git --exec-path)" = /opt/moonhub-git/libexec/git-core
test -x "$(git --exec-path)/git-remote-https"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
git init -q -b main "$dir"
cd "$dir"
git lfs install --local
test "$(git config --local filter.lfs.process)" = 'git-lfs filter-process'
git lfs env | grep -F "git version $EXPECTED_GIT_VERSION"
SH
done

"${compose[@]}" exec -T --user git web moonhub oidc-check /run/moonhub/workflow-oidc.json
"${compose[@]}" exec -T --user git web node -e 'const fs=require("node:fs");const s=fs.statSync("/run/moonhub/workflow-oidc.json");if((s.mode&511)!==384||s.uid!==process.getuid())process.exit(1)'
curl --fail --silent --show-error "$http/.well-known/openid-configuration" > "$tmp/oidc-discovery"
node -e 'const d=JSON.parse(require("node:fs").readFileSync(process.argv[1]));if(d.issuer!=="https://issuer.example"||d.jwks_uri!=="https://issuer.example/-/oidc/jwks")process.exit(1)' "$tmp/oidc-discovery"
curl --fail --silent --show-error "$http/-/oidc/jwks" > "$tmp/oidc-jwks"

status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -c "$tmp/cookies" -d 'name_key=root&password=bootstrapSmokePassword123' "$http/-/login")
test "$status" = 303
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" -c "$tmp/cookies" \
  -d 'new_password=activatedSmokePassword123&confirm_password=activatedSmokePassword123' "$http/-/change-password")
test "$status" = 303

ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"
curl --fail --silent --show-error -b "$tmp/cookies" "$http/-/admin/settings/ssh" > "$tmp/settings"
csrf=$(settings_value csrf < "$tmp/settings")
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" --data-urlencode "csrf_token=$csrf" -d 'host=127.0.0.1' \
  --data-urlencode "port=$ssh_port" "$http/-/admin/settings/ssh")
test "$status" = 303
curl --fail --silent --show-error -b "$tmp/cookies" "$http/-/settings/ssh-keys/new" > "$tmp/settings"
csrf=$(settings_value csrf < "$tmp/settings")
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" --data-urlencode "csrf_token=$csrf" --data-urlencode 'title=Smoke' \
  --data-urlencode "public_key@$tmp/key.pub" "$http/-/settings/ssh-keys")
test "$status" = 303
curl --fail --silent --show-error -b "$tmp/cookies" "$http/-/settings/ssh-keys" > "$tmp/settings"
revoke_path=$(settings_value revoke < "$tmp/settings")
"${compose[@]}" exec -T --user git web moonhub repo-create root/demo
# Running Web retains the entrypoint's private copy. A new container must read
# the current bind mount without initializing an accidentally selected schema.
(
  export MOONHUB_COMPOSE_PROJECT_NAME="$project" MOONHUB_ROOT_PASSWORD_FILE="$MOONHUB_SMOKE_SECRET"
  export MOONHUB_IMAGE="${MOONHUB_IMAGE:-moonhub:local}" MOONHUB_DEPLOY_LOCK_DIR="$tmp/upgrade.lock"
  export MOONHUB_DEPLOY_ENV_FILE="$tmp/upgrade.env"
  touch "$MOONHUB_DEPLOY_ENV_FILE"
  bash deploy/deploy.sh check-upgrade
  "${compose[@]}" exec -T postgres psql -U postgres -d moonhub -c 'CREATE SCHEMA empty_site'
  config=$MOONHUB_POSTGRES_CONFIG_DIR/postgres.json
  cp "$config" "$tmp/original.json"
  jq '.schema = "empty_site"' "$tmp/original.json" > "$config"
  if bash deploy/deploy.sh check-upgrade 2>"$tmp/rejected"; then
    echo 'Upgrade accepted an empty PostgreSQL schema' >&2
    exit 1
  fi
  grep -q 'Cannot verify an existing MoonHub PostgreSQL schema' "$tmp/rejected"
  cp "$tmp/original.json" "$config"
  test "$("${compose[@]}" exec -T postgres psql -U postgres -d moonhub -Atc "SELECT to_regclass('empty_site.moonhub_schema') IS NULL")" = t
)
curl --fail --silent --show-error -b "$tmp/cookies" "$http/root/demo" > "$tmp/response"
grep -Fq 'This repository is empty' "$tmp/response"
grep -Fq '<strong>0</strong> commits' "$tmp/response"
grep -Fq '<a href="/-/settings/ssh-keys">SSH keys</a>' "$tmp/response"
if grep -Eq 'Go to file|branch-picker|file-table' "$tmp/response"; then
  printf '%s\n' 'Empty repository exposed file browsing controls' >&2
  exit 1
fi
refspec=$(settings_value first-push "$url" < "$tmp/response")
test "$refspec" = HEAD:refs/heads/main
grep -Fq "$url" "$tmp/response"
if grep -Fq 'ssh://git@ssh:2222' "$tmp/response"; then
  printf '%s\n' 'Clone UI exposed a container-internal endpoint' >&2
  exit 1
fi
ssh-keyscan -t ed25519 -T 5 -p "$ssh_port" 127.0.0.1 > "$tmp/known_hosts" 2>/dev/null
export GIT_SSH_COMMAND="ssh -F /dev/null -i '$tmp/key' -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile='$tmp/known_hosts'"
ssh "${ssh_opts[@]}" -T git@127.0.0.1
GIT_TRACE_PACKET="$tmp/packets" git -c protocol.version=2 ls-remote "$url"
grep -q 'version 2' "$tmp/packets"

git init --quiet --initial-branch=smoke-source "$tmp/source"
git -C "$tmp/source" config user.name 'Smoke Test'
git -C "$tmp/source" config user.email 'smoke@example.com'
dd if=/dev/urandom of="$tmp/source/binary.dat" bs=1024 count=4096 2>/dev/null
printf '%s\n' 'SSH deployment smoke test' > "$tmp/source/README.md"
git -C "$tmp/source" add .
git -C "$tmp/source" commit --quiet -m 'Initial smoke commit'
git -C "$tmp/source" remote add origin "$url"
git -C "$tmp/source" push -- "$url" "$refspec"
curl --fail --silent --show-error -b "$tmp/cookies" "$http/root/demo" > "$tmp/response"
grep -Fq 'README.md' "$tmp/response"
grep -Fq 'Go to file' "$tmp/response"
if grep -Fq 'This repository is empty' "$tmp/response"; then
  printf '%s\n' 'First-push guidance remained visible after the push' >&2
  exit 1
fi
git -c protocol.version=2 clone --quiet "$url" "$tmp/clone"
cmp "$tmp/source/binary.dat" "$tmp/clone/binary.dat"
printf '%s\n' 'Updated over SSH' >> "$tmp/source/README.md"
git -C "$tmp/source" commit --quiet -am 'Second smoke commit'
git -C "$tmp/source" push origin "$refspec"
git -C "$tmp/clone" fetch --quiet
test "$(git -C "$tmp/source" rev-parse HEAD)" = "$(git -C "$tmp/clone" rev-parse origin/main)"
curl --fail --silent --show-error -b "$tmp/cookies" "$http/root/demo" > "$tmp/response"
grep -q 'README.md' "$tmp/response"

# Team creation and an empty repository are exercised through their web forms.
curl --fail --silent --show-error -b "$tmp/cookies" "$http/-/teams/new" > "$tmp/settings"
csrf=$(settings_value csrf < "$tmp/settings")
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" --data-urlencode "csrf_token=$csrf" -d 'name_key=smoke-team&display_name=Smoke%20Team' "$http/-/teams")
test "$status" = 303
curl --fail --silent --show-error -b "$tmp/cookies" "$http/smoke-team/-/repositories/new" > "$tmp/settings"
csrf=$(settings_value csrf < "$tmp/settings")
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" --data-urlencode "csrf_token=$csrf" -d 'name=empty&visibility=private' \
  "$http/smoke-team/-/repositories")
test "$status" = 303
wait_repository_operation empty Ready
curl --fail --silent --show-error -b "$tmp/cookies" "$http/smoke-team/empty" > "$tmp/response"
grep -Fq 'This repository is empty' "$tmp/response"
refspec=$(settings_value first-push "ssh://git@127.0.0.1:$ssh_port/smoke-team/empty.git" < "$tmp/response")
test "$refspec" = HEAD:refs/heads/main

git -C "$tmp/source" branch feature/import
git -C "$tmp/source" tag import-v1
git -C "$tmp/source" push origin feature/import import-v1
ssh-keygen -q -t ed25519 -N '' -f "$tmp/import-key"
curl --fail --silent --show-error -b "$tmp/cookies" "$http/-/settings/ssh-keys/new" > "$tmp/settings"
csrf=$(settings_value csrf < "$tmp/settings")
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" --data-urlencode "csrf_token=$csrf" --data-urlencode 'title=Import source access' \
  --data-urlencode "public_key@$tmp/import-key.pub" "$http/-/settings/ssh-keys")
test "$status" = 303
mkdir -p "$MOONHUB_SSH_IMPORT_DIR/smoke-team"
cp "$tmp/import-key" "$MOONHUB_SSH_IMPORT_DIR/smoke-team/id_ed25519"
printf '%s\n' 'ssh:2222' > "$MOONHUB_SSH_IMPORT_DIR/smoke-team/allowed_hosts"
# Deliberately pin the wrong public key first; importing must fail closed.
awk '{print "[ssh]:2222 " $1 " " $2}' "$tmp/import-key.pub" > "$MOONHUB_SSH_IMPORT_DIR/smoke-team/known_hosts"
"${compose[@]}" restart web
"${compose[@]}" up --no-build -d --wait --wait-timeout 180
refresh_endpoints
curl --fail --silent --show-error -b "$tmp/cookies" "$http/smoke-team/-/repositories/import" > "$tmp/settings"
csrf=$(settings_value csrf < "$tmp/settings")
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" --data-urlencode "csrf_token=$csrf" -d 'name=blocked&source_url=git@unlisted.example:repo.git' \
  "$http/smoke-team/-/repositories/import")
test "$status" = 400
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" --data-urlencode "csrf_token=$csrf" -d 'name=imported&visibility=private' \
  --data-urlencode "source_url=$url" "$http/smoke-team/-/repositories/import")
test "$status" = 303
wait_repository_operation imported Failed
grep -Fq 'Repository operation failed. Please retry or contact a site administrator.' "$tmp/operation"
if grep -Eq 'Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED' "$tmp/operation"; then
  printf '%s\n' 'Private SSH diagnostics were exposed in the status page' >&2
  exit 1
fi
# Verify the private failure reason through the trusted container, not the UI.
"${compose[@]}" exec -T --user git web node --no-warnings -e '
const { openPostgres } = require("/app/deploy/postgres-client.cjs");
(async () => {
  const db = await openPostgres(process.env.MOONHUB_POSTGRES_CONFIG);
  try {
    const job = (await db.query("SELECT j.last_error FROM repository_job j JOIN repository r ON r.id = j.repository_id WHERE r.name = $1", ["imported"])).rows[0];
    if (!/Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED/.test(job?.last_error || "")) {
      throw new Error("The rejected import did not record a host-verification failure");
    }
  } finally { await db.end(); }
})();
'
if git ls-remote "ssh://git@127.0.0.1:$ssh_port/smoke-team/imported.git" > "$tmp/denied" 2>&1; then
  printf '%s\n' 'An incomplete import was exposed over SSH' >&2
  exit 1
fi
# Read the source host key through its trusted container console, not TOFU.
"${compose[@]}" exec -T ssh cat /var/lib/moonhub/ssh/ssh_host_ed25519_key.pub > "$tmp/source-host.pub"
awk '{print "[ssh]:2222 " $1 " " $2}' "$tmp/source-host.pub" > "$MOONHUB_SSH_IMPORT_DIR/smoke-team/known_hosts"
"${compose[@]}" restart web
"${compose[@]}" up --no-build -d --wait --wait-timeout 180
refresh_endpoints
curl --fail --silent --show-error -b "$tmp/cookies" "$http/smoke-team/-/repositories/imported/status" > "$tmp/settings"
csrf=$(settings_value csrf < "$tmp/settings")
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" --data-urlencode "csrf_token=$csrf" "$http/smoke-team/-/repositories/imported/retry")
test "$status" = 303
wait_repository_operation imported Ready
import_url="ssh://git@127.0.0.1:$ssh_port/smoke-team/imported.git"
git ls-remote "$url" > "$tmp/source-refs"
git ls-remote "$import_url" > "$tmp/imported-refs"
cmp "$tmp/source-refs" "$tmp/imported-refs"
git clone --quiet "$import_url" "$tmp/imported"
cmp "$tmp/source/binary.dat" "$tmp/imported/binary.dat"
test "$(git -C "$tmp/imported" symbolic-ref --short HEAD)" = main
test -z "$("${compose[@]}" exec -T --user git web git --git-dir=/data/repos/smoke-team/imported.git remote)"

for command in "id" "git-upload-pack '../demo.git'" "git-upload-pack 'root/demo.git'; id"; do
  # Pass deliberately invalid remote commands to the forced-command parser.
  # shellcheck disable=SC2029
  if ssh "${ssh_opts[@]}" git@127.0.0.1 "$command" > "$tmp/denied" 2>&1; then
    printf 'Unexpectedly accepted SSH command: %s\n' "$command" >&2
    exit 1
  fi
done
if ssh "${ssh_opts[@]}" -o ExitOnForwardFailure=yes -R 0:127.0.0.1:8080 git@127.0.0.1 > "$tmp/denied" 2>&1; then
  printf '%s\n' 'Unexpectedly allowed SSH forwarding' >&2
  exit 1
fi
ssh-keygen -q -t ed25519 -N '' -f "$tmp/unknown"
if ssh -F /dev/null -i "$tmp/unknown" -p "$ssh_port" -o IdentitiesOnly=yes -o BatchMode=yes \
    -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$tmp/known_hosts" git@127.0.0.1 > "$tmp/denied" 2>&1; then
  printf '%s\n' 'Unexpectedly accepted an unregistered key' >&2
  exit 1
fi

"${compose[@]}" restart web ssh
"${compose[@]}" up --no-build -d --wait --wait-timeout 180
refresh_endpoints
ssh-keyscan -t ed25519 -T 5 -p "$ssh_port" 127.0.0.1 > "$tmp/known_hosts_after" 2>/dev/null
ssh-keygen -lf "$tmp/known_hosts" | awk '{ print $2 }' > "$tmp/host_key_before"
ssh-keygen -lf "$tmp/known_hosts_after" | awk '{ print $2 }' > "$tmp/host_key_after"
diff -u "$tmp/host_key_before" "$tmp/host_key_after"
cp "$tmp/known_hosts_after" "$tmp/known_hosts"
git ls-remote "$url" > "$tmp/refs"
grep -q refs/heads/main "$tmp/refs"
curl --fail --silent --show-error -b "$tmp/cookies" "$http/root/demo" > /dev/null

# Exercise the queue worker through the same Web forms and SSH refs as a user.
queue_form() {
  local page=$1 action=$2 token code name value
  local -a data=()
  curl -fsS -b "$tmp/cookies" "$http/root/demo/$page" > "$tmp/form"
  token=$(settings_value csrf "/root/demo/$action" < "$tmp/form")
  if [[ "$action" = */merge ]]; then
    for name in base_sha head_sha target check_generation edit_version; do
      value=$(settings_value field "/root/demo/$action" "$name" < "$tmp/form")
      data+=(--data-urlencode "$name=$value")
    done
  else
    data=(-d "$3")
  fi
  code=$(curl -sS -b "$tmp/cookies" -o "$tmp/result" -w '%{http_code}' \
    --data-urlencode "csrf_token=$token" "${data[@]}" "$http/root/demo/$action")
  test "$code" = 303
}

(
  cd "$tmp/source"
  git switch -qc queue-topic HEAD^
  for n in 1 2; do
    echo "$n" > "topic-$n"
    git add "topic-$n"
    git commit -qm "Replay $n" --author="Author $n <author$n@example.invalid>"
  done
  git push origin queue-topic
  git fetch -q origin main
  target=$(git rev-parse origin/main)
  # Build the expected tree independently from the target and the two new files.
  git read-tree "$target"
  git add topic-1 topic-2
  expected=$(git write-tree)
  queue_form settings/branches settings/branches \
    'branch=main&approvals=0&merge_queue=on&queue_merge_method=rebase&queue_only_passing=on'
  queue_form merge-requests/new merge-requests 'title=Replay&source=queue-topic&target=main'
  queue_form merge-requests/1 merge-requests/1/merge
  for _ in $(seq 1 90); do
    curl -fsS -b "$tmp/cookies" "$http/root/demo/merge-requests/1" > "$tmp/detail"
    if grep -Fq 'data-state="merged"' "$tmp/detail"; then break; fi
    sleep 1
  done
  grep -Fq 'data-state="merged"' "$tmp/detail"
  git fetch -q origin main
  test "$(git rev-parse 'origin/main^{tree}')" = "$expected"
  test "$(git show -s --format=%P origin/main)" = "$(git rev-parse origin/main^)"
  test "$(git show -s --format=%P origin/main^)" = "$target"
  for suffix in '' '^'; do
    test "$(git show -s --format='%an <%ae> %aI %s' "origin/main$suffix")" = \
      "$(git show -s --format='%an <%ae> %aI %s' "queue-topic$suffix")"
  done
)

# Verify trusted limits in real SSH sessions, including attempted client overrides.
for limit in idle maximum; do
  if [ "$limit" = idle ]; then
    export MOONHUB_SSH_READ_IDLE_TIMEOUT_SECONDS=4 MOONHUB_SSH_READ_MAX_SECONDS=30
  else
    export MOONHUB_SSH_READ_IDLE_TIMEOUT_SECONDS=30 MOONHUB_SSH_READ_MAX_SECONDS=4
  fi
  "${compose[@]}" up --no-build -d --wait --wait-timeout 180 ssh
  refresh_endpoints
  ssh-keyscan -t ed25519 -T 5 -p "$ssh_port" 127.0.0.1 > "$tmp/known_hosts" 2>/dev/null
  node scripts/docker-ssh-timeouts.cjs "$limit" "$MOONHUB_SSH_READ_IDLE_TIMEOUT_SECONDS" \
    "$MOONHUB_SSH_READ_MAX_SECONDS" "$ssh_port" "$tmp/key" "$tmp/known_hosts" "${compose[@]}"
done

# Revocation must also reject a new channel on an already authenticated connection.
ssh "${ssh_opts[@]}" -M -S "$tmp/control" -fN git@127.0.0.1
curl --fail --silent --show-error -b "$tmp/cookies" "$http$revoke_path" > "$tmp/settings"
csrf=$(settings_value csrf < "$tmp/settings")
status=$(curl --silent --show-error --output "$tmp/response" --write-out '%{http_code}' \
  -b "$tmp/cookies" --data-urlencode "csrf_token=$csrf" "$http$revoke_path")
test "$status" = 303
if ssh "${ssh_opts[@]}" -S "$tmp/control" git@127.0.0.1 "git-upload-pack 'root/demo.git'" > "$tmp/denied" 2>&1; then
  printf '%s\n' 'Revoked key opened a new channel on an existing connection' >&2
  exit 1
fi
if git ls-remote "$url" > "$tmp/denied" 2>&1; then
  printf '%s\n' 'Revoked key authenticated a new connection' >&2
  exit 1
fi
curl --fail --silent --show-error "$http/-/oidc/jwks" > "$tmp/oidc-jwks-after"
cmp "$tmp/oidc-jwks" "$tmp/oidc-jwks-after"
printf '%s\n' 'Docker SSH smoke test passed: web key management, team repositories, SSH import, host verification, retry, refs, persistence, revocation.'
