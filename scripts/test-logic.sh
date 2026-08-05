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

test_vultr_empty_reserved_ip_list_is_successful_no_match() {
  load_functions "$ROOT_DIR/modules/vultr-cf-ip-rotator.sh" "$TMP_DIR/vultr-empty-list-functions.sh"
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
  vc_json() { printf '%s\n' '{"reserved_ips":[]}'; }

  result="$(find_current_managed_reserved_ip_id)"
  [[ -z "$result" ]] || fail "Empty Vultr Reserved IP list unexpectedly returned '$result'"
}

test_vultr_creates_and_attaches_new_ip() {
  load_functions "$ROOT_DIR/modules/vultr-cf-ip-rotator.sh" "$TMP_DIR/vultr-create-functions.sh"
  jq_reserved_ips='def items:
    if type == "array" then .
    elif has("reserved_ips") then .reserved_ips
    elif has("reserved_ip") then [.reserved_ip]
    else [] end;
    items'
  VULTR_API_KEY="test-key"
  REGION="ewr"
  INSTANCE_ID="server-1"
  load_config() { :; }
  info() { :; }
  warn() { :; }
  err() { :; }
  vc_json() {
    [[ "$1" == "reserved-ip" && "$2" == "create" ]] || return 1
    printf '%s\n' '{"reserved_ip":{"id":"new-ip","ip":"203.0.113.20"}}'
  }
  ATTACH_ARGS=""
  vc() {
    ATTACH_ARGS="$*"
    return 0
  }
  wait_reserved_ip_attached() { return 0; }

  result="$(create_reserved_ip "refreship-rip-test")"
  [[ "$result" == "new-ip" ]] || fail "Vultr create returned '$result' instead of new-ip"
  attach_reserved_ip "$result" || fail "Vultr attach path failed for a new Reserved IP"
  [[ "$ATTACH_ARGS" == *"reserved-ip attach new-ip --instance-id=server-1"* ]] ||
    fail "Vultr attach command did not include the created ID and instance ID"
}

test_vultr_api_fallback_creates_ip() {
  load_functions "$ROOT_DIR/modules/vultr-cf-ip-rotator.sh" "$TMP_DIR/vultr-api-fallback-functions.sh"
  jq_reserved_ips='def items:
    if type == "array" then .
    elif has("reserved_ips") then .reserved_ips
    elif has("reserved_ip") then [.reserved_ip]
    else [] end;
    items'
  VULTR_API_KEY="test-key"
  REGION="ewr"
  INSTANCE_ID="server-1"
  load_config() { :; }
  info() { :; }
  warn() { :; }
  err() { :; }
  vc_json() { return 1; }
  wait_reserved_ip_id_by_label() { return 1; }
  vultr_api_request() {
    printf '%s\n' '{"reserved_ip":{"id":"api-ip","ip":"203.0.113.21"}}'
  }

  result="$(create_reserved_ip "refreship-rip-api-test")"
  [[ "$result" == "api-ip" ]] || fail "Vultr API fallback returned '$result' instead of api-ip"
}

test_vultr_attach_api_fallback() {
  load_functions "$ROOT_DIR/modules/vultr-cf-ip-rotator.sh" "$TMP_DIR/vultr-attach-fallback-functions.sh"
  INSTANCE_ID="server-1"
  load_config() { :; }
  info() { :; }
  warn() { :; }
  err() { :; }
  vc() { return 1; }
  ATTACH_WAIT_COUNT=0
  wait_reserved_ip_attached() {
    ATTACH_WAIT_COUNT=$((ATTACH_WAIT_COUNT + 1))
    (( ATTACH_WAIT_COUNT >= 2 ))
  }
  API_ATTACH_CALLED=0
  attach_reserved_ip_api() {
    API_ATTACH_CALLED=1
    return 0
  }

  attach_reserved_ip "api-ip" || fail "Vultr API attach fallback failed"
  [[ "$API_ATTACH_CALLED" -eq 1 ]] || fail "Vultr API attach fallback was not called"
}

test_vultr_discovery_auto_creates_when_none_attached() {
  load_functions "$ROOT_DIR/modules/vultr-cf-ip-rotator.sh" "$TMP_DIR/vultr-discovery-functions.sh"
  warn() { :; }
  log() { :; }
  show_config_short() { :; }
  CREATE_OR_VERIFY_CALLED=0
  create_or_verify_secondary() {
    CREATE_OR_VERIFY_CALLED=1
    return 0
  }

  finish_vultr_discovery 0 || fail "Vultr discovery auto-create branch failed"
  [[ "$CREATE_OR_VERIFY_CALLED" -eq 1 ]] || fail "Vultr discovery did not auto-create when none was attached"

  CREATE_OR_VERIFY_CALLED=0
  finish_vultr_discovery 1 || fail "Vultr discovery existing-IP branch failed"
  [[ "$CREATE_OR_VERIFY_CALLED" -eq 0 ]] || fail "Vultr discovery created an IP when one was already attached"
}

test_vultr_release_uses_rest_delete() {
  load_functions "$ROOT_DIR/modules/vultr-cf-ip-rotator.sh" "$TMP_DIR/vultr-release-functions.sh"
  load_config() { :; }
  detach_reserved_ip() { return 0; }
  wait_reserved_ip_deleted() { return 0; }
  API_METHOD=""
  API_ENDPOINT=""
  vultr_api_request() {
    API_METHOD="$1"
    API_ENDPOINT="$2"
    return 0
  }

  delete_reserved_ip "old-ip" || fail "Vultr release path failed"
  [[ "$API_METHOD" == "DELETE" ]] || fail "Vultr release did not use DELETE"
  [[ "$API_ENDPOINT" == "/reserved-ips/old-ip" ]] || fail "Vultr release used endpoint '$API_ENDPOINT'"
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
test_vultr_empty_reserved_ip_list_is_successful_no_match
test_vultr_creates_and_attaches_new_ip
test_vultr_api_fallback_creates_ip
test_vultr_attach_api_fallback
test_vultr_discovery_auto_creates_when_none_attached
test_vultr_release_uses_rest_delete
test_global_accelerator_cleanup_order_and_failure
test_jq_preserves_disabled_false

echo "Logic tests passed: Vultr create/attach/adoption/failure guards and AWS cleanup order/failure guard."
