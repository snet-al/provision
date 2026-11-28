#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/lib/core.sh"
source "$ROOT_DIR/lib/logging.sh"
source "$ROOT_DIR/lib/files.sh"
source "$ROOT_DIR/lib/ensure.sh"
source "$ROOT_DIR/tasks/10-system/unattended_upgrades.sh"
source "$ROOT_DIR/tasks/30-security/ssh_hardening.sh"
source "$ROOT_DIR/tasks/30-security/fail2ban.sh"
source "$ROOT_DIR/tasks/40-container/docker.sh"
source "$ROOT_DIR/tasks/40-container/portainer.sh"
source "$ROOT_DIR/tasks/30-security/firewall.sh"
source "$ROOT_DIR/tasks/20-identity/user_forge.sh"
source "$ROOT_DIR/tasks/50-extensions/provision_servers.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
LOG_FILE="$TMP/test.log"
BACKUP_DIR="$TMP/backups"
PROVISION_MODE="apply"
SSH_DROPIN_DIR="$TMP/sshd_config.d"
mkdir -p "$SSH_DROPIN_DIR"

expect_fail() {
  if "$@"; then
    echo "expected failure: $*"
    exit 1
  fi
}

# invalid sshd value is rolled back
printf 'PermitRootLogin no\n' > "$SSH_DROPIN_DIR/00-provision.conf"
sshd() { [[ "$1" == "-t" ]] && return 1; return 0; }
expect_fail ensure_sshd_option "KbdInteractiveAuthentication" "false"
[[ "$ENSURE_LAST_STATUS" == "failed" ]]
[[ "$(cat "$SSH_DROPIN_DIR/00-provision.conf")" == "PermitRootLogin no" ]]
rm -f "$SSH_DROPIN_DIR/00-provision.conf"

# legacy drop-ins: provision-only file removed, file with other rules kept
printf '%s\n' 'PermitRootLogin prohibit-password' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' > "$SSH_DROPIN_DIR/00-hardening.conf"
printf '%s\n' '# client rules' 'PasswordAuthentication no' 'AllowUsers forge deploy' 'AuthenticationMethods publickey,password' > "$SSH_DROPIN_DIR/99-provision.conf"
remove_legacy_ssh_dropins
[[ ! -e "$SSH_DROPIN_DIR/00-hardening.conf" ]]
[[ -e "$SSH_DROPIN_DIR/99-provision.conf" ]]
rm -f "$SSH_DROPIN_DIR/99-provision.conf"

SSHD_OPTIONS=()
SSH_RESTARTS=0
ensure_sshd_option() { SSHD_OPTIONS+=("$1 $2"); printf '%s %s\n' "$1" "$2" >> "$SSH_DROPIN_DIR/00-provision.conf"; ENSURE_LAST_STATUS="changed"; }
ensure_service_restarted_if_changed() { [[ "$2" == "true" ]] && SSH_RESTARTS=$((SSH_RESTARTS + 1)); ENSURE_LAST_STATUS="changed"; }
SSHD_EFFECTIVE=$'permitrootlogin no\npasswordauthentication yes\nx11forwarding no\nmaxauthtries 3\nkbdinteractiveauthentication no'
SSHD_EFFECTIVE_FORGE=""
SSHD_EFFECTIVE_ROOT=""
sshd() {
  case "$*" in
    -t) return 0 ;;
    "-T -C user=forge,"*) printf '%s\n' "${SSHD_EFFECTIVE_FORGE:-$SSHD_EFFECTIVE}" ;;
    "-T -C user=root,"*) printf '%s\n' "${SSHD_EFFECTIVE_ROOT:-$SSHD_EFFECTIVE}" ;;
    -T) printf '%s\n' "$SSHD_EFFECTIVE" ;;
  esac
}
DEFAULT_USER="forge"
SSH_PASSWORD_AUTH="yes"
SSH_ROOT_AUTHORIZED_KEYS="$TMP/root_keys"
: > "$SSH_ROOT_AUTHORIZED_KEYS"

