#!/usr/bin/env bash
# Installed root-owned on moonhub-web; invoked only by the scoped SSM document.
set -Eeuo pipefail
umask 077
[[ $# -ge 1 && $# -le 2 && $1 =~ ^[0-9a-f]{40}$ ]] || { printf 'Expected a full commit SHA.\n' >&2; exit 2; }
revision=$1
shift
if [ "$#" = 1 ]; then
  [[ "$1" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || { printf 'Invalid release image set.\n' >&2; exit 2; }
fi
exec 9>/run/lock/moonhub-github-deploy.lock
flock -w 3600 9
mkdir -p /var/log/moonhub
log=$(mktemp /var/log/moonhub/deploy-"$revision".XXXXXX)
# SSM only returns the first 24 KB. Keep the full build log on the host and
# return its tail, including the final verification marker, to Actions.
exec 3>&1
trap 'result=$?; tail -c 16000 "$log" >&3; printf "\nDeployment log: %s\n" "$log" >&3; exit "$result"' EXIT
exec >"$log" 2>&1
cd /srv/moonhub/source
[ -z "$(git status --porcelain --untracked-files=normal)" ] || { printf 'Refusing dirty source checkout.\n' >&2; exit 1; }
[ "$(git remote get-url origin)" = git@github.com:moonbitlang/moonhub.git ] || { printf 'Unexpected production origin.\n' >&2; exit 1; }
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND='ssh -F /dev/null -i /etc/moonhub/github_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/moonhub/github_known_hosts'
branch=production
if git ls-remote --exit-code origin refs/heads/production >/dev/null; then
  :
else
  status=$?
  [ "$status" = 2 ] || exit "$status"
  branch=master
fi
git fetch --no-tags origin "refs/heads/$branch:refs/remotes/origin/$branch"
if [ "$(git rev-parse "refs/remotes/origin/$branch")" != "$revision" ]; then
  printf 'MOONHUB_DEPLOY_SKIPPED:%s (%s has advanced)\n' "$revision" "$branch"
  exit 0
fi
git merge-base --is-ancestor HEAD "$revision" || { printf 'Refusing a non-fast-forward production update.\n' >&2; exit 1; }
if git show-ref --verify --quiet "refs/heads/$branch"; then
  git switch "$branch"
else
  git switch -c "$branch"
fi
git merge --ff-only "$revision"
set -a
. deploy/production.env
set +a
# Prepare images for the checked revision, then let active tasks finish before
# the switch. The production script still checks atomically when pausing claims.
if [ "$#" = 1 ]; then
  ./deploy/production.sh pull-release "$1"
else
  ./deploy/production.sh build
fi
deadline=$((SECONDS + 1200))
while :; do
  active=$(docker exec -i --user git "$MOONHUB_COMPOSE_PROJECT_NAME-web-1" node --no-warnings - < deploy/active-attempts.cjs)
  [[ "$active" =~ ^[0-9]+$ ]] || { printf 'Invalid active attempt count.\n' >&2; exit 1; }
  [ "$active" -ne 0 ] || break
  [ "$SECONDS" -lt "$deadline" ] || { printf 'Timed out waiting for active pipeline attempts.\n' >&2; exit 1; }
  printf 'Waiting for %s active pipeline attempts before switching.\n' "$active"
  sleep 15
done
./deploy/production.sh upgrade "$@"
./deploy/production.sh status "$@"
# Verify both application roles use images built from this exact commit.
if [ "$#" = 1 ]; then
  expected_image=$(docker image inspect --format '{{.Id}}' "moonhub:${revision:0:12}-ci-$1")
fi
for service in web ssh; do
  container=$MOONHUB_COMPOSE_PROJECT_NAME-$service-1
  [ "$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$container")" = "$revision" ]
  if [ "$#" = 1 ]; then
    [ "$(docker inspect --format '{{.Image}}' "$container")" = "$expected_image" ]
  fi
  [ "$(docker inspect --format '{{.State.Health.Status}}' "$container")" = healthy ]
done
[ "$(systemctl is-active moonhub-runner-controller.service)" = active ]
curl --fail --silent --show-error --output /dev/null "${MOONHUB_SERVER:?}/-/login"
printf 'MOONHUB_DEPLOY_OK:%s\n' "$revision"
