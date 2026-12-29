#!/usr/bin/env bash
set -euo pipefail
mode=${1:?Expected check or publish}
baseline=${2:?Expected the previous release SHA}
[[ "$mode" == check || "$mode" == publish ]]
[[ "$baseline" =~ ^[0-9a-f]{40}$ ]]
export -n MOONCAKES_CREDENTIALS
test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
git cat-file -e "$baseline^{commit}"

stage=$(mktemp -d "$RUNNER_TEMP/mooncakes-release.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
export MOON_HOME="$stage/moon"
export PATH="$MOON_HOME/bin:$PATH"
version=$(sed -n 's/^ARG MOONBIT_VERSION=//p' deploy/base.Dockerfile)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?\+[A-Za-z0-9-]+$ ]]
sh deploy/install-moonbit.sh "$version"
actual=$(moonc -v)
test "${actual%% *}" = "v$version"

mkdir "$stage/source"
git archive "$GITHUB_SHA" | tar -x -C "$stage/source"
cd "$stage/source"
module_list=$(node -p "Object.keys(require('./scripts/workspace-modules.cjs').published).join(' ')")
read -ra modules <<< "$module_list"
directories=()
for module in "${modules[@]}"; do
  if [[ "$module" == cli ]]; then directories+=(moonhub); else directories+=("moonhub_$module"); fi
done
ready_modules=()
changed_modules=()
for i in "${!modules[@]}"; do
  module=${modules[i]}
  directory=${directories[i]}
  manifest=$directory/moon.mod
  entry=$(git -C "$GITHUB_WORKSPACE" ls-tree "$baseline" -- "$manifest")
  if [[ -n "$entry" ]]; then
    git -C "$GITHUB_WORKSPACE" show "$baseline:$manifest" > "$stage/baseline"
  elif [[ "$module" == cli ]]; then
    git -C "$GITHUB_WORKSPACE" show "$baseline:moon.mod" > "$stage/baseline"
  else
    printf 'name = "hackwaly/%s"\nversion = "0.0.0"\n' "$directory" > "$stage/baseline"
  fi
  : > "$stage/decision"
  GITHUB_OUTPUT="$stage/decision" MOONHUB_MODULE=$module \
    node scripts/check-mooncakes-version.cjs --detect-bump "$stage/baseline"
  if grep -q '=true$' "$stage/decision"; then
    changed_modules+=("$i")
  fi
done
if (( ${#changed_modules[@]} > 0 )); then
  moon update
  for i in "${changed_modules[@]}"; do
    : > "$stage/decision"
    GITHUB_OUTPUT="$stage/decision" MOONHUB_MODULE=${modules[i]} \
      node scripts/check-mooncakes-version.cjs --prepare-publish
    if grep -q '=true$' "$stage/decision"; then
      ready_modules+=("${directories[i]}")
    fi
  done
fi

skill_path=skills/moonhub.version
entry=$(git -C "$GITHUB_WORKSPACE" ls-tree "$baseline" -- "$skill_path")
: > "$stage/baseline"
if [[ -n "$entry" ]]; then
  git -C "$GITHUB_WORKSPACE" show "$baseline:$skill_path" > "$stage/baseline"
fi
: > "$stage/decision"
GITHUB_OUTPUT="$stage/decision" node scripts/check-mooncakes-skill-version.cjs --detect-bump "$stage/baseline"
skill_pending=false
moonx moonbit-community/skills list --json > "$stage/registry"
: > "$stage/decision"
GITHUB_OUTPUT="$stage/decision" node scripts/check-mooncakes-skill-version.cjs --check-registry "$stage/registry"
if grep -q '^already_published=true$' "$stage/decision"; then
  skill_version=$(cat "$skill_path")
  moonx moonbit-community/skills download "hackwaly/moonhub@$skill_version" --extract "$stage/published-skill"
  diff -ru skills/moonhub "$stage/published-skill"
elif grep -q '^publish=true$' "$stage/decision"; then
  # Recover a skill that is missing from the registry even if its version is unchanged.
  skill_pending=true
fi

if [[ "$mode" == check ]]; then
  if (( ${#ready_modules[@]} > 0 )); then
    node scripts/check-mooncakes-packages.cjs "$stage" "${ready_modules[@]}"
  fi
  exit 0
fi
if (( ${#ready_modules[@]} == 0 )) && [[ "$skill_pending" == false ]]; then
  exit 0
fi
: "${MOONCAKES_CREDENTIALS:?Set MOONCAKES_CREDENTIALS in the production environment}"
umask 077
printf '%s' "$MOONCAKES_CREDENTIALS" > "$MOON_HOME/credentials.json"
unset MOONCAKES_CREDENTIALS
for directory in "${ready_modules[@]}"; do
  moon -C "$directory" publish
  if [[ "$directory" != moonhub ]]; then
    moon update
  fi
done
if [[ "$skill_pending" == true ]]; then
  moonx moonbit-community/skills --moon-home "$MOON_HOME" publish skills/moonhub --version "$(cat "$skill_path")"
fi
