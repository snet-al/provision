#!/bin/bash

PORTAINER_ADMIN_PASSWORD_CONTAINER_PATH="/run/portainer/admin_password"

portainer_admin_password_host_file() {
  if [[ -n "${PORTAINER_ADMIN_PASSWORD_FILE:-}" ]]; then
    echo "$PORTAINER_ADMIN_PASSWORD_FILE"
  elif [[ -n "${PORTAINER_ADMIN_PASSWORD:-}" ]]; then
    echo "${PORTAINER_ADMIN_PASSWORD_PATH:-/etc/provision/portainer/admin_password}"
  fi
}

ensure_portainer_admin_password_file() {
  local file="$1"

  if [[ -n "${PORTAINER_ADMIN_PASSWORD_FILE:-}" ]]; then
    if [[ ! -s "$file" ]]; then
      log_status "failed" "run_portainer" "PORTAINER_ADMIN_PASSWORD_FILE $file is missing or empty"
      return 1
    fi
    log_status "ok" "run_portainer" "admin password file $file present"
    return 0
  fi

  if [[ "${#PORTAINER_ADMIN_PASSWORD}" -lt 12 ]]; then
    log_status "failed" "run_portainer" "PORTAINER_ADMIN_PASSWORD is shorter than the 12 characters Portainer requires"
    return 1
  fi

  if [[ -f "$file" ]] && cmp -s "$file" <(printf '%s' "$PORTAINER_ADMIN_PASSWORD"); then
    log_status "ok" "run_portainer" "admin password file $file up to date"
    return 0
  fi
  if is_plan_mode; then
    log_status "changed" "run_portainer" "plan: would write admin password file $file"
    return 0
  fi

  local dir tmp_file
  dir="$(dirname "$file")"
  if ! install -d -m 700 "$dir"; then
    log_status "failed" "run_portainer" "could not create $dir"
    return 1
  fi
  tmp_file="$(umask 077 && mktemp "$dir/.admin_password.XXXXXX")" || {
    log_status "failed" "run_portainer" "could not create a temp file in $dir"
    return 1
  }
  if ! { printf '%s' "$PORTAINER_ADMIN_PASSWORD" > "$tmp_file" && chmod 600 "$tmp_file" && mv -f "$tmp_file" "$file"; }; then
    rm -f "$tmp_file"
    log_status "failed" "run_portainer" "could not write admin password file $file"
    return 1
  fi
  log_status "changed" "run_portainer" "wrote admin password file $file"
}