# snapshot that cannot be taken: nothing is touched, existing restrictions stay
CLIENT_RULES=$'AllowUsers forge deploy\nAuthenticationMethods publickey,password'
printf '%s\n' "$CLIENT_RULES" > "$SSH_DROPIN_DIR/99-provision.conf"
printf 'PasswordAuthentication no\n' > "$SSH_DROPIN_DIR/00-hardening.conf"
cp() { return 1; }
expect_fail run_ssh_hardening
unset -f cp
[[ "${#SSHD_OPTIONS[@]}" == "0" ]]
[[ "$(cat "$SSH_DROPIN_DIR/99-provision.conf")" == "$CLIENT_RULES" ]]
[[ "$(cat "$SSH_DROPIN_DIR/00-hardening.conf")" == "PasswordAuthentication no" ]]
grep -F "could not snapshot the current sshd drop-ins" "$LOG_FILE" >/dev/null

# restore that fails: snapshot is kept and the log says so
SSHD_EFFECTIVE_FORGE=$'permitrootlogin no\npasswordauthentication yes\nx11forwarding no\nmaxauthtries 3\nkbdinteractiveauthentication yes'
cp() { [[ "${*: -1}" == "$SSH_DROPIN_DIR"/* ]] && return 1; command cp "$@"; }
expect_fail run_ssh_hardening
unset -f cp
kept="$(grep -o 'kept in [^ ]*' "$LOG_FILE" | tail -1)"
kept="${kept#kept in }"
[[ -f "$kept/99-provision.conf" && -f "$kept/.present" ]]
[[ "$(cat "$kept/99-provision.conf")" == "$CLIENT_RULES" ]]
rm -rf -- "$kept" "$SSH_DROPIN_DIR/99-provision.conf" "$SSH_DROPIN_DIR/00-hardening.conf" "$SSH_DROPIN_DIR/00-provision.conf"
SSHD_EFFECTIVE_FORGE=""
SSHD_OPTIONS=()

# an incomplete snapshot is never used to restore
printf '%s\n' "$CLIENT_RULES" > "$SSH_DROPIN_DIR/99-provision.conf"
partial="$TMP/partial-snapshot"
mkdir -p "$partial"
expect_fail ssh_restore_dropins "$partial"
[[ "$(cat "$SSH_DROPIN_DIR/99-provision.conf")" == "$CLIENT_RULES" ]]
rm -f "$SSH_DROPIN_DIR/99-provision.conf"

# missing forge keys: nothing is touched
DEFAULT_USER="no-such-user-$$"
SSH_PASSWORD_AUTH="no"
expect_fail run_ssh_hardening
[[ "${#SSHD_OPTIONS[@]}" == "0" ]]
DEFAULT_USER="forge"
SSH_PASSWORD_AUTH="yes"

# invalid value: nothing is touched
SSH_X11_FORWARDING="maybe"
expect_fail run_ssh_hardening
[[ "${#SSHD_OPTIONS[@]}" == "0" ]]
unset SSH_X11_FORWARDING

# YAML false/true are normalized to no/yes; a verified change restarts ssh once
SSH_KBD_INTERACTIVE_AUTH="false"
SSH_X11_FORWARDING="False"
run_ssh_hardening
[[ "$SSH_RESTARTS" == "1" ]]
printf '%s\n' "${SSHD_OPTIONS[@]}" | grep -Fx "KbdInteractiveAuthentication no" >/dev/null
printf '%s\n' "${SSHD_OPTIONS[@]}" | grep -Fx "X11Forwarding no" >/dev/null
unset SSH_KBD_INTERACTIVE_AUTH SSH_X11_FORWARDING

# a Match block that re-enables passwords for forge is caught: drop-ins restored, no restart
SSHD_EFFECTIVE_FORGE=$'permitrootlogin no\npasswordauthentication no\nx11forwarding no\nmaxauthtries 3\nkbdinteractiveauthentication yes'
SSH_PASSWORD_AUTH="yes"
printf 'PermitRootLogin no\n' > "$SSH_DROPIN_DIR/00-provision.conf"
printf 'PasswordAuthentication no\n' > "$SSH_DROPIN_DIR/00-hardening.conf"
restarts_before="$SSH_RESTARTS"
expect_fail run_ssh_hardening
grep -F "effective KbdInteractiveAuthentication for user=forge is yes, want no" "$LOG_FILE" >/dev/null
[[ "$SSH_RESTARTS" == "$restarts_before" ]]
[[ "$(cat "$SSH_DROPIN_DIR/00-provision.conf")" == "PermitRootLogin no" ]]
[[ "$(cat "$SSH_DROPIN_DIR/00-hardening.conf")" == "PasswordAuthentication no" ]]
rm -f "$SSH_DROPIN_DIR/00-provision.conf" "$SSH_DROPIN_DIR/00-hardening.conf"
SSHD_EFFECTIVE_FORGE=""

# root keys in use (e.g. Forge) and PermitRootLogin no: nothing is touched
printf 'ssh-rsa AAAA worker@forge.laravel.com\n' > "$SSH_ROOT_AUTHORIZED_KEYS"
SSHD_EFFECTIVE_ROOT=$'permitrootlogin yes'
SSHD_OPTIONS=()
expect_fail run_ssh_hardening
[[ "${#SSHD_OPTIONS[@]}" == "0" ]]
SSH_PERMIT_ROOT_LOGIN="prohibit-password"
SSHD_EFFECTIVE=$'permitrootlogin without-password\npasswordauthentication yes\nx11forwarding no\nmaxauthtries 3\nkbdinteractiveauthentication no'
SSHD_EFFECTIVE_ROOT=""
run_ssh_hardening
[[ "${#SSHD_OPTIONS[@]}" -gt "0" ]]
unset SSH_PERMIT_ROOT_LOGIN

# Origins-Pattern check follows unattended-upgrade's parser
good=$'Unattended-Upgrade::Origins-Pattern:: "origin=Ubuntu,archive=noble-security";\nUnattended-Upgrade::Origins-Pattern:: "o=Ubuntu,a=noble-updates";'
if [[ -x "${UNATTENDED_UPGRADE_BIN:-/usr/bin/unattended-upgrade}" ]]; then
  good+=$'\nUnattended-Upgrade::Origins-Pattern:: "origin=${distro_id},archive=${distro_codename}-security";'
  [[ -z "$(invalid_unattended_patterns <<<"$good")" ]]
  for bad in 'origin=Ubuntu,archive=noble-security,broken' '\n' 'origin=Ubuntu=x' 'foo=bar' 'origin=Ubuntu,archive=${unknown}' 'origin=Ubuntu,archive=$'; do
    [[ -n "$(invalid_unattended_patterns <<<"Unattended-Upgrade::Origins-Pattern:: \"$bad\";")" ]]
  done
else
  echo "unattended-upgrade not installed: skipping parser checks"
fi
expect_fail eval 'UNATTENDED_UPGRADE_BIN=/nonexistent invalid_unattended_patterns <<<"$good" >/dev/null'

# a parser process that fails without output is a failure, not "valid"
apt-config() { printf '%s\n' "$good"; }
python3() { cat >/dev/null; return 1; }
failed_before="$SUMMARY_FAILED"
expect_fail validate_unattended_config
[[ "$SUMMARY_FAILED" -gt "$failed_before" ]]
grep -F "could not run the unattended-upgrade parser" "$LOG_FILE" >/dev/null
unset -f python3 apt-config

# fail2ban: a failed reload is retried on the next run even though the file is unchanged
ensure_package() { ENSURE_LAST_STATUS="ok"; }
ensure_directory() { ENSURE_LAST_STATUS="ok"; }
ensure_service_enabled() { ENSURE_LAST_STATUS="ok"; }
ensure_service_running() { ENSURE_LAST_STATUS="ok"; }
ensure_block_in_file() { ENSURE_LAST_STATUS="ok"; }
F2B_MAXRETRY=5
F2B_RELOAD_OK=0
F2B_RELOADS=0
fail2ban-client() {
  case "$1 ${3:-}" in
    "get maxretry") echo "$F2B_MAXRETRY" ;;
    "get bantime") echo 3600 ;;
    "get findtime") echo 600 ;;
    "reload "*)
      F2B_RELOADS=$((F2B_RELOADS + 1))
      [[ "$F2B_RELOAD_OK" == "1" ]] || return 1
      F2B_MAXRETRY=3
      ;;
  esac
}
expect_fail run_fail2ban
F2B_RELOAD_OK=1
run_fail2ban
[[ "$F2B_RELOADS" == "2" ]]
run_fail2ban
[[ "$F2B_RELOADS" == "2" ]]

# portainer: failed rm or run is reported, the old container is not reported as recreated
DOCKER_RM_OK=0
DOCKER_RUN_OK=1
DOCKER_RUN_CALLS=0
DOCKER_VERSION=29.4.1
DOCKER_HAS_PORTAINER=1
docker() {
  case "$1" in
    version) [[ -n "$DOCKER_VERSION" ]] && echo "$DOCKER_VERSION" ;;
    volume) echo portainer_data ;;
    ps) [[ "$DOCKER_HAS_PORTAINER" == "1" ]] && echo portainer ;;
    inspect)
      case "$3" in
        '{{.Config.Image}}') echo portainer/portainer-ce:latest ;;
        '{{.Image}}') echo sha256:abc ;;
        '{{.HostConfig.RestartPolicy.Name}}') echo unless-stopped ;;
        '{{.State.Running}}') echo true ;;
        '{{json .HostConfig.PortBindings}}') echo '{"9000/tcp":[{"HostIp":"","HostPort":"9000"}],"9443/tcp":[{"HostIp":"","HostPort":"9443"}]}' ;;
        '{{json .Mounts}}') echo '[{"Source":"/var/run/docker.sock"},{"Name":"portainer_data"}]' ;;
      esac
      ;;
    rm) [[ "$DOCKER_RM_OK" == "1" ]] ;;
    run) DOCKER_RUN_CALLS=$((DOCKER_RUN_CALLS + 1)); [[ "$DOCKER_RUN_OK" == "1" ]] ;;
  esac
}
expect_fail run_portainer
[[ "$DOCKER_RUN_CALLS" == "0" ]]
DOCKER_RM_OK=1
DOCKER_RUN_OK=0
expect_fail run_portainer
[[ "$DOCKER_RUN_CALLS" == "1" ]]
! grep -F "recreated portainer" "$LOG_FILE" >/dev/null || { echo "portainer reported as recreated"; exit 1; }

# old or unreadable engine: no new Portainer is created; a running public one is still moved to 127.0.0.1
DOCKER_RUN_OK=1
for version in 27.5.1 ""; do
  DOCKER_VERSION="$version"
  DOCKER_HAS_PORTAINER=0
  DOCKER_RUN_CALLS=0
  expect_fail run_portainer
  [[ "$DOCKER_RUN_CALLS" == "0" ]]
done
DOCKER_VERSION=27.5.1
DOCKER_HAS_PORTAINER=1
DOCKER_RUN_CALLS=0
expect_fail run_portainer
[[ "$DOCKER_RUN_CALLS" == "1" ]]

DOCKER_VERSION=29.4.1
DOCKER_HAS_PORTAINER=0
DOCKER_RUN_ARGS=""
docker() {
  case "$1" in
    version) echo "$DOCKER_VERSION" ;;
    volume) echo portainer_data ;;
    ps) ;;
    run) DOCKER_RUN_ARGS="$*" ;;
  esac
}
PORTAINER_BIND_ADDRESS=0.0.0.0
PORTAINER_ALLOWED_IPS=""
run_portainer
[[ "$DOCKER_RUN_ARGS" == *"-p 127.0.0.1:9443:9443"* ]]
[[ "$DOCKER_RUN_ARGS" != *"--admin-password-file"* ]]

PORTAINER_ALLOWED_IPS="203.0.113.10"
PORTAINER_ADMIN_PASSWORD="short"
PORTAINER_ADMIN_PASSWORD_PATH="$TMP/portainer/admin_password"
expect_fail run_portainer
PORTAINER_ADMIN_PASSWORD="correct-horse-battery"
run_portainer
[[ "$DOCKER_RUN_ARGS" == *"-p 0.0.0.0:9443:9443"* ]]
[[ "$DOCKER_RUN_ARGS" == *"-v $TMP/portainer/admin_password:/run/portainer/admin_password:ro"* ]]
[[ "$DOCKER_RUN_ARGS" == *"portainer/portainer-ce:latest --admin-password-file /run/portainer/admin_password"* ]]
[[ "$(cat "$TMP/portainer/admin_password")" == "correct-horse-battery" ]]
[[ "$(stat -c '%a' "$TMP/portainer/admin_password")" == "600" ]]
! grep -F "correct-horse-battery" "$LOG_FILE" >/dev/null || { echo "password leaked to log"; exit 1; }
unset PORTAINER_ADMIN_PASSWORD PORTAINER_BIND_ADDRESS

source "$ROOT_DIR/lib/ensure.sh"

UFW_RELOADS=0
ufw() { [[ "$1" == "reload" ]] && UFW_RELOADS=$((UFW_RELOADS + 1)); return 0; }
UFW_AFTER_RULES="$TMP/after.rules"
printf '*filter\nCOMMIT\n' > "$UFW_AFTER_RULES"
ENABLE_PORTAINER=true
PORTAINER_ALLOWED_IPS="203.0.113.10 198.51.100.0/24"
ensure_portainer_firewall
grep -Fx -- "-A DOCKER-USER -p tcp -m conntrack --ctstate DNAT --ctorigdstport 9443 --ctdir ORIGINAL -s 198.51.100.0/24 -j RETURN" "$UFW_AFTER_RULES" >/dev/null
grep -Fx -- "-A DOCKER-USER -p tcp -m conntrack --ctstate DNAT --ctorigdstport 9443 --ctdir ORIGINAL -j DROP" "$UFW_AFTER_RULES" >/dev/null
[[ "$UFW_RELOADS" == "1" ]]
ensure_portainer_firewall
[[ "$UFW_RELOADS" == "1" ]]
PORTAINER_HTTP_PORT=9000
ensure_portainer_firewall
[[ "$UFW_RELOADS" == "2" ]]
grep -Fx -- "-A DOCKER-USER -p tcp -m conntrack --ctstate DNAT --ctorigdstport 9000 --ctdir ORIGINAL -s 203.0.113.10 -j RETURN" "$UFW_AFTER_RULES" >/dev/null
grep -Fx -- "-A DOCKER-USER -p tcp -m conntrack --ctstate DNAT --ctorigdstport 9000 --ctdir ORIGINAL -j DROP" "$UFW_AFTER_RULES" >/dev/null
[[ "$(grep -c '^COMMIT$' "$UFW_AFTER_RULES")" == "2" ]]
unset PORTAINER_HTTP_PORT
PORTAINER_ALLOWED_IPS="203.0.113.10; reboot"
expect_fail ensure_portainer_firewall
PORTAINER_ALLOWED_IPS=""
ensure_portainer_firewall
! grep -F "DOCKER-USER" "$UFW_AFTER_RULES" >/dev/null || { echo "DOCKER-USER block not removed"; exit 1; }
[[ "$UFW_RELOADS" == "3" ]]

ensure_authorized_keys_file() { :; }
deploy_keys_file="$TMP/authorized_keys"
DEPLOY_AUTHORIZED_KEYS=$'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA api@one\n\n  ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB api@two  '
ensure_deploy_authorized_keys "$deploy_keys_file"
ensure_deploy_authorized_keys "$deploy_keys_file"
[[ "$(wc -l < "$deploy_keys_file")" == "2" ]]
grep -Fx "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB api@two" "$deploy_keys_file" >/dev/null
DEPLOY_AUTHORIZED_KEYS="not a key"
expect_fail ensure_deploy_authorized_keys "$deploy_keys_file"

echo "test_security_tasks.sh passed"
