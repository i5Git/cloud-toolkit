#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
RED=""
GREEN=""
YELLOW=""
BLUE=""
RESET=""

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

if ! command -v jq >/dev/null 2>&1; then
  echo "Logic tests skipped: jq is not installed on this host."
  exit 0
fi

fail() {
  echo "Test failed: $*" >&2
  exit 1
}

load_functions() {
  local source_file="$1" output_file="$2"
  awk '
    /^log\(\)/ { started=1 }
    index($0, "case \"${1:-}\" in") { exit }
    started { print }
  ' "$source_file" > "$output_file"
  # shellcheck disable=SC1090
  source "$output_file"
}

test_vultr_uses_attached_ip_without_label_prefix() {
  load_functions "$ROOT_DIR/modules/vultr-cf-ip-rotator.sh" "$TMP_DIR/vultr-functions.sh"
  jq_reserved_ips='def items:
    if type == "array" then .
    elif has("reserved_ips") then .reserved_ips
    elif has("reserved_ip") then [.reserved_ip]
    else [] end;
    items'
  INSTANCE_ID="server-1"
  CURRENT_RESERVED_IP_ID=""
  RIP_PREFIX="refreship-rip"
  FIXTURE='{"reserved_ips":[{"id":"existing-ip","instance_id":"server-1","ip":"203.0.113.10","label":"my-existing-ip"}]}'
  load_config() { :; }
  vc_json() { printf '%s\n' "$FIXTURE"; }

  result="$(find_current_managed_reserved_ip_id)"
  [[ "$result" == "existing-ip" ]] || fail "Vultr fallback selected '$result' instead of existing-ip"
}

test_vultr_refuses_to_create_when_reserved_ip_list_fails() {
  load_functions "$ROOT_DIR/modules/vultr-cf-ip-rotator.sh" "$TMP_DIR/vultr-failure-functions.sh"
  jq_reserved_ips='def items:
    if type == "array" then .
    elif has("reserved_ips") then .reserved_ips
    elif has("reserved_ip") then [.reserved_ip]
    else [] end;
    items'
  INSTANCE_ID="server-1"
  CURRENT_RESERVED_IP_ID=""
  RIP_PREFIX="refreship-rip"
  load_config() { :; }
  vc_json() { return 1; }
  err() { :; }

  if find_current_managed_reserved_ip_id >/dev/null 2>&1; then
    fail "Vultr lookup failure was treated as an empty account"
  fi
}

test_global_accelerator_cleanup_order_and_failure() {
  load_functions "$ROOT_DIR/modules/aws-ga-rot.sh" "$TMP_DIR/aws-functions.sh"
  CALL_LOG="$TMP_DIR/aws-calls.log"
  FAIL_GROUP=0
  info() { :; }
  warn() { :; }
  err() { :; }
  aws_cli() {
    case "$2" in
      list-listeners)
        printf '%s\n' '{"Listeners":[{"ListenerArn":"listener-1"}]}'
        ;;
      list-endpoint-groups)
        printf '%s\n' '{"EndpointGroups":[{"EndpointGroupArn":"group-1"}]}'
        ;;
      delete-endpoint-group)
        printf '%s\n' "delete-group" >> "$CALL_LOG"
        if (( FAIL_GROUP )); then
          return 1
        fi
        return 0
        ;;
      delete-listener)
        printf '%s\n' "delete-listener" >> "$CALL_LOG"
        ;;
      *)
        return 1
        ;;
    esac
  }

  delete_all_listener_tree "accelerator-1" || fail "Successful AWS cleanup returned failure"
  expected=$'delete-group\ndelete-listener'
  [[ "$(cat "$CALL_LOG")" == "$expected" ]] || fail "AWS cleanup order was not endpoint group then listener"

  : > "$CALL_LOG"
  FAIL_GROUP=1
  if delete_all_listener_tree "accelerator-1"; then
    fail "AWS cleanup failure was treated as success"
  fi
}

test_jq_preserves_disabled_false() {
  local enabled
  enabled="$(printf '%s\n' '{"Accelerator":{"Enabled":false,"Status":"DEPLOYED"}}' | jq -r 'if (.Accelerator | has("Enabled")) then .Accelerator.Enabled else empty end')"
  [[ "$enabled" == "false" ]] || fail "Disabled AWS accelerator was rendered as '$enabled'"
}

test_vultr_uses_attached_ip_without_label_prefix
test_vultr_refuses_to_create_when_reserved_ip_list_fails
test_global_accelerator_cleanup_order_and_failure
test_jq_preserves_disabled_false

echo "Logic tests passed: Vultr adoption/failure guard and AWS cleanup order/failure guard."
