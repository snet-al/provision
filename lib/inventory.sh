#!/bin/bash

INVENTORY_FILE=""

yaml_to_json() {
  local input="$1"
  if ! command -v yq >/dev/null 2>&1; then
    log_error "YAML requires yq. Provide JSON or install yq."
    return 1
  fi
  yq . "$input"
}

inventory_to_json() {
  local input="$1"
  case "$input" in
    *.json)
      cat "$input"
      ;;
    *.yml|*.yaml)
      yaml_to_json "$input"
      ;;
    *)
      log_error "Unsupported inventory format: $input"
      return 1
      ;;
  esac
}

inventory_select_hosts() {
  local inventory_file="$1"
  local limit="$2"
  local tmp_json
  tmp_json="$(mktemp)"
  inventory_to_json "$inventory_file" > "$tmp_json"

  if jq -e --arg l "$limit" '.hosts[$l]' "$tmp_json" >/dev/null; then
    jq -r --arg l "$limit" '.hosts[$l] | "\($l) \(.host) \(.user // "root") \(.profile // "basic")"' "$tmp_json"
  else
    jq -r --arg l "$limit" '.groups[$l][]? as $h | .hosts[$h] | "\($h) \(.host) \(.user // "root") \(.profile // "basic")"' "$tmp_json"
  fi

  rm -f "$tmp_json"
}

inventory_host_groups() {
  local inventory_file="$1"
  local host="$2"
  inventory_to_json "$inventory_file" | jq -r --arg h "$host" '(.groups // {}) | to_entries[] | select(.value | index($h)) | .key'
}

vars_file_env_json() {
  local file="$1"
  if [[ -f "$file" ]]; then
    inventory_to_json "$file" | jq -c '.env // {}'
  else
    echo '{}'
  fi
}

inventory_host_env_json() {
  local inventory_file="$1"
  local host="$2"
  local merged="${3:-}"
  local inventory_dir group
  inventory_dir="$(cd "$(dirname "$inventory_file")" && pwd)"
  [[ -n "$merged" ]] || merged='{}'

  while IFS= read -r group; do
    [[ -n "$group" ]] || continue
    merged="$(jq -c -s '.[0] * .[1]' <(printf '%s' "$merged") <(vars_file_env_json "$inventory_dir/group_vars/$group.yml"))"
  done < <(inventory_host_groups "$inventory_file" "$host")

  merged="$(jq -c -s '.[0] * .[1]' <(printf '%s' "$merged") <(vars_file_env_json "$inventory_dir/host_vars/$host.yml"))"
  printf '%s' "$merged" | jq '{env: map_values(tostring)}'
}
