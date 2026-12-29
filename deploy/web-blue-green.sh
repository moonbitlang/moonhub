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

check_web_bridge_owner() {
  local owner
  owner=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.oneoff"}} {{index .Config.Labels "com.docker.compose.service"}}' "$1") || return 1
  [ "$owner" = "$PROJECT True web" ] || {
    printf 'Unexpected Web bridge container: %s\n' "$1" >&2; return 1;
  }
}

start_web_bridge() {
  local bridge=$1 image=$2
  if docker container inspect "$bridge" >/dev/null 2>&1; then
    check_web_bridge_owner "$bridge" &&
      [ "$(docker inspect -f '{{.Image}}' "$bridge")" = "$image" ] &&
      docker update --restart unless-stopped "$bridge" >/dev/null &&
      docker start "$bridge" >/dev/null || return 1
  else
    MOONHUB_IMAGE="$image" "${compose[@]}" run --detach --no-deps --pull never --name "$bridge" \
      --publish "127.0.0.1:$MOONHUB_WEB_BRIDGE_PORT:8080" web &&
      docker update --restart unless-stopped "$bridge" >/dev/null || return 1
  fi
  verify_web_image "$bridge" "$image" && verify_oidc "$bridge" && verify_web_storage "$bridge"
}

remove_web_bridge() {
  local bridge=$1
  # An interrupted compose run can leave a stopped bridge behind.
  if docker container inspect "$bridge" >/dev/null 2>&1; then
    check_web_bridge_owner "$bridge" && docker stop "$bridge" >/dev/null && docker rm "$bridge" >/dev/null || return 1
  fi
}

