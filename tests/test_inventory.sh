#!/bin/bash
set -euo pipefail

if ! command -v jq >/dev/null 2>&1; then
  echo "test_inventory.sh skipped (jq not installed)"
  exit 0
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/lib/core.sh"
source "$ROOT_DIR/lib/logging.sh"
source "$ROOT_DIR/lib/inventory.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
LOG_FILE="$TMP/test.log"

inv="$TMP/inventory.json"
cat > "$inv" <<JSON
{
  "groups": {"docker_hosts": ["docker-01"]},
  "hosts": {"docker-01": {"host": "10.0.0.11", "user": "root", "profile": "docker_host"}}
}
JSON

rows="$(inventory_select_hosts "$inv" "docker_hosts")"
[[ "$rows" == "docker-01 10.0.0.11 root docker_host" ]]

mkdir -p "$TMP/inv/group_vars" "$TMP/inv/host_vars"
cat > "$TMP/inv/hosts.json" <<JSON
{
  "groups": {"deployment_servers": ["deploy-01", "deploy-02"]},
  "hosts": {
    "deploy-01": {"host": "10.0.0.31", "user": "root", "profile": "deployment_server"},
    "deploy-02": {"host": "10.0.0.32", "user": "forge", "profile": "deployment_server"}
  }
}
JSON
printf '{"env": {"PORTAINER_ALLOWED_IPS": "203.0.113.10", "SERVER_TIMEZONE": "UTC"}}' > "$TMP/inv/group_vars/deployment_servers.yml"
printf '{"env": {"SERVER_TIMEZONE": "Europe/Tirane", "ENABLE_X": false}}' > "$TMP/inv/host_vars/deploy-01.yml"

if command -v yq >/dev/null 2>&1; then
  rows="$(inventory_select_hosts "$TMP/inv/hosts.json" deployment_servers)"
  [[ "$rows" == $'deploy-01 10.0.0.31 root deployment_server\ndeploy-02 10.0.0.32 forge deployment_server' ]]
  merged="$(inventory_host_env_json "$TMP/inv/hosts.json" deploy-01 '{"SHARED": "laptop", "SERVER_TIMEZONE": "x"}')"
  [[ "$(jq -c '.env' <<<"$merged")" == '{"SHARED":"laptop","SERVER_TIMEZONE":"Europe/Tirane","PORTAINER_ALLOWED_IPS":"203.0.113.10","ENABLE_X":"false"}' ]]
  merged="$(inventory_host_env_json "$TMP/inv/hosts.json" deploy-02)"
  [[ "$(jq -c '.env' <<<"$merged")" == '{"PORTAINER_ALLOWED_IPS":"203.0.113.10","SERVER_TIMEZONE":"UTC"}' ]]
else
  echo "test_inventory.sh: host vars merge skipped (yq not installed)"
fi

echo "test_inventory.sh passed"
