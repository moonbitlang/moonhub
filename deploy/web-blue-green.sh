# Sourced by deploy.sh after loading Compose and taking the deployment lock.
web_route() {
  python3 "$ROOT/deploy/nginx-web-switch.py" "$@"
}

verify_web_image() {
  local container=$1 image=$2 deadline=$((SECONDS + WAIT_TIMEOUT))
  while :; do
    if [ "$(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$container" 2>/dev/null)" = "$image healthy" ]; then
      return 0
    fi
    [ "$SECONDS" -lt "$deadline" ] || {
      printf 'Web container %s did not become healthy with the expected image.\n' "$container" >&2
      return 1
    }
    sleep 2
  done
}

start_primary_web() {
  local image=$1
  MOONHUB_IMAGE="$image" "${compose[@]}" up -d --no-deps --no-build --pull never \
    --force-recreate --wait --wait-timeout "$WAIT_TIMEOUT" web && verify_web_image "$PROJECT-web-1" "$image"
}

remove_web_bridge() {
  local bridge=$1 owner
  # An interrupted compose run can leave a stopped bridge behind.
  if docker container inspect "$bridge" >/dev/null 2>&1; then
    owner=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.oneoff"}}' "$bridge") || return 1
    [ "$owner" = "$PROJECT True" ] || {
      printf 'Unexpected Web bridge container: %s\n' "$bridge" >&2; return 1;
    }
    docker stop "$bridge" >/dev/null && docker rm "$bridge" >/dev/null || return 1
  fi
}

recover_web_rollout() {
  local previous candidate bridge=$PROJECT-web-bridge
  read -r previous candidate < "$WEB_ROLLBACK" &&
    [[ "$previous" =~ ^sha256:[a-f0-9]{64}$ && "$candidate" =~ ^sha256:[a-f0-9]{64}$ ]] || {
      printf 'Invalid Web rollback receipt: %s\n' "$WEB_ROLLBACK" >&2; return 1;
    }
  if [ "$(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$PROJECT-web-1" 2>/dev/null)" != "$previous healthy" ]; then
    # Recreate the old primary while the bridge continues serving requests.
    verify_web_image "$bridge" "$candidate" && web_route switch bridge && start_primary_web "$previous" || return 1
  fi
  web_route switch primary || return 1
  rm -- "$WEB_ROLLBACK" || return 1
  remove_web_bridge "$bridge" || return 1
  printf 'Restored the previous Web image and upstream.\n'
}

web_blue_green() {
  local primary=$PROJECT-web-1 bridge=$PROJECT-web-bridge previous configured running expected candidate installed
  : "${MOONHUB_NGINX_WEB_UPSTREAM_FILE:?Set the managed Nginx upstream file}"
  : "${MOONHUB_HTTP_PORT:?Set the primary Web port}" "${MOONHUB_WEB_BRIDGE_PORT:?Set the bridge Web port}"
  [[ "${MOONHUB_HTTP_BIND:-127.0.0.1}" = 127.0.0.1 ]] || {
    printf 'Blue-green Web deployment requires a loopback primary port.\n' >&2; return 1;
  }
  build_images
  validate_oidc
  validate_storage
  if [ -f "$WEB_ROLLBACK" ]; then recover_web_rollout || return 1; fi
  web_route verify primary
  if docker container inspect "$bridge" >/dev/null 2>&1; then
    web_route switch primary
    remove_web_bridge "$bridge"
  fi
  installed=$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$primary")
  [[ "$installed" =~ ^[a-f0-9]{40}$ ]] && git merge-base --is-ancestor "$installed" "$RECOVERY_TOOL_REVISION" || {
    printf 'A blue-green rollout needs an identified ancestor Web image.\n' >&2; return 1;
  }
  git diff --quiet "$installed" "$RECOVERY_TOOL_REVISION" -- db moonhub_server/database/schema.mbt \
    moonhub_server/repository/locks.mbt moonhub_runner_protocol compose.yaml 'deploy/compose.*.yaml' deploy/entrypoint.sh || {
    printf 'Use the drained upgrade for changes to schema, repository locks, runner protocol or container startup settings.\n' >&2; return 1;
  }
  validate_upgrade existing
  previous=$(docker inspect -f '{{.Image}}' "$primary")
  [[ "$previous" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  candidate=$(docker image inspect -f '{{.Id}}' "$RUNTIME_IMAGE")
  [[ "$candidate" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  verify_web_image "$primary" "$previous"
  # Recovery reuses this Compose configuration. Refuse operator config drift.
  configured=$(docker inspect -f '{{.Config.Image}}' "$primary")
  running=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$primary")
  expected=$(MOONHUB_IMAGE="$configured" "${compose[@]}" config --hash web)
  [ "$expected" = "web $running" ] && [[ "$running" =~ ^[a-f0-9]{64}$ ]] || {
    printf 'Running Web Compose settings differ from the rollout settings.\n' >&2; return 1;
  }
  [ "$previous" != "$candidate" ] || return 0
  printf '%s %s\n' "$previous" "$candidate" > "$WEB_ROLLBACK.tmp"
  mv -f -- "$WEB_ROLLBACK.tmp" "$WEB_ROLLBACK"
  if ! {
    "${compose[@]}" run --detach --no-deps --pull never --name "$bridge" \
      --publish "127.0.0.1:$MOONHUB_WEB_BRIDGE_PORT:8080" web &&
      verify_web_image "$bridge" "$candidate" && verify_oidc "$bridge" &&
      web_route switch bridge &&
      start_primary_web "$candidate" && verify_oidc "$primary" &&
      web_route switch primary &&
      curl --fail --silent --show-error --max-time 10 --output /dev/null "$MOONHUB_SERVER/-/login";
  }; then
    recover_web_rollout || printf 'Web rollout recovery needs attention: %s\n' "$WEB_ROLLBACK" >&2
    return 1
  fi
  rm -- "$WEB_ROLLBACK"
  remove_web_bridge "$bridge"
  printf 'Blue-green Web deployment verified: %s\n' "$candidate"
}
