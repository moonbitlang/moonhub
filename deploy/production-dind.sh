# Sourced by production.sh. A private policy is the only source of image ownership.
DIND_SERVICE=${MOONHUB_DIND_CONTROLLER_SERVICE:-moonhub-dind-controller.service}
DIND_UNIT=/etc/systemd/system/$DIND_SERVICE
DIND_ENABLED=0
DIND_UPDATE=1
[ "${MOONHUB_SKIP_DIND_UPDATE:-0}" != 1 ] || DIND_UPDATE=0
DIND_KEEP_PAUSED=0
DIND_VERIFIED=0
DIND_PREVIOUS_CONTROLLER=''
DIND_PROVIDER_ID=''
DIND_BACKUP=''
discover_dind() {
  [[ "$DIND_SERVICE" =~ ^[a-zA-Z0-9_-]+\.service$ ]] || return 1
  if ! systemctl cat "$DIND_SERVICE" >/dev/null 2>&1; then return; fi
  [ -f "$DIND_UNIT" ] && [ -z "$(systemctl show "$DIND_SERVICE" -p DropInPaths --value)" ] || {
    printf 'Local Docker controller needs one managed unit without drop-ins: %s\n' "$DIND_UNIT" >&2; return 1;
  }
  local metadata
  metadata=$(python3 "$ROOT/deploy/controller-unit.py" --docker-inspect "$DIND_UNIT")
  [ "$(jq -r .server <<< "$metadata")" = "$MOONHUB_SERVER" ] || {
    printf 'Local Docker controller belongs to another server.\n' >&2; return 1;
  }
  DIND_NAME=$(jq -r .name <<< "$metadata")
  DIND_BINARY=$(jq -r .binary <<< "$metadata")
  DIND_SOCKET=$(jq -r .docker_host <<< "$metadata")
  DIND_STATE=$(jq -r .state_dir <<< "$metadata")
  DIND_STARTUP_IMAGE=$(jq -r .runner_image <<< "$metadata")
  DIND_START_TIMEOUT=${MOONHUB_DIND_START_TIMEOUT:-180}
  [[ "$DIND_START_TIMEOUT" =~ ^[0-9]+$ ]] && [ "$DIND_START_TIMEOUT" -le 600 ] || return 1
  DIND_EXPECTED_UNIT=$(sha256sum "$DIND_UNIT" | cut -d ' ' -f 1)
  DIND_EXPECTED_BINARY=$(sha256sum "$DIND_BINARY" | cut -d ' ' -f 1)
  DIND_ENABLED=1
}
dind_state() {
  docker exec -i --user git "$PROJECT-web-1" node --no-warnings - "$1" "$DIND_NAME" "${2:-}" "${3:-}" < "$ROOT/deploy/production-dind-state.cjs"
}
dind_provider_id() {
  jq -er --arg name "$DIND_NAME" --argjson format "$1" '
    select(.format == $format and .before.name == $name and .before.mode == "docker")
    | .before.id | strings | select(test("^[1-9][0-9]*$"))'
}
preflight_dind() {
  [ -z "$DIND_PREFLIGHT" ] || return 0
  discover_dind
  if [ "$DIND_UPDATE" = 0 ]; then
    if [ "$DIND_ENABLED" = 1 ] && [ -f "$DIND_STATE/pending-release.json" ]; then
      recover_dind
    fi
    return 0
  fi
  if [ "$DIND_ENABLED" = 0 ]; then
    [ "${MOONHUB_RUNNER_RELEASE_PREPARED:-}" != 1 ] || {
      printf 'The runner release requires the production DinD controller.\n' >&2
      return 1
    }
    return 0
  fi
  # Recover an interrupted transaction before capturing another release's baseline.
  if [ -f "$DIND_STATE/pending-release.json" ]; then
    recover_dind
    discover_dind
  fi
  local policy
  policy=$(python3 "$ROOT/deploy/production-dind-release.py" policy --policy "${MOONHUB_DIND_ENVIRONMENTS_FILE:-}")
  DIND_PREFLIGHT=$(mktemp /tmp/moonhub-dind-preflight.XXXXXX)
  dind_state preflight "$policy" > "$DIND_PREFLIGHT"
  DIND_PROVIDER_ID=$(dind_provider_id 1 < "$DIND_PREFLIGHT")
  if [ "${MOONHUB_RUNNER_RELEASE_PREPARED:-}" = 1 ]; then
    jq -e '. as $p | any(.before.environments[]; .is_default == 1 and (.id as $id | $p.managed | index($id) != null))' \
      "$DIND_PREFLIGHT" >/dev/null || {
      printf 'Manage the production DinD default in MOONHUB_DIND_ENVIRONMENTS_FILE before releasing.\n' >&2
      return 1
    }
  fi
}
dind_policy_matches() {
  local current expected
  current=$(python3 "$ROOT/deploy/production-dind-release.py" policy --policy "${MOONHUB_DIND_ENVIRONMENTS_FILE:-}" | jq -Sc .) || return 1
  expected=$(jq -Sc .policy "$1") || return 1
  [ "$current" = "$expected" ] || { printf 'DinD ownership policy changed; inspect recovery journal: %s\n' "$1" >&2; return 1; }
}
dind_image_retention() {
  local operation=$1 startup=$2
  shift 2
  local repositories=(--repository "$MOONHUB_ECR_REPOSITORY")
  if [ -n "${MOONHUB_RELEASE_ECR_PREFIX:-}" ]; then
    repositories+=(--repository "$MOONHUB_RELEASE_ECR_PREFIX/runner")
  fi
  dind_state inventory > "$CONTROLLER_STAGE/dind-inventory.json" || return 1
  python3 "$ROOT/deploy/production-dind-images.py" "$operation" \
    --socket "$DIND_SOCKET" --inventory "$CONTROLLER_STAGE/dind-inventory.json" \
    --current-release "$DIND_STATE/current-release.json" --startup "$startup" "${repositories[@]}" "$@"
}
prepare_dind() {
  [ "$DIND_ENABLED" = 1 ] || return 0
  local expected
  expected=$(jq -er '.variants[] | select(.selector=="debian-12") | .runner_sha256' "$DIND_MANIFEST")
  [ "$(sha256sum "$CONTROLLER_STAGE/moonhub-runner" | cut -d ' ' -f 1)" = "$expected" ] || {
    printf 'Controller binary differs from the Debian release image.\n' >&2; return 1;
  }
  python3 "$ROOT/deploy/production-dind-release.py" journal --preflight "$DIND_PREFLIGHT" --manifest "$DIND_MANIFEST" --output "$CONTROLLER_STAGE/dind-journal.json"
  DIND_TARGET_IMAGE=$(jq -r .after.config.runner_image "$CONTROLLER_STAGE/dind-journal.json")
  python3 "$ROOT/deploy/controller-unit.py" --docker-render "$DIND_UNIT" "$DIND_TARGET_IMAGE" > "$CONTROLLER_STAGE/dind.service"
  dind_image_retention prepare "$DIND_STARTUP_IMAGE" \
    --switch-journal "$CONTROLLER_STAGE/dind-journal.json" --manifest "$DIND_MANIFEST"
  while IFS= read -r image; do
    if ! docker -H "$DIND_SOCKET" image inspect "$image" >/dev/null 2>&1; then
      release_auth "${image%%/*}"
      docker --config "$IMAGE_AUTH_DIR" -H "$DIND_SOCKET" pull "$image"
    fi
  done < <(jq -r '.variants[].image' "$DIND_MANIFEST")
  python3 "$ROOT/deploy/production-dind-release.py" verify --manifest "$DIND_MANIFEST" --socket "$DIND_SOCKET"
  # Local disposable services and credentials live inside each acceptance container.
  while IFS= read -r variant; do
    python3 "$ROOT/scripts/managed-image-acceptance.py" --socket "$DIND_SOCKET" \
      --image "$(jq -r .image <<< "$variant")" --selector "$(jq -r .selector <<< "$variant")"
  done < <(jq -c '.variants[]' "$DIND_MANIFEST")
}
stop_dind() {
  [ "$DIND_ENABLED" = 1 ] || return 0
  DIND_BACKUP=$backup/dind
  mkdir -m 700 "$DIND_BACKUP"
  if [ "$(sha256sum "$DIND_UNIT" | cut -d ' ' -f 1)" != "$DIND_EXPECTED_UNIT" ] || [ "$(sha256sum "$DIND_BINARY" | cut -d ' ' -f 1)" != "$DIND_EXPECTED_BINARY" ]; then
    DIND_KEEP_PAUSED=1
    printf 'Controller unit or binary changed after preflight; DinD remains paused.\n' | tee "$DIND_BACKUP/bootstrap-conflict.log" >&2
    return 1
  fi
  cp -p "$DIND_UNIT" "$DIND_BACKUP/controller.service"
  cp -p "$DIND_BINARY" "$DIND_BACKUP/moonhub-runner"
  cp -a "$DIND_STATE" "$DIND_BACKUP/state"
  cp "$CONTROLLER_STAGE/dind-journal.json" "$DIND_BACKUP/journal.json"
  cp "$CONTROLLER_STAGE/moonhub-runner" "$DIND_BACKUP/candidate-runner"
  cp "$CONTROLLER_STAGE/dind.service" "$DIND_BACKUP/candidate.service"
  python3 "$ROOT/deploy/production-dind-release.py" sync-recovery --context "$DIND_BACKUP"
  # Persist a recovery pointer before stopping the previous controller or changing bindings.
  jq -n --arg backup "$DIND_BACKUP" --arg provider_state "$PROVIDER_STATE_FILE" \
    '{format:1,backup:$backup,provider_state:$provider_state}' | \
    python3 "$ROOT/deploy/production-dind-release.py" durable --output "$DIND_STATE/pending-release.json"
  DIND_KEEP_PAUSED=1
  systemctl stop "$DIND_SERVICE"
  [ -z "$(docker -H "$DIND_SOCKET" ps -aq --filter 'name=^moonhub-pipeline-')" ] || {
    printf 'Local Docker task containers remain; recovery must wait for cleanup.\n' >&2; return 1;
  }
  DIND_PREVIOUS_CONTROLLER=$(dind_state retire "$DIND_PROVIDER_ID")
}
install_dind() {
  [ "$DIND_ENABLED" = 1 ] || return 0
  dind_policy_matches "$DIND_BACKUP/journal.json"
  dind_state switch-release "$(cat "$DIND_BACKUP/journal.json")"
  install -m 755 "$CONTROLLER_STAGE/moonhub-runner" "$DIND_BINARY.new"
  mv "$DIND_BINARY.new" "$DIND_BINARY"
  install -m 644 "$CONTROLLER_STAGE/dind.service" "$DIND_UNIT.new"
  mv "$DIND_UNIT.new" "$DIND_UNIT"
  systemctl daemon-reload
}
verify_dind() {
  cmp -s "$CONTROLLER_STAGE/moonhub-runner" "$DIND_BINARY" || return 1
  cmp -s "$CONTROLLER_STAGE/dind.service" "$DIND_UNIT" || return 1
  systemctl is-active --quiet "$DIND_SERVICE" || return 1
  dind_state verify-release "$(cat "$DIND_BACKUP/journal.json")" "$DIND_PREVIOUS_CONTROLLER"
}
start_dind() {
  [ "$DIND_ENABLED" = 1 ] || return 0
  systemctl start "$DIND_SERVICE"
  local deadline=$((SECONDS + DIND_START_TIMEOUT))
  until verify_dind > "$DIND_BACKUP/verification.log" 2>&1; do
    if [ "$SECONDS" -ge "$deadline" ]; then cat "$DIND_BACKUP/verification.log" >&2; return 1; fi
    sleep 5
  done
  python3 "$ROOT/deploy/production-dind-release.py" verify --manifest "$DIND_MANIFEST" --socket "$DIND_SOCKET"
  cat "$DIND_BACKUP/verification.log"
  cp "$DIND_BACKUP/journal.json" "$DIND_STATE/current-release.json.new"
  python3 "$ROOT/deploy/production-dind-release.py" durable --output "$DIND_STATE/current-release.json" < "$DIND_STATE/current-release.json.new"
  rm -f "$DIND_STATE/current-release.json.new"
  DIND_VERIFIED=1
}

