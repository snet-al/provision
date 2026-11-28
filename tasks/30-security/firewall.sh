#!/bin/bash

run_firewall() {
  log_info "Running task: firewall"
  ensure_package ufw
  backup_file_if_exists "/etc/ufw/user.rules"
  backup_file_if_exists "/etc/ufw/user6.rules"

  local desired_in="${UFW_DEFAULT_INCOMING:-deny}"
  local desired_out="${UFW_DEFAULT_OUTGOING:-allow}"
  local verbose_status
  verbose_status="$(ufw status verbose 2>/dev/null || true)"
  if printf '%s\n' "$verbose_status" | grep -E "Default:[[:space:]]+${desired_in}[[:space:]]+\(incoming\),[[:space:]]+${desired_out}[[:space:]]+\(outgoing\)" >/dev/null 2>&1; then
    log_status "ok" "run_firewall" "ufw defaults already ${desired_in}/${desired_out}"
  elif is_plan_mode; then
    log_status "changed" "run_firewall" "plan: would set ufw defaults to ${desired_in}/${desired_out}"
  else
    ufw --force default "$desired_in" incoming >/dev/null
    ufw --force default "$desired_out" outgoing >/dev/null
    log_status "changed" "run_firewall" "ufw defaults enforced to ${desired_in}/${desired_out}"
  fi

  if printf '%s\n' "$verbose_status" | grep -F "Status: active" >/dev/null 2>&1; then
    log_status "ok" "run_firewall" "ufw already enabled"
  elif is_plan_mode; then
    log_status "changed" "run_firewall" "plan: would enable ufw"
  else
    ufw --force enable >/dev/null
    log_status "changed" "run_firewall" "ufw enabled"
  fi

  local rules="${UFW_ALLOWED_PORTS:-}"
  if [[ -z "$rules" && -n "${UFW_ALLOWED_SERVICES:-}" ]]; then
    rules="$UFW_ALLOWED_SERVICES"
  fi
  if [[ -z "$rules" ]]; then
    rules="22 80 443"
  fi

  local p
  for p in $rules; do
    ensure_ufw_rule "$p"
  done

  ensure_portainer_firewall
}

PORTAINER_DOCKER_USER_MARKER="provision:portainer-docker-user"

is_valid_ipv4_source() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]]
}

portainer_firewall_wanted() {
  [[ ! "${ENABLE_PORTAINER:-false}" =~ ^(false|no|0)$ ]] && [[ -n "${PORTAINER_ALLOWED_IPS//[[:space:]]/}" ]]
}

portainer_docker_user_block() {
  local ports="$1"
  shift
  local block="*filter\n:DOCKER-USER - [0:0]"
  local port match source
  for port in $ports; do
    match="-p tcp -m conntrack --ctstate DNAT --ctorigdstport $port --ctdir ORIGINAL"
    for source in "$@"; do
      block+="\n-A DOCKER-USER $match -s $source -j RETURN"
    done
    block+="\n-A DOCKER-USER $match -j DROP"
  done
  printf '%s' "$block\nCOMMIT"
}

reload_ufw_if_changed() {
  if [[ "$ENSURE_LAST_STATUS" != "changed" ]] || is_plan_mode; then
    return 0
  fi
  if ufw reload >/dev/null; then
    log_status "changed" "ensure_portainer_firewall" "ufw reloaded"
  else
    log_status "failed" "ensure_portainer_firewall" "ufw reload failed"
    return 1
  fi
}

ensure_portainer_firewall() {
  local after_rules="${UFW_AFTER_RULES:-/etc/ufw/after.rules}"
  local ports="${PORTAINER_HTTPS_PORT:-9443} ${PORTAINER_HTTP_PORT:-}"

  if ! portainer_firewall_wanted; then
    if [[ -f "$after_rules" ]]; then
      ensure_block_absent "$after_rules" "$PORTAINER_DOCKER_USER_MARKER"
      reload_ufw_if_changed
    fi
    log_status "skipped" "ensure_portainer_firewall" "PORTAINER_ALLOWED_IPS empty or Portainer disabled: Portainer ports stay closed"
    return 0
  fi

  local port
  for port in $ports; do
    if [[ ! "$port" =~ ^[0-9]+$ ]]; then
      log_status "failed" "ensure_portainer_firewall" "no changes made: Portainer port '$port' is not a port number"
      return 1
    fi
  done

  local sources=() source
  for source in $PORTAINER_ALLOWED_IPS; do
    if ! is_valid_ipv4_source "$source"; then
      log_status "failed" "ensure_portainer_firewall" "no changes made: '$source' in PORTAINER_ALLOWED_IPS is not an IPv4 address or CIDR"
      return 1
    fi
    sources+=("$source")
  done

  ensure_block_in_file "$after_rules" "$PORTAINER_DOCKER_USER_MARKER" "$(portainer_docker_user_block "$ports" "${sources[@]}")" || return 1
  reload_ufw_if_changed
}
