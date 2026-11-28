#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$ROOT_DIR/lib/core.sh"
source "$ROOT_DIR/lib/logging.sh"
source "$ROOT_DIR/lib/inventory.sh"

INV_FILE=""
LIMIT=""
BATCH_SIZE=0
PARALLEL=1

usage() {
  cat <<USAGE
Usage:
  ./orchestrate.sh --inventory inventory/hosts.yml --limit docker_hosts

  user: root    uploads this checkout and runs it (installs /opt/provision)
  user: <other> runs sudo -n /opt/provision/setup.sh on the installed copy

Options:
  --inventory <file>   Inventory file (.yml/.yaml with yq, or .json)
  --limit <target>     Group name or host name
  --batch-size <n>     Process hosts in batches
  --parallel <n>       Parallel workers
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --inventory) INV_FILE="$2"; shift 2 ;;
    --limit) LIMIT="$2"; shift 2 ;;
    --batch-size) BATCH_SIZE="$2"; shift 2 ;;
    --parallel) PARALLEL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1"; usage; exit 1 ;;
  esac
done

[[ -n "$INV_FILE" ]] || { echo "--inventory is required" >&2; exit 1; }
[[ -n "$LIMIT" ]] || { echo "--limit is required" >&2; exit 1; }

mkdir -p "$ROOT_DIR/reports/orchestrate"
RUN_DIR="$ROOT_DIR/reports/orchestrate/$(date +%Y%m%d_%H%M%S)"
mkdir -p "$RUN_DIR"

mapfile -t HOST_ROWS < <(inventory_select_hosts "$INV_FILE" "$LIMIT")
if [[ ${#HOST_ROWS[@]} -eq 0 ]]; then
  echo "No hosts matched limit '$LIMIT'" >&2
  exit 1
fi

ROOT_COPY="/opt/provision"
SSH_OPTS=(-o BatchMode=yes)

remote_quote() {
  local quoted=() arg
  for arg in "$@"; do
    quoted+=("$(printf '%q' "$arg")")
  done
  printf '%s' "${quoted[*]}"
}

remote_ssh() {
  local target="$1"
  shift
  ssh "${SSH_OPTS[@]}" "$target" "$(remote_quote "$@")"
}

host_local_config_json() {
  local name="$1"
  local profile="$2"
  local laptop_local="$ROOT_DIR/hosts/${profile}.local.yml"
  local base='{}'
  if [[ -f "$laptop_local" ]]; then
    base="$(vars_file_env_json "$laptop_local")" || return 1
  fi
  inventory_host_env_json "$INV_FILE" "$name" "$base"
}

fetch_remote_report() {
  local name="$1"
  local target="$2"
  remote_ssh "$target" sh -c 'f="$(ls -1t "$1"/reports/*/*.json 2>/dev/null | head -n1)"; [ -n "$f" ] && cat "$f"' sh "$ROOT_COPY" > "$RUN_DIR/${name}.json" 2>/dev/null || rm -f "$RUN_DIR/${name}.json"
}

run_remote_as_root() {
  local name="$1"
  local target="$2"
  local profile="$3"
  local remote_dir

  if ! remote_dir="$(remote_ssh "$target" mktemp -d /tmp/provision-run.XXXXXXXX)" || [[ -z "$remote_dir" ]]; then
    echo "[$name] could not create a remote temp dir"
    return 1
  fi

  local status=0
  echo "[$name] Syncing repository to $target:$remote_dir"
  if ! tar -C "$ROOT_DIR" --exclude=./.git --exclude=./reports --exclude=./provision-servers --exclude='./hosts/*.local.yml' -czf - . \
    | remote_ssh "$target" tar -xzf - -C "$remote_dir"; then
    echo "[$name] repository sync failed"
    status=1
  fi

  local host_config=""
  if [[ "$status" -eq 0 ]] && ! host_config="$(host_local_config_json "$name" "$profile")"; then
    echo "[$name] could not build per-host config"
    status=1
  fi

  if [[ "$status" -eq 0 ]] && [[ "$(jq -r '.env | length' <<<"$host_config")" -gt 0 ]] && ! printf '%s\n' "$host_config" \
    | remote_ssh "$target" sh -c 'umask 077 && cat > "$1"' sh "$remote_dir/hosts/${profile}.local.yml"; then
    echo "[$name] could not write per-host config"
    status=1
  fi

  if [[ "$status" -eq 0 ]]; then
    echo "[$name] Executing setup.sh --profile $profile --non-interactive --apply"
    remote_ssh "$target" "$remote_dir/setup.sh" --profile "$profile" --non-interactive --apply || status=1
  fi

  remote_ssh "$target" rm -rf -- "$remote_dir" || true
  return "$status"
}

run_remote_as_user() {
  local name="$1"
  local target="$2"
  local profile="$3"

  echo "[$name] Executing sudo -n $ROOT_COPY/setup.sh --profile $profile --non-interactive --apply (installed copy)"
  remote_ssh "$target" sudo -n "$ROOT_COPY/setup.sh" --profile "$profile" --non-interactive --apply
}

run_remote() {
  local name="$1"
  local host="$2"
  local user="$3"
  local profile="$4"
  local target="$user@$host"
  local status=0

  if [[ "$user" == "root" ]]; then
    run_remote_as_root "$name" "$target" "$profile" || status=1
  else
    run_remote_as_user "$name" "$target" "$profile" || status=1
  fi

  fetch_remote_report "$name" "$target" || true

  if [[ "$status" -eq 0 ]]; then
    echo "[$name] SUCCESS"
    : > "$RUN_DIR/${name}.ok"
  else
    echo "[$name] FAILED"
  fi
  return "$status"
}

process_slice() {
  local start="$1"
  local end="$2"
  local running=0
  local row

  for ((i=start; i<end; i++)); do
    row="${HOST_ROWS[$i]}"
    local name host user profile
    name="$(awk '{print $1}' <<<"$row")"
    host="$(awk '{print $2}' <<<"$row")"
    user="$(awk '{print $3}' <<<"$row")"
    profile="$(awk '{print $4}' <<<"$row")"

    run_remote "$name" "$host" "$user" "$profile" &
    running=$((running + 1))

    if [[ "$running" -ge "$PARALLEL" ]]; then
      wait -n || true
      running=$((running - 1))
    fi
  done
  wait || true
}

if [[ "$BATCH_SIZE" -gt 0 ]]; then
  total="${#HOST_ROWS[@]}"
  for ((offset=0; offset<total; offset+=BATCH_SIZE)); do
    end=$((offset + BATCH_SIZE))
    [[ "$end" -gt "$total" ]] && end="$total"
    echo "Processing batch $offset..$((end-1))"
    process_slice "$offset" "$end"
  done
else
  process_slice 0 "${#HOST_ROWS[@]}"
fi

echo "Per-host reports stored in: $RUN_DIR"

failed_hosts=()
for row in "${HOST_ROWS[@]}"; do
  name="$(awk '{print $1}' <<<"$row")"
  [[ -f "$RUN_DIR/${name}.ok" ]] || failed_hosts+=("$name")
done

if [[ ${#failed_hosts[@]} -gt 0 ]]; then
  echo "Failed hosts: ${failed_hosts[*]}" >&2
  exit 1
fi
echo "All hosts succeeded."