run_portainer() {
  log_info "Running task: portainer"
  if [[ "${ENABLE_PORTAINER:-true}" =~ ^(false|no|0)$ ]]; then
    log_status "skipped" "run_portainer" "disabled by config"
    return 0
  fi

  if ! command -v docker >/dev/null 2>&1; then
    log_status "failed" "run_portainer" "docker is required"
    return 1
  fi
  local engine_ok=true
  check_docker_engine_version || engine_ok=false

  local volume="${PORTAINER_VOLUME_NAME:-portainer_data}"
  local name="${PORTAINER_CONTAINER_NAME:-portainer}"
  local image="${PORTAINER_IMAGE:-portainer/portainer-ce:latest}"
  local bind="${PORTAINER_BIND_ADDRESS:-127.0.0.1}"
  if [[ "$bind" != "127.0.0.1" && -z "${PORTAINER_ALLOWED_IPS//[[:space:]]/}" ]]; then
    log_warn "PORTAINER_BIND_ADDRESS is $bind but PORTAINER_ALLOWED_IPS is empty: binding Portainer to 127.0.0.1"
    bind="127.0.0.1"
  fi
  local http_port="${PORTAINER_HTTP_PORT:-}"
  local https_port="${PORTAINER_HTTPS_PORT:-9443}"
  local pull_image="${PORTAINER_PULL_IMAGE:-false}"
  local password_file
  password_file="$(portainer_admin_password_host_file)"

  if [[ -n "$password_file" ]]; then
    ensure_portainer_admin_password_file "$password_file" || return 1
  fi

  if docker volume ls --format '{{.Name}}' | grep -Fx "$volume" >/dev/null 2>&1; then
    log_status "ok" "run_portainer" "volume $volume exists"
  elif is_plan_mode; then
    log_status "changed" "run_portainer" "plan: would create volume $volume"
  else
    docker volume create "$volume" >/dev/null
    log_status "changed" "run_portainer" "created volume $volume"
  fi

  local container_exists=false
  local running_state=""
  if docker ps -a --format '{{.Names}}' | grep -Fx "$name" >/dev/null 2>&1; then
    container_exists=true
  fi

  local needs_recreate=false
  local desired_image_id=""
  if [[ "$pull_image" =~ ^(true|yes|1)$ ]]; then
    if is_plan_mode; then
      log_status "changed" "run_portainer" "plan: would pull $image"
    else
      docker pull "$image" >/dev/null
      log_status "changed" "run_portainer" "pulled image $image"
    fi
  fi

  if [[ "$container_exists" == "true" ]]; then
    local current_image current_image_id restart_policy
    current_image="$(docker inspect --format '{{.Config.Image}}' "$name" 2>/dev/null || true)"
    current_image_id="$(docker inspect --format '{{.Image}}' "$name" 2>/dev/null || true)"
    restart_policy="$(docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$name" 2>/dev/null || true)"
    running_state="$(docker inspect --format '{{.State.Running}}' "$name" 2>/dev/null || true)"

    if [[ "$current_image" != "$image" ]]; then
      needs_recreate=true
      log_status "changed" "run_portainer" "image drift detected ($current_image != $image)"
    fi

    if [[ "$restart_policy" != "unless-stopped" ]]; then
      needs_recreate=true
      log_status "changed" "run_portainer" "restart policy drift detected"
    fi

    local port_bindings
    port_bindings="$(docker inspect --format '{{json .HostConfig.PortBindings}}' "$name" 2>/dev/null || true)"
    if [[ -n "$http_port" ]]; then
      if ! grep -F "\"9000/tcp\":[{\"HostIp\":\"$bind\",\"HostPort\":\"$http_port\"}]" >/dev/null 2>&1 <<<"$port_bindings"; then
        needs_recreate=true
        log_status "changed" "run_portainer" "HTTP port binding drift detected"
      fi
    elif grep -F '"9000/tcp"' >/dev/null 2>&1 <<<"$port_bindings"; then
      needs_recreate=true
      log_status "changed" "run_portainer" "HTTP port 9000 is published but PORTAINER_HTTP_PORT is empty"
    fi

    if ! grep -F "\"9443/tcp\":[{\"HostIp\":\"$bind\",\"HostPort\":\"$https_port\"}]" >/dev/null 2>&1 <<<"$port_bindings"; then
      needs_recreate=true
      log_status "changed" "run_portainer" "HTTPS port binding drift detected (want $bind:$https_port)"
    fi

    if ! docker inspect --format '{{json .Mounts}}' "$name" | grep -F "\"Source\":\"/var/run/docker.sock\"" >/dev/null 2>&1; then
      needs_recreate=true
      log_status "changed" "run_portainer" "docker socket mount drift detected"
    fi

    if ! docker inspect --format '{{json .Mounts}}' "$name" | grep -F "\"Name\":\"$volume\"" >/dev/null 2>&1; then
      needs_recreate=true
      log_status "changed" "run_portainer" "data volume mount drift detected"
    fi

    local current_args has_password_arg=false
    current_args="$(docker inspect --format '{{json .Args}}' "$name" 2>/dev/null || true)"
    grep -F '"--admin-password-file"' >/dev/null 2>&1 <<<"$current_args" && has_password_arg=true
    if [[ -n "$password_file" ]]; then
      if [[ "$has_password_arg" != "true" ]] || ! docker inspect --format '{{json .Mounts}}' "$name" | grep -F "\"Source\":\"$password_file\"" >/dev/null 2>&1; then
        needs_recreate=true
        log_status "changed" "run_portainer" "admin password file drift detected"
      fi
    elif [[ "$has_password_arg" == "true" ]]; then
      needs_recreate=true
      log_status "changed" "run_portainer" "admin password file is set on $name but not configured"
    fi

    if [[ "$pull_image" =~ ^(true|yes|1)$ ]]; then
      desired_image_id="$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null || true)"
      if [[ -n "$desired_image_id" && "$current_image_id" != "$desired_image_id" ]]; then
        needs_recreate=true
        log_status "changed" "run_portainer" "newer image available"
      fi
    fi

    if [[ "$needs_recreate" == "false" ]]; then
      if [[ "$running_state" == "true" ]]; then
        log_status "ok" "run_portainer" "container $name already healthy"
      elif [[ "$engine_ok" != "true" ]]; then
        log_status "failed" "run_portainer" "not starting stopped $name: Docker engine is older than 28.0.0 or unreadable"
        return 1
      elif is_plan_mode; then
        log_status "changed" "run_portainer" "plan: would start stopped container $name"
      else
        if ! docker start "$name" >/dev/null; then
          log_status "failed" "run_portainer" "docker start failed for $name"
          return 1
        fi
        log_status "changed" "run_portainer" "started existing container $name"
      fi
    fi
  fi

  if [[ "$container_exists" == "false" || "$needs_recreate" == "true" ]]; then
    if [[ "$engine_ok" != "true" ]] && ! [[ "$container_exists" == "true" && "$running_state" == "true" ]]; then
      log_status "failed" "run_portainer" "not creating $name: Docker engine is older than 28.0.0 or unreadable"
      return 1
    fi
    if is_plan_mode; then
      if [[ "$container_exists" == "true" ]]; then
        log_status "changed" "run_portainer" "plan: would recreate $name"
      else
        log_status "changed" "run_portainer" "plan: would run $name container"
      fi
    else
      if [[ "$container_exists" == "true" ]] && ! docker rm -f "$name" >/dev/null 2>&1; then
        log_status "failed" "run_portainer" "could not remove $name; the old container keeps running with its old port bindings"
        return 1
      fi
      local publish=(-p "$bind:$https_port:9443")
      [[ -n "$http_port" ]] && publish+=(-p "$bind:$http_port:9000")
      local password_mount=() password_args=()
      if [[ -n "$password_file" ]]; then
        password_mount=(-v "$password_file:$PORTAINER_ADMIN_PASSWORD_CONTAINER_PATH:ro")
        password_args=(--admin-password-file "$PORTAINER_ADMIN_PASSWORD_CONTAINER_PATH")
      fi
      if ! docker run -d --name "$name" --restart unless-stopped \
        "${publish[@]}" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v "$volume:/data" \
        "${password_mount[@]}" \
        "$image" "${password_args[@]}" >/dev/null; then
        log_status "failed" "run_portainer" "docker run failed for $name (data is still in volume $volume)"
        return 1
      fi
      if [[ "$container_exists" == "true" ]]; then
        log_status "changed" "run_portainer" "recreated $name with desired config"
      else
        log_status "changed" "run_portainer" "started $name"
      fi
    fi
  fi

  [[ "$engine_ok" == "true" ]]
}