recover_web_rollout() {
  local previous candidate current bridge=$PROJECT-web-bridge primary=$PROJECT-web-1
  read_web_rollout || return 1
  current=$(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$primary" 2>/dev/null) || current=''
  if [ "$current" != "$previous healthy" ]; then
    # Recreate the old primary while the bridge continues serving requests.
    if ! start_web_bridge "$bridge" "$candidate" || ! web_route switch bridge; then
      current=$(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$primary" 2>/dev/null) || current=''
      if [[ "$current" == *' healthy' ]]; then
        # Keep the working primary available until a retry can restore the old image.
        web_route switch primary || return 1
        return 1
      fi
      # A drain timeout alone is not evidence that the bridge cannot serve.
      if [ "$(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$bridge" 2>/dev/null)" = "$candidate healthy" ]; then
        return 1
      fi
      # Neither endpoint is healthy. Recover the primary directly.
    fi
    start_primary_web "$previous" || return 1
  fi
  web_route switch primary || return 1
  finish_web_rollout || return 1
  printf 'Restored the previous Web image and upstream.\n'
}

finish_web_rollout() {
  if [ -f "$WEB_ROLLBACK" ]; then
    local previous candidate
    read_web_rollout || return 1
    remove_web_bridge "$PROJECT-web-bridge" && rm -- "$WEB_ROLLBACK" || return 1
  fi
}

storage_credentials_digest() (
  cd -- "$STORAGE_AWS_DIR" || return 1
  # Pin regular files in the shared credential bind, including credential_process helpers.
  local unsupported
  unsupported=$(find . ! -type d ! -type f -print -quit) || return 1
  if [ -n "$unsupported" ]; then
    printf 'Storage credentials must not contain symlinks or special files.\n' >&2; return 1
  fi
  find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum --
)

web_settings_digest() {
  {
    MOONHUB_IMAGE="$1" "${compose[@]}" config --format json &&
      sha256sum -- "$MOONHUB_POSTGRES_CONFIG_DIR/postgres.json" "$ROOT_PASSWORD_FILE" &&
      { [ ! -f "$MOONHUB_POSTGRES_CONFIG_DIR/root.crt" ] || sha256sum -- "$MOONHUB_POSTGRES_CONFIG_DIR/root.crt"; } &&
      { [ -z "$OIDC_FILE" ] || sha256sum -- "$OIDC_FILE"; } &&
      { [ -z "$STORAGE_FILE" ] || sha256sum -- "$STORAGE_FILE"; } &&
      { [ -z "$STORAGE_AWS_DIR" ] || storage_credentials_digest; } &&
      printf '%s\n' "$MOONHUB_SERVER" "$MOONHUB_WEB_BRIDGE_PORT" "$MOONHUB_NGINX_WEB_UPSTREAM_FILE"
  } | sha256sum | cut -d ' ' -f 1
}

read_web_rollout() {
  local revision settings extra digest
  read -r previous candidate revision settings extra < "$WEB_ROLLBACK" &&
    [[ "$previous" =~ ^sha256:[a-f0-9]{64}$ && "$candidate" =~ ^sha256:[a-f0-9]{64}$ &&
      "$settings" =~ ^[a-f0-9]{64}$ && "$revision" = "$RECOVERY_TOOL_REVISION" && -z "$extra" ]] || {
    printf 'Invalid Web rollback receipt: %s\n' "$WEB_ROLLBACK" >&2; return 1;
  }
  digest=$(web_settings_digest "$previous") && [ "$digest" = "$settings" ] || {
    printf 'Restore the Compose and mounted configuration used by the interrupted Web rollout before recovery.\n' >&2; return 1;
  }
}

validate_web_rollout_inputs() {
  : "${MOONHUB_NGINX_WEB_UPSTREAM_FILE:?Set the managed Nginx upstream file}"
  : "${MOONHUB_HTTP_PORT:?Set the primary Web port}" "${MOONHUB_WEB_BRIDGE_PORT:?Set the bridge Web port}"
  [[ "${MOONHUB_HTTP_BIND:-127.0.0.1}" = 127.0.0.1 ]] || {
    printf 'Blue-green Web deployment requires a loopback primary port.\n' >&2; return 1;
  }
}

verify_web_storage() {
  [ -n "$STORAGE_FILE" ] || return 0
  docker exec -i --user git "$1" cmp -s /run/secrets/blob_storage - < "$STORAGE_FILE" || {
    printf 'Web blob storage settings differ from the configured file. Use the drained upgrade.\n' >&2; return 1;
  }
}

check_web_rollout() {
  local primary=$PROJECT-web-1 ssh=$PROJECT-ssh-1 container installed configured running expected
  validate_web_rollout_inputs
  installed=$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$primary")
  local schedule_epoch=moonhub_server/web/schedule_epoch.mbt
  if ! [[ "$installed" =~ ^[a-f0-9]{40}$ ]] ||
    ! git cat-file -e "$installed:$schedule_epoch" 2>/dev/null ||
    ! git diff --quiet "$installed" "$RECOVERY_TOOL_REVISION" -- "$schedule_epoch" moonhub_server/web/server.mbt \
      moonhub_server/pipeline/scheduled_runs.mbt; then
    printf 'Install matching Web scheduler handoff support with a drained upgrade first.\n' >&2; return 1
  fi
  build_images
  validate_storage
  verify_web_storage "$primary"
  if [ -n "$STORAGE_AWS_DIR" ]; then storage_credentials_digest > /dev/null; fi
  validate_oidc
  if [ -n "$OIDC_FILE" ]; then
    docker exec -i "$primary" cmp -s /run/moonhub/workflow-oidc.json - < "$OIDC_FILE" &&
      verify_oidc "$primary" || {
      printf 'Running Web OIDC configuration differs from the staged configuration. Use the drained upgrade.\n' >&2; return 1;
    }
  fi
  web_route verify primary
  for container in "$primary" "$ssh"; do
    installed=$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$container")
    [[ "$installed" =~ ^[a-f0-9]{40}$ ]] && git merge-base --is-ancestor "$installed" "$RECOVERY_TOOL_REVISION" || {
      printf 'A blue-green rollout needs an identified ancestor image for %s.\n' "$container" >&2; return 1;
    }
    git diff --quiet "$installed" "$RECOVERY_TOOL_REVISION" -- db moonhub_server/database/schema.mbt \
      moonhub_server/database/db_driver.mbt moonhub_server/repository/locks.mbt moonhub_server/repository/ref_events.mbt \
      moonhub_server/gitops/operations.mbt moonhub_io/filelock moonhub_runner_protocol \
      moonhub_server/storage moonhub_server/pipeline/results moonhub_server/releases \
      moonhub_server/database/releases moonhub_server/database/pipeline \
      compose.yaml 'deploy/compose.*.yaml' deploy/entrypoint.sh Dockerfile || {
      printf 'Use the drained upgrade for compatibility-sensitive changes since %s (%s).\n' "$installed" "$container" >&2; return 1;
    }
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$container")" = healthy ] || return 1
  done
  validate_upgrade blue-green
  # Recovery reuses this Compose configuration. Refuse operator config drift.
  configured=$(docker inspect -f '{{.Config.Image}}' "$primary")
  running=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$primary")
  expected=$(MOONHUB_IMAGE="$configured" "${compose[@]}" config --hash web)
  [ "$expected" = "web $running" ] && [[ "$running" =~ ^[a-f0-9]{64}$ ]] || {
    printf 'Running Web Compose settings differ from the rollout settings.\n' >&2; return 1;
  }
}

web_blue_green() {
  local primary=$PROJECT-web-1 bridge=$PROJECT-web-bridge previous candidate settings
  if [ -f "$WEB_ROLLBACK" ]; then
    validate_web_rollout_inputs
    recover_web_rollout || return 1
  fi
  if docker container inspect "$bridge" >/dev/null 2>&1; then
    web_route switch primary
    remove_web_bridge "$bridge"
  fi
  check_web_rollout
  previous=$(docker inspect -f '{{.Image}}' "$primary")
  [[ "$previous" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  candidate=$(docker image inspect -f '{{.Id}}' "$RUNTIME_IMAGE")
  [[ "$candidate" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  [ "$previous" != "$candidate" ] || return 0
  settings=$(web_settings_digest "$previous")
  printf '%s %s %s %s\n' "$previous" "$candidate" "$RECOVERY_TOOL_REVISION" "$settings" |
    python3 "$ROOT/deploy/production-image-release.py" durable-text --output "$WEB_ROLLBACK"
  if ! {
    start_web_bridge "$bridge" "$candidate" &&
      [ "$(web_settings_digest "$previous")" = "$settings" ] &&
      web_route switch bridge &&
      start_primary_web "$candidate" && verify_oidc "$primary" && verify_web_storage "$primary" &&
      [ "$(web_settings_digest "$previous")" = "$settings" ] &&
      web_route switch primary &&
      curl --fail --silent --show-error --max-time 10 --output /dev/null "$MOONHUB_SERVER/-/login";
  }; then
    recover_web_rollout || printf 'Web rollout recovery needs attention: %s\n' "$WEB_ROLLBACK" >&2
    return 1
  fi
  if [ "${MOONHUB_WEB_DEFER_FINALIZE:-0}" != 1 ]; then finish_web_rollout; fi
  printf 'Blue-green Web cutover verified: %s\n' "$candidate"
}