recover_dind() {
  local pointer saved deadline image
  pointer=$(cat "$DIND_STATE/pending-release.json")
  DIND_BACKUP=$(jq -er '.backup | select(startswith("/"))' <<< "$pointer")
  saved=$(jq -er '.provider_state | select(startswith("/"))' <<< "$pointer")
  DIND_KEEP_PAUSED=1
  DIND_VERIFIED=0
  local journal
  DIND_PROVIDER_ID=''
  journal=$(cat "$DIND_BACKUP/journal.json") || return 1
  DIND_PROVIDER_ID=$(dind_provider_id 2 <<< "$journal") || return 1
  dind_state pause-recovery "$journal" || return 1
  dind_policy_matches "$DIND_BACKUP/journal.json" || return 1
  { cmp -s "$DIND_UNIT" "$DIND_BACKUP/controller.service" || cmp -s "$DIND_UNIT" "$DIND_BACKUP/candidate.service"; } || { printf 'Controller unit changed; inspect %s\n' "$DIND_BACKUP" >&2; return 1; }
  { cmp -s "$DIND_BINARY" "$DIND_BACKUP/moonhub-runner" || cmp -s "$DIND_BINARY" "$DIND_BACKUP/candidate-runner"; } || { printf 'Controller binary changed; inspect %s\n' "$DIND_BACKUP" >&2; return 1; }
  # Do not stop a controller or restore files until all journal CAS checks pass.
  dind_state recovery-check "$journal" >/dev/null || return 1
  systemctl stop "$DIND_SERVICE" || return 1
  [ -z "$(docker -H "$DIND_SOCKET" ps -aq --filter 'name=^moonhub-pipeline-')" ] || return 1
  dind_state retire "$DIND_PROVIDER_ID" >/dev/null || return 1
  dind_state restore-release "$journal" > "$DIND_BACKUP/recovered.json" || return 1
  install -m 755 "$DIND_BACKUP/moonhub-runner" "$DIND_BINARY.new" || return 1
  mv "$DIND_BINARY.new" "$DIND_BINARY" || return 1
  install -m 644 "$DIND_BACKUP/controller.service" "$DIND_UNIT.new" || return 1
  mv "$DIND_UNIT.new" "$DIND_UNIT" || return 1
  systemctl daemon-reload || return 1
  systemctl start "$DIND_SERVICE" || return 1
  deadline=$((SECONDS + DIND_START_TIMEOUT))
  until dind_state verify-recovery "$(cat "$DIND_BACKUP/recovered.json")" > "$DIND_BACKUP/recovery.log" 2>&1; do
    if [ "$SECONDS" -ge "$deadline" ]; then cat "$DIND_BACKUP/recovery.log" >&2; return 1; fi
    sleep 5
  done
  while IFS= read -r image; do docker -H "$DIND_SOCKET" image inspect "$image" >/dev/null || return 1; done < <(jq -r '[.after.config.runner_image,.after.environments[].environment.image] | unique[]' "$DIND_BACKUP/recovered.json")
  if [ -f "$DIND_BACKUP/state/current-release.json" ]; then
    jq --slurpfile recovered "$DIND_BACKUP/recovered.json" '.after=$recovered[0].after' "$DIND_BACKUP/state/current-release.json" | \
      python3 "$ROOT/deploy/production-dind-release.py" durable --output "$DIND_STATE/current-release.json" || return 1
  else
    rm -f "$DIND_STATE/current-release.json" || return 1
  fi
  # Restore each provider's original pause state only after recovery readiness.
  docker exec -i --user git "$PROJECT-web-1" node --no-warnings - restore "$(cat "$saved")" < "$ROOT/deploy/production-provider-state.cjs" || return 1
  rm -f "$DIND_STATE/pending-release.json"
  DIND_KEEP_PAUSED=0
  printf 'Recovered DinD bindings and controller; journal: %s\n' "$DIND_BACKUP"
}
verify_dind_status() {
  [ -f "$DIND_STATE/current-release.json" ] || { printf 'No verified release provenance; inspect recovery backup.\n' >&2; return 1; }
  if [ "$DIND_UPDATE" = 1 ]; then
    jq -e --arg revision "$REVISION" --arg image_set "$IMAGE_SET" \
      '.release.source_sha == $revision and ($image_set == "" or .release.image_set == $image_set)' "$DIND_STATE/current-release.json" >/dev/null || {
        printf 'Installed DinD release differs from the requested SHA or image set.\n' >&2; return 1;
      }
  else
    jq -e '.release.source_sha | test("^[a-f0-9]{40}$")' "$DIND_STATE/current-release.json" >/dev/null || {
      printf 'Installed DinD release has invalid source provenance.\n' >&2; return 1;
    }
  fi
  if [ "$DIND_UPDATE" = 1 ]; then
    python3 "$ROOT/deploy/production-dind-images.py" headroom \
      --socket "$DIND_SOCKET" || return 1
  fi
  dind_state verify-release "$(cat "$DIND_STATE/current-release.json")"
  python3 "$ROOT/deploy/production-dind-release.py" verify --manifest <(jq .release "$DIND_STATE/current-release.json") --socket "$DIND_SOCKET"
  local expected
  expected=$(jq -er '.release.variants[] | select(.selector=="debian-12") | .runner_sha256' "$DIND_STATE/current-release.json")
  [ "$(sha256sum "$DIND_BINARY" | cut -d ' ' -f 1)" = "$expected" ]
  [ "$(python3 "$ROOT/deploy/controller-unit.py" --docker-inspect "$DIND_UNIT" | jq -r .runner_image)" = "$(jq -r .after.config.runner_image "$DIND_STATE/current-release.json")" ]
  systemctl is-active --quiet "$DIND_SERVICE"
}
