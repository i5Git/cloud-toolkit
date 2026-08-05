#!/usr/bin/env bash
# AWS Global Accelerator + Cloudflare dual-A-record rotator
# Creates a replacement Global Accelerator to get 2 new IPv4 anycast IPs,
# clones listeners + endpoint groups from the current accelerator,
# updates 2 Cloudflare A records for one subdomain, then optionally deletes the old accelerator.
# Run: bash aws-ga-cf-rotator.sh
# Installed command after setup: awsgaip

set -uo pipefail
export AWS_PAGER=""

APP_DIR="/opt/awsgaip"
CONFIG_FILE="$APP_DIR/awsgaip.conf"
MANAGER="$APP_DIR/manager.sh"
WRAPPER="/usr/local/bin/awsgaip"
TIMER_NAME="awsgaip.timer"
SERVICE_NAME="awsgaip.service"
DEFAULT_GA_REGION="us-west-2"   # AWS Global Accelerator control plane requirement
DEFAULT_ACCELERATOR_PREFIX="ga-refresh"

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "This setup needs root for installing tools and systemd timer. Asking sudo..."
  exec sudo -E bash "$0" "$@"
fi

REAL_USER="${SUDO_USER:-root}"

if [[ -t 1 ]]; then
  BOLD="$(tput bold 2>/dev/null || true)"
  DIM="$(tput dim 2>/dev/null || true)"
  RED="$(tput setaf 1 2>/dev/null || true)"
  GREEN="$(tput setaf 2 2>/dev/null || true)"
  YELLOW="$(tput setaf 3 2>/dev/null || true)"
  BLUE="$(tput setaf 4 2>/dev/null || true)"
  RESET="$(tput sgr0 2>/dev/null || true)"
else
  BOLD=""; DIM=""; RED=""; GREEN=""; YELLOW=""; BLUE=""; RESET=""
fi

log()  { [[ "${QUIET:-0}" != "1" ]] && echo -e "${GREEN}✔${RESET} $*" >&2; }
info() { [[ "${QUIET:-0}" != "1" ]] && echo -e "${BLUE}➜${RESET} $*" >&2; }
warn() { echo -e "${YELLOW}!${RESET} $*" >&2; }
err()  { echo -e "${RED}✖${RESET} $*" >&2; }

pause() {
  [[ "${QUIET:-0}" == "1" ]] && return 0
  read -r -p "Press Enter to continue..." _ || true
}

ask() {
  local prompt="$1" default="${2:-}" value
  if [[ -n "$default" ]]; then
    read -r -p "$prompt [$default]: " value || true
    echo "${value:-$default}"
  else
    read -r -p "$prompt: " value || true
    echo "$value"
  fi
}

ask_secret() {
  local prompt="$1" value
  read -r -s -p "$prompt: " value || true
  echo >&2
  echo "$value"
}

ask_yes_no() {
  local prompt="$1" default="${2:-n}" answer suffix
  if [[ "$default" =~ ^[Yy]$ ]]; then suffix="Y/n"; else suffix="y/N"; fi
  read -r -p "$prompt [$suffix]: " answer || true
  answer="${answer:-$default}"
  [[ "$answer" =~ ^[Yy]$ ]]
}

require_cmd() { command -v "$1" >/dev/null 2>&1; }

ensure_app_dir() {
  mkdir -p "$APP_DIR"
  chmod 700 "$APP_DIR"
  touch "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"
}

load_config() {
  ensure_app_dir
  # shellcheck disable=SC1090
  source "$CONFIG_FILE" || true
}

set_conf() {
  local key="$1" val="$2" tmp
  ensure_app_dir
  tmp="$(mktemp)"
  grep -v -E "^${key}=" "$CONFIG_FILE" > "$tmp" 2>/dev/null || true
  printf '%s=%q\n' "$key" "$val" >> "$tmp"
  install -m 600 "$tmp" "$CONFIG_FILE"
  rm -f "$tmp"
}

mask() {
  local s="${1:-}"
  if [[ ${#s} -le 8 ]]; then echo "****"; else echo "${s:0:4}...${s: -4}"; fi
}

missing_config() {
  local missing=0 key
  for key in "$@"; do
    if [[ -z "${!key:-}" ]]; then
      err "Missing config: $key"
      missing=1
    fi
  done
  return "$missing"
}

aws_cli() {
  local opts=(--no-cli-pager --region "${GA_AWS_REGION:-$DEFAULT_GA_REGION}")
  [[ -n "${AWS_PROFILE:-}" && "${AWS_PROFILE:-}" != "default" ]] && opts+=(--profile "$AWS_PROFILE")
  AWS_PAGER="" aws "${opts[@]}" "$@"
}

sanitize_name() {
  local s="$1"
  s="$(echo "$s" | tr -c 'A-Za-z0-9.-' '-' | sed -E 's/^-+//; s/-+$//; s/\.+$//; s/^\.+//')"
  [[ -z "$s" ]] && s="$DEFAULT_ACCELERATOR_PREFIX"
  echo "${s:0:63}"
}

install_requirements() {
  info "Installing required packages..."
  if ! require_cmd apt-get; then
    err "This installer supports Debian/Ubuntu systems with apt-get. Install awscli v2, jq, curl, dig, unzip, and systemd manually if your OS is different."
    return 1
  fi

  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y curl jq ca-certificates unzip dnsutils systemd-sysv

  local aws_ver arch aws_arch tmpdir
  aws_ver="$(aws --version 2>/dev/null || true)"
  if [[ "$aws_ver" != aws-cli/2* ]]; then
    info "Installing/updating AWS CLI v2 from AWS's official bundle..."
    arch="$(uname -m)"
    case "$arch" in
      x86_64|amd64) aws_arch="x86_64" ;;
      aarch64|arm64) aws_arch="aarch64" ;;
      *) err "Unsupported CPU architecture for AWS CLI installer: $arch"; return 1 ;;
    esac
    tmpdir="$(mktemp -d)"
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${aws_arch}.zip" -o "$tmpdir/awscliv2.zip" || { rm -rf "$tmpdir"; err "AWS CLI download failed."; return 1; }
    unzip -q "$tmpdir/awscliv2.zip" -d "$tmpdir" || { rm -rf "$tmpdir"; err "AWS CLI unzip failed."; return 1; }
    "$tmpdir/aws/install" --update >/dev/null || { rm -rf "$tmpdir"; err "AWS CLI install failed."; return 1; }
    rm -rf "$tmpdir"
  else
    log "AWS CLI already installed: $aws_ver"
  fi

  require_cmd aws || { err "AWS CLI install failed."; return 1; }
  require_cmd jq || { err "jq install failed."; return 1; }
  require_cmd curl || { err "curl install failed."; return 1; }
  require_cmd dig || { err "dig install failed."; return 1; }
  log "Requirements are ready. $(aws --version 2>/dev/null)"
}

install_self_and_wrapper() {
  ensure_app_dir
  local src
  src="$(readlink -f "$0" 2>/dev/null || echo "$0")"
  if [[ ! -f "$src" ]]; then
    warn "Cannot auto-copy this script because it was not run from a normal file."
    warn "Save it as a .sh file, then run it again."
    return 1
  fi
  cp "$src" "$MANAGER"
  chmod 700 "$MANAGER"

  cat > "$WRAPPER" <<EOF2
#!/usr/bin/env bash
case "\${1:-}" in
  menu|setup)
    exec sudo "$MANAGER"
    ;;
  status|--status)
    exec sudo "$MANAGER" --status
    ;;
  refresh|--refresh|"")
    [[ "\${1:-}" == "refresh" || "\${1:-}" == "--refresh" ]] && shift || true
    exec sudo "$MANAGER" --refresh "\$@"
    ;;
  *)
    exec sudo "$MANAGER" "\$@"
    ;;
esac
EOF2
  chmod +x "$WRAPPER"
  log "Installed command: $WRAPPER"

  if [[ "$REAL_USER" != "root" ]]; then
    if ask_yes_no "Allow user '$REAL_USER' to type 'awsgaip' without sudo password" "y"; then
      cat > /etc/sudoers.d/awsgaip <<EOF2
$REAL_USER ALL=(root) NOPASSWD: $MANAGER --refresh, $MANAGER --refresh *, $MANAGER --status, $MANAGER
EOF2
      chmod 440 /etc/sudoers.d/awsgaip
      if visudo -cf /etc/sudoers.d/awsgaip >/dev/null; then
        log "Passwordless awsgaip command enabled for $REAL_USER."
      else
        rm -f /etc/sudoers.d/awsgaip
        warn "Sudoers validation failed. Passwordless mode was not enabled."
      fi
    fi
  fi
}

aws_auth_setup() {
  install_requirements || return 1
  load_config

  local profile account arn choice
  profile="$(ask "AWS CLI profile name" "${AWS_PROFILE:-default}")"
  [[ -z "$profile" ]] && profile="default"
  set_conf AWS_PROFILE "$profile"
  AWS_PROFILE="$profile"

  # Global Accelerator API must be called with us-west-2 in AWS CLI.
  set_conf GA_AWS_REGION "$DEFAULT_GA_REGION"
  GA_AWS_REGION="$DEFAULT_GA_REGION"

  if account="$(aws_cli sts get-caller-identity --query Account --output text 2>/dev/null)"; then
    arn="$(aws_cli sts get-caller-identity --query Arn --output text 2>/dev/null || true)"
    log "AWS authentication works. Account: $account"
    echo "  ARN: ${arn:-unknown}"
    echo "  Global Accelerator control region: $GA_AWS_REGION"
    return 0
  fi

  warn "AWS CLI is not authenticated for profile '$profile'."
  echo
  echo "Choose how to configure AWS CLI for root/systemd:"
  echo "  1) aws configure        (access key + secret)"
  echo "  2) aws configure sso    (browser/SSO login)"
  echo "  3) Use existing IAM role / already configured, just test again"
  echo "  0) Cancel"
  choice="$(ask "Choose" "1")"
  case "$choice" in
    1) aws configure --profile "$profile" || return 1 ;;
    2) aws configure sso --profile "$profile" || return 1; aws sso login --profile "$profile" || return 1 ;;
    3) ;;
    0) return 1 ;;
    *) err "Invalid choice."; return 1 ;;
  esac

  if account="$(aws_cli sts get-caller-identity --query Account --output text 2>/dev/null)"; then
    arn="$(aws_cli sts get-caller-identity --query Arn --output text 2>/dev/null || true)"
    log "AWS authentication works. Account: $account"
    echo "  ARN: ${arn:-unknown}"
    echo "  Global Accelerator control region: $GA_AWS_REGION"
  else
    err "AWS authentication still failed. Check IAM permissions/profile."
    return 1
  fi
}

get_accelerator_json() {
  local arn="$1"
  aws_cli globalaccelerator describe-accelerator --accelerator-arn "$arn" --output json 2>/dev/null || true
}

get_accelerator_ips() {
  local arn="$1" json
  json="$(get_accelerator_json "$arn")"
  echo "$json" | jq -r '.Accelerator.IpSets[]?.IpAddresses[]? | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$"))' 2>/dev/null | head -n 2
}

get_accelerator_name() {
  local arn="$1"
  get_accelerator_json "$arn" | jq -r '.Accelerator.Name // empty' 2>/dev/null || true
}

get_accelerator_enabled() {
  local arn="$1"
  get_accelerator_json "$arn" | jq -r 'if (.Accelerator | has("Enabled")) then .Accelerator.Enabled else empty end' 2>/dev/null || true
}

wait_accelerator_deployed() {
  local arn="$1" label="${2:-accelerator}" i status
  for i in {1..90}; do
    status="$(get_accelerator_json "$arn" | jq -r '.Accelerator.Status // empty' 2>/dev/null || true)"
    [[ "$status" == "DEPLOYED" ]] && { log "$label is DEPLOYED."; return 0; }
    [[ -z "$status" ]] && { warn "$label not found while waiting."; return 1; }
    info "Waiting for $label... status=$status"
    sleep 5
  done
  err "$label did not reach DEPLOYED in time."
  return 1
}

wait_accelerator_disabled() {
  local arn="$1" label="${2:-accelerator}" i json enabled status
  for i in {1..90}; do
    json="$(get_accelerator_json "$arn")"
    enabled="$(echo "$json" | jq -r 'if (.Accelerator | has("Enabled")) then .Accelerator.Enabled else empty end' 2>/dev/null || true)"
    status="$(echo "$json" | jq -r '.Accelerator.Status // empty' 2>/dev/null || true)"
    if [[ "$enabled" == "false" && "$status" == "DEPLOYED" ]]; then
      log "$label is disabled and stable."
      return 0
    fi
    [[ -z "$status" ]] && { warn "$label not found while waiting for disable."; return 1; }
    info "Waiting for $label to finish disabling... enabled=$enabled status=$status"
    sleep 5
  done
  err "$label did not finish disabling in time."
  return 1
}

discover_accelerator() {
  aws_auth_setup || return 1
  load_config

  local list_json count i arn name enabled status ips dns choice prefix delete_old delay
  info "Discovering AWS Global Accelerators..."
  list_json="$(aws_cli globalaccelerator list-accelerators --output json)" || { err "Could not list Global Accelerators. Check IAM permissions."; return 1; }
  count="$(echo "$list_json" | jq '.Accelerators | length')"
  if [[ "$count" -eq 0 ]]; then
    err "No standard Global Accelerators found. Create one first in AWS, then run setup again."
    return 1
  fi

  echo
  echo "${BOLD}Global Accelerators${RESET}"
  printf "  %2s) %-34s %-8s %-12s %-31s %s\n" "#" "Name" "Enabled" "Status" "IPv4 addresses" "DNS name"
  for ((i=0; i<count; i++)); do
    name="$(echo "$list_json" | jq -r ".Accelerators[$i].Name")"
    arn="$(echo "$list_json" | jq -r ".Accelerators[$i].AcceleratorArn")"
    enabled="$(echo "$list_json" | jq -r ".Accelerators[$i].Enabled")"
    status="$(echo "$list_json" | jq -r ".Accelerators[$i].Status")"
    ips="$(echo "$list_json" | jq -r ".Accelerators[$i].IpSets[]?.IpAddresses[]? | select(test(\"^[0-9]+\\\\.\"))" | paste -sd ',' -)"
    dns="$(echo "$list_json" | jq -r ".Accelerators[$i].DnsName // \"-\"")"
    printf "  %2d) %-34s %-8s %-12s %-31s %s\n" "$((i+1))" "${name:0:34}" "$enabled" "$status" "${ips:-none}" "$dns"
  done

  choice="$(ask "Choose current/source accelerator number" "1")"
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > count )); then
    err "Invalid accelerator choice."
    return 1
  fi

  arn="$(echo "$list_json" | jq -r ".Accelerators[$((choice-1))].AcceleratorArn")"
  name="$(echo "$list_json" | jq -r ".Accelerators[$((choice-1))].Name")"
  ips="$(get_accelerator_ips "$arn" | paste -sd ',' -)"

  prefix="$(ask "Name prefix for replacement accelerators" "${ACCELERATOR_NAME_PREFIX:-$(sanitize_name "$name-rot")}")"
  prefix="$(sanitize_name "$prefix")"

  delete_old="${DELETE_OLD_ACCELERATOR:-true}"
  if ask_yes_no "After Cloudflare updates successfully, delete the old accelerator to avoid extra charges" "y"; then
    delete_old="true"
  else
    delete_old="false"
    warn "Old accelerators will stay in AWS and can keep charging until deleted manually."
  fi

  delay="$(ask "Seconds to wait after DNS update before deleting old accelerator" "${OLD_DELETE_DELAY_SECONDS:-90}")"
  [[ "$delay" =~ ^[0-9]+$ ]] || delay="90"

  set_conf CURRENT_ACCELERATOR_ARN "$arn"
  set_conf CURRENT_ACCELERATOR_NAME "$name"
  set_conf ACCELERATOR_NAME_PREFIX "$prefix"
  set_conf DELETE_OLD_ACCELERATOR "$delete_old"
  set_conf OLD_DELETE_DELAY_SECONDS "$delay"
  set_conf GA_AWS_REGION "$DEFAULT_GA_REGION"

  echo
  log "Global Accelerator config saved."
  echo "  Current accelerator: $name"
  echo "  Current IPv4s:       ${ips:-not found}"
  echo "  Replacement prefix:  $prefix"
  echo "  Delete old:          $delete_old"
  echo "  Delete delay:        ${delay}s"
}

clone_endpoint_groups_for_listener() {
  local old_listener_arn="$1" new_listener_arn="$2"
  local groups_json count i group_arn group_json region configs traffic hc_port hc_proto hc_path hc_interval threshold ports args
  groups_json="$(aws_cli globalaccelerator list-endpoint-groups --listener-arn "$old_listener_arn" --output json)" || return 1
  count="$(echo "$groups_json" | jq '.EndpointGroups | length')"

  for ((i=0; i<count; i++)); do
    group_arn="$(echo "$groups_json" | jq -r ".EndpointGroups[$i].EndpointGroupArn")"
    group_json="$(aws_cli globalaccelerator describe-endpoint-group --endpoint-group-arn "$group_arn" --output json)" || return 1
    region="$(echo "$group_json" | jq -r '.EndpointGroup.EndpointGroupRegion')"
    configs="$(echo "$group_json" | jq -c '[.EndpointGroup.EndpointDescriptions[]? | {EndpointId,Weight,ClientIPPreservationEnabled,AttachmentArn} | with_entries(select(.value != null))]')"
    traffic="$(echo "$group_json" | jq -r '.EndpointGroup.TrafficDialPercentage // empty')"
    hc_port="$(echo "$group_json" | jq -r '.EndpointGroup.HealthCheckPort // empty')"
    hc_proto="$(echo "$group_json" | jq -r '.EndpointGroup.HealthCheckProtocol // empty')"
    hc_path="$(echo "$group_json" | jq -r '.EndpointGroup.HealthCheckPath // empty')"
    hc_interval="$(echo "$group_json" | jq -r '.EndpointGroup.HealthCheckIntervalSeconds // empty')"
    threshold="$(echo "$group_json" | jq -r '.EndpointGroup.ThresholdCount // empty')"
    ports="$(echo "$group_json" | jq -c '.EndpointGroup.PortOverrides // []')"

    info "Cloning endpoint group: $region"
    args=(globalaccelerator create-endpoint-group --listener-arn "$new_listener_arn" --endpoint-group-region "$region")
    [[ "$configs" != "[]" ]] && args+=(--endpoint-configurations "$configs")
    [[ -n "$traffic" && "$traffic" != "null" && "$traffic" != "None" ]] && args+=(--traffic-dial-percentage "$traffic")
    [[ -n "$hc_port" && "$hc_port" != "null" && "$hc_port" != "None" ]] && args+=(--health-check-port "$hc_port")
    [[ -n "$hc_proto" && "$hc_proto" != "null" && "$hc_proto" != "None" ]] && args+=(--health-check-protocol "$hc_proto")
    [[ -n "$hc_path" && "$hc_path" != "null" && "$hc_path" != "None" ]] && args+=(--health-check-path "$hc_path")
    [[ -n "$hc_interval" && "$hc_interval" != "null" && "$hc_interval" != "None" ]] && args+=(--health-check-interval-seconds "$hc_interval")
    [[ -n "$threshold" && "$threshold" != "null" && "$threshold" != "None" ]] && args+=(--threshold-count "$threshold")
    [[ "$ports" != "[]" ]] && args+=(--port-overrides "$ports")

    aws_cli "${args[@]}" >/dev/null || { err "Could not clone endpoint group $region"; return 1; }
  done
}

clone_standard_accelerator_config() {
  local old_arn="$1" new_arn="$2"
  local listeners_json count i old_listener_arn protocol affinity port_ranges new_listener_arn
  listeners_json="$(aws_cli globalaccelerator list-listeners --accelerator-arn "$old_arn" --output json)" || return 1
  count="$(echo "$listeners_json" | jq '.Listeners | length')"
  if [[ "$count" -eq 0 ]]; then
    err "Source accelerator has no listeners. I won't create an empty replacement."
    return 1
  fi

  for ((i=0; i<count; i++)); do
    old_listener_arn="$(echo "$listeners_json" | jq -r ".Listeners[$i].ListenerArn")"
    protocol="$(echo "$listeners_json" | jq -r ".Listeners[$i].Protocol")"
    affinity="$(echo "$listeners_json" | jq -r ".Listeners[$i].ClientAffinity // empty")"
    port_ranges="$(echo "$listeners_json" | jq -c ".Listeners[$i].PortRanges")"

    info "Cloning listener: $protocol $port_ranges"
    local args=(globalaccelerator create-listener --accelerator-arn "$new_arn" --port-ranges "$port_ranges" --protocol "$protocol")
    [[ -n "$affinity" && "$affinity" != "null" && "$affinity" != "None" ]] && args+=(--client-affinity "$affinity")
    new_listener_arn="$(aws_cli "${args[@]}" --query 'Listener.ListenerArn' --output text)" || { err "Could not clone listener."; return 1; }
    [[ -z "$new_listener_arn" || "$new_listener_arn" == "None" ]] && { err "Could not read new listener ARN."; return 1; }

    clone_endpoint_groups_for_listener "$old_listener_arn" "$new_listener_arn" || return 1
  done
}

create_replacement_accelerator() {
  local old_arn="$1" old_name prefix stamp new_name json new_arn ips
  load_config
  old_name="$(get_accelerator_name "$old_arn")"
  prefix="${ACCELERATOR_NAME_PREFIX:-$(sanitize_name "${old_name:-$DEFAULT_ACCELERATOR_PREFIX}-rot")}"
  stamp="$(date +%Y%m%d%H%M%S)"
  new_name="$(sanitize_name "$prefix-$stamp")"

  info "Creating replacement Global Accelerator: $new_name"
  json="$(aws_cli globalaccelerator create-accelerator --name "$new_name" --ip-address-type IPV4 --enabled --output json)" || { err "Could not create replacement accelerator. Check quota, billing, and permissions."; return 1; }
  new_arn="$(echo "$json" | jq -r '.Accelerator.AcceleratorArn // empty')"
  [[ -z "$new_arn" ]] && { err "Could not read new accelerator ARN."; echo "$json" | jq . 2>/dev/null || echo "$json"; return 1; }

  if ! wait_accelerator_deployed "$new_arn" "new accelerator shell"; then
    delete_accelerator_safely "$new_arn" 0
    return 1
  fi
  if ! clone_standard_accelerator_config "$old_arn" "$new_arn"; then
    delete_accelerator_safely "$new_arn" 0
    return 1
  fi
  if ! wait_accelerator_deployed "$new_arn" "new accelerator"; then
    delete_accelerator_safely "$new_arn" 0
    return 1
  fi

  ips="$(get_accelerator_ips "$new_arn" | paste -sd ',' -)"
  if [[ "$(echo "$ips" | tr ',' '\n' | grep -c '^[0-9]')" -lt 2 ]]; then
    err "New accelerator did not return two IPv4 addresses. Got: ${ips:-none}"
    delete_accelerator_safely "$new_arn" 0
    return 1
  fi

  echo "$new_arn"
}

delete_all_listener_tree() {
  local arn="$1" listeners_json lcount i listener_arn groups_json gcount j group_arn failed
  failed=0
  if ! listeners_json="$(aws_cli globalaccelerator list-listeners --accelerator-arn "$arn" --output json 2>/dev/null)"; then
    err "Could not list listeners for accelerator: $arn"
    return 1
  fi
  if ! echo "$listeners_json" | jq -e '.Listeners | type == "array"' >/dev/null 2>&1; then
    err "AWS returned an invalid listener list for accelerator: $arn"
    return 1
  fi
  lcount="$(echo "$listeners_json" | jq '.Listeners | length' 2>/dev/null || echo 0)"

  for ((i=0; i<lcount; i++)); do
    listener_arn="$(echo "$listeners_json" | jq -r ".Listeners[$i].ListenerArn")"
    if ! groups_json="$(aws_cli globalaccelerator list-endpoint-groups --listener-arn "$listener_arn" --output json 2>/dev/null)"; then
      err "Could not list endpoint groups for listener: $listener_arn"
      failed=1
      continue
    fi
    if ! echo "$groups_json" | jq -e '.EndpointGroups | type == "array"' >/dev/null 2>&1; then
      err "AWS returned an invalid endpoint-group list for listener: $listener_arn"
      failed=1
      continue
    fi
    gcount="$(echo "$groups_json" | jq '.EndpointGroups | length' 2>/dev/null || echo 0)"
    for ((j=0; j<gcount; j++)); do
      group_arn="$(echo "$groups_json" | jq -r ".EndpointGroups[$j].EndpointGroupArn")"
      info "Deleting endpoint group: $group_arn"
      if ! aws_cli globalaccelerator delete-endpoint-group --endpoint-group-arn "$group_arn" >/dev/null 2>&1; then
        warn "Could not delete endpoint group: $group_arn"
        failed=1
      fi
    done
    info "Deleting listener: $listener_arn"
    if ! aws_cli globalaccelerator delete-listener --listener-arn "$listener_arn" >/dev/null 2>&1; then
      warn "Could not delete listener: $listener_arn"
      failed=1
    fi
  done

  return "$failed"
}

delete_accelerator_safely() {
  local arn="$1" delay="${2:-0}" name
  [[ -z "$arn" || "$arn" == "None" ]] && return 0
  name="$(get_accelerator_name "$arn")"
  [[ -z "$name" ]] && { warn "Accelerator already gone: $arn"; return 0; }

  if [[ "$delay" =~ ^[0-9]+$ && "$delay" -gt 0 ]]; then
    info "Waiting ${delay}s before deleting old accelerator, to give DNS caches time to move."
    sleep "$delay"
  fi

  warn "Deleting old Global Accelerator: $name"
  if ! delete_all_listener_tree "$arn"; then
    err "Listener or endpoint-group cleanup failed. I will not delete accelerator '$name'."
    return 1
  fi
  wait_accelerator_deployed "$arn" "accelerator after listener cleanup" || {
    err "Accelerator '$name' did not stabilize after listener cleanup. I will not delete it."
    return 1
  }
  info "Disabling accelerator before deletion..."
  local enabled
  enabled="$(get_accelerator_enabled "$arn")"
  if [[ "$enabled" == "true" ]]; then
    if ! aws_cli globalaccelerator update-accelerator --accelerator-arn "$arn" --no-enabled >/dev/null 2>&1; then
      err "Could not disable accelerator '$name'. I will not delete it."
      return 1
    fi
  fi
  wait_accelerator_disabled "$arn" "old accelerator after disable" || return 1
  if aws_cli globalaccelerator delete-accelerator --accelerator-arn "$arn" >/dev/null 2>&1; then
    log "Deleted old accelerator: $name"
  else
    warn "Could not delete old accelerator. Check it manually in AWS to avoid extra charges."
    return 1
  fi
}

manage_accelerators() {
  aws_auth_setup || return 1
  load_config

  local list_json count i arn name enabled status ips dns choice selected_arn selected_name selected_ips selected_dns confirmation
  info "Discovering AWS Global Accelerators..."
  list_json="$(aws_cli globalaccelerator list-accelerators --output json)" || {
    err "Could not list Global Accelerators. Check IAM permissions."
    return 1
  }
  if ! echo "$list_json" | jq -e '.Accelerators | type == "array"' >/dev/null 2>&1; then
    err "AWS returned an invalid Global Accelerator list."
    return 1
  fi
  count="$(echo "$list_json" | jq '.Accelerators | length')"
  if [[ "$count" -eq 0 ]]; then
    warn "No standard Global Accelerators found."
    return 0
  fi

  echo
  echo "${BOLD}Global Accelerators${RESET}"
  printf "  %2s) %-34s %-8s %-12s %-31s %s\n" "#" "Name" "Enabled" "Status" "IPv4 addresses" "DNS name"
  for ((i=0; i<count; i++)); do
    name="$(echo "$list_json" | jq -r ".Accelerators[$i].Name")"
    arn="$(echo "$list_json" | jq -r ".Accelerators[$i].AcceleratorArn")"
    enabled="$(echo "$list_json" | jq -r ".Accelerators[$i].Enabled")"
    status="$(echo "$list_json" | jq -r ".Accelerators[$i].Status")"
    ips="$(echo "$list_json" | jq -r ".Accelerators[$i].IpSets[]?.IpAddresses[]? | select(test(\"^[0-9]+\\\\.\"))" | paste -sd ',' -)"
    dns="$(echo "$list_json" | jq -r ".Accelerators[$i].DnsName // \"-\"")"
    printf "  %2d) %-34s %-8s %-12s %-31s %s\n" "$((i+1))" "${name:0:34}" "$enabled" "$status" "${ips:-none}" "$dns"
  done

  choice="$(ask "Choose accelerator to delete" "")"
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > count )); then
    err "Invalid accelerator choice."
    return 1
  fi

  selected_arn="$(echo "$list_json" | jq -r ".Accelerators[$((choice-1))].AcceleratorArn")"
  selected_name="$(echo "$list_json" | jq -r ".Accelerators[$((choice-1))].Name")"
  selected_ips="$(echo "$list_json" | jq -r ".Accelerators[$((choice-1))].IpSets[]?.IpAddresses[]? | select(test(\"^[0-9]+\\\\.\"))" | paste -sd ',' -)"
  selected_dns="$(echo "$list_json" | jq -r ".Accelerators[$((choice-1))].DnsName // \"-\"")"

  echo
  warn "This permanently deletes '$selected_name'."
  echo "  ARN:  $selected_arn"
  echo "  IPv4: ${selected_ips:-unknown}"
  echo "  DNS:  $selected_dns"
  warn "AWS will permanently release its static IP addresses. Existing DNS records will not be changed."
  if [[ "$selected_arn" == "${CURRENT_ACCELERATOR_ARN:-}" ]]; then
    warn "This is the accelerator currently saved for rotation."
  fi
  read -r -p "Type DELETE to continue: " confirmation || true
  [[ "$confirmation" == "DELETE" ]] || { warn "Deletion cancelled."; return 0; }

  if delete_accelerator_safely "$selected_arn" 0; then
    if [[ "$selected_arn" == "${CURRENT_ACCELERATOR_ARN:-}" ]]; then
      set_conf CURRENT_ACCELERATOR_ARN ""
      set_conf CURRENT_ACCELERATOR_NAME ""
      warn "The deleted accelerator was the saved rotation target. Run discovery again before refreshing."
    fi
    log "Global Accelerator deletion completed."
  else
    err "Global Accelerator deletion did not complete. The resource was left in AWS for manual inspection."
    return 1
  fi
}

cf_request() {
  local method="$1" endpoint="$2" data="${3:-}"
  if [[ -n "$data" ]]; then
    curl -sS -X "$method" "https://api.cloudflare.com/client/v4$endpoint" \
      -H "Authorization: Bearer $CF_API_TOKEN" \
      -H "Content-Type: application/json" \
      --data "$data"
  else
    curl -sS -X "$method" "https://api.cloudflare.com/client/v4$endpoint" \
      -H "Authorization: Bearer $CF_API_TOKEN" \
      -H "Content-Type: application/json"
  fi
}

cf_create_a_record() {
  local name="$1" ip="$2" ttl="${CF_TTL:-60}" response data record_id
  data="$(jq -n \
    --arg type "A" \
    --arg name "$name" \
    --arg content "$ip" \
    --argjson ttl "$ttl" \
    --argjson proxied false \
    '{type:$type,name:$name,content:$content,ttl:$ttl,proxied:$proxied}')"
  response="$(cf_request POST "/zones/$CF_ZONE_ID/dns_records" "$data")"
  if [[ "$(echo "$response" | jq -r '.success // false')" != "true" ]]; then
    err "Cloudflare could not create A record:"
    echo "$response" | jq . 2>/dev/null || echo "$response"
    return 1
  fi
  record_id="$(echo "$response" | jq -r '.result.id')"
  echo "$record_id"
}

cloudflare_update_one_record() {
  local record_id="$1" ip="$2" name="${SUBDOMAIN:-}" ttl="${CF_TTL:-60}" data response
  data="$(jq -n \
    --arg type "A" \
    --arg name "$name" \
    --arg content "$ip" \
    --argjson ttl "$ttl" \
    --argjson proxied false \
    '{type:$type,name:$name,content:$content,ttl:$ttl,proxied:$proxied}')"
  response="$(cf_request PATCH "/zones/$CF_ZONE_ID/dns_records/$record_id" "$data")"
  if [[ "$(echo "$response" | jq -r '.success // false' 2>/dev/null)" != "true" ]]; then
    err "Cloudflare update failed for record $record_id -> $ip:"
    echo "$response" | jq . 2>/dev/null || echo "$response"
    return 1
  fi
}

cloudflare_update_two_records() {
  local ip1="$1" ip2="$2"
  load_config
  missing_config CF_API_TOKEN CF_ZONE_ID CF_RECORD_ID_1 CF_RECORD_ID_2 SUBDOMAIN || return 1
  [[ -z "$ip1" || -z "$ip2" ]] && { err "Need two IPv4 addresses to update Cloudflare."; return 1; }
  info "Updating Cloudflare A records: $SUBDOMAIN -> $ip1, $ip2"
  cloudflare_update_one_record "$CF_RECORD_ID_1" "$ip1" || return 1
  cloudflare_update_one_record "$CF_RECORD_ID_2" "$ip2" || return 1
  log "Cloudflare updated: $SUBDOMAIN has two A records ($ip1, $ip2)"
}

cloudflare_setup() {
  load_config
  local token domain subdomain zone_json zone_id ttl record_json count id1 id2 ip1 ip2 current_ips response

  echo
  echo "${BOLD}Cloudflare setup${RESET}"
  echo "Token permission needed: Zone:DNS:Edit and Zone:Zone:Read for your domain."
  echo "This creates/updates two DNS-only A records with the same subdomain name."

  if [[ -n "${CF_API_TOKEN:-}" ]]; then
    if ask_yes_no "Keep existing Cloudflare token $(mask "$CF_API_TOKEN")" "y"; then
      token="$CF_API_TOKEN"
    else
      token="$(ask_secret "Paste Cloudflare API token")"
    fi
  else
    token="$(ask_secret "Paste Cloudflare API token")"
  fi
  [[ -z "$token" ]] && { err "Cloudflare token cannot be empty."; return 1; }
  set_conf CF_API_TOKEN "$token"
  CF_API_TOKEN="$token"

  domain="$(ask "Root domain / zone name" "${DOMAIN:-example.com}")"
  [[ "$domain" == "example.com" || -z "$domain" ]] && { err "Please enter your real root domain, like yourdomain.com"; return 1; }
  set_conf DOMAIN "$domain"
  DOMAIN="$domain"

  zone_json="$(cf_request GET "/zones?name=$DOMAIN")"
  zone_id="$(echo "$zone_json" | jq -r '.result[0].id // empty' 2>/dev/null)"
  if [[ -z "$zone_id" ]]; then
    err "Could not find Cloudflare zone for $DOMAIN. API response:"
    echo "$zone_json" | jq . 2>/dev/null || echo "$zone_json"
    return 1
  fi
  set_conf CF_ZONE_ID "$zone_id"
  CF_ZONE_ID="$zone_id"

  subdomain="$(ask "Full subdomain to point to Global Accelerator" "${SUBDOMAIN:-ga.$DOMAIN}")"
  [[ -z "$subdomain" ]] && { err "Subdomain cannot be empty."; return 1; }
  set_conf SUBDOMAIN "$subdomain"
  SUBDOMAIN="$subdomain"

  ttl="$(ask "Cloudflare TTL seconds; use 60 for fast DNS-only rotation" "${CF_TTL:-60}")"
  [[ "$ttl" =~ ^[0-9]+$ ]] || ttl="60"
  set_conf CF_TTL "$ttl"
  CF_TTL="$ttl"

  current_ips=""
  if [[ -n "${CURRENT_ACCELERATOR_ARN:-}" ]]; then
    current_ips="$(get_accelerator_ips "$CURRENT_ACCELERATOR_ARN")"
  fi
  ip1="$(echo "$current_ips" | sed -n '1p')"
  ip2="$(echo "$current_ips" | sed -n '2p')"

  record_json="$(cf_request GET "/zones/$CF_ZONE_ID/dns_records?type=A&name=$SUBDOMAIN")"
  count="$(echo "$record_json" | jq '.result | length' 2>/dev/null || echo 0)"

  if [[ "$count" -ge 2 ]]; then
    id1="$(echo "$record_json" | jq -r '.result[0].id')"
    id2="$(echo "$record_json" | jq -r '.result[1].id')"
    [[ "$count" -gt 2 ]] && warn "Found $count A records for $SUBDOMAIN. This tool will manage the first two only."
    set_conf CF_RECORD_ID_1 "$id1"
    set_conf CF_RECORD_ID_2 "$id2"
    log "Found two existing Cloudflare A records."
  elif [[ "$count" -eq 1 ]]; then
    id1="$(echo "$record_json" | jq -r '.result[0].id')"
    [[ -z "$ip2" ]] && ip2="$(ask "Second initial IPv4 for new second A record" "")"
    [[ -z "$ip2" ]] && { err "Need a second IPv4 to create the second A record."; return 1; }
    id2="$(cf_create_a_record "$SUBDOMAIN" "$ip2")" || return 1
    set_conf CF_RECORD_ID_1 "$id1"
    set_conf CF_RECORD_ID_2 "$id2"
    log "Found one A record and created the second one."
  else
    [[ -z "$ip1" ]] && ip1="$(ask "Initial IPv4 #1 for new A record" "")"
    [[ -z "$ip2" ]] && ip2="$(ask "Initial IPv4 #2 for new A record" "")"
    [[ -z "$ip1" || -z "$ip2" ]] && { err "Need two initial IPv4 addresses."; return 1; }
    id1="$(cf_create_a_record "$SUBDOMAIN" "$ip1")" || return 1
    id2="$(cf_create_a_record "$SUBDOMAIN" "$ip2")" || return 1
    set_conf CF_RECORD_ID_1 "$id1"
    set_conf CF_RECORD_ID_2 "$id2"
    log "Created two A records."
  fi

  # Make sure the two managed records match the current accelerator right now.
  if [[ -n "$ip1" && -n "$ip2" ]]; then
    cloudflare_update_two_records "$ip1" "$ip2" || return 1
  fi

  log "Cloudflare config saved."
}

verify_current_target() {
  load_config
  missing_config CURRENT_ACCELERATOR_ARN || return 1
  if ! aws_cli sts get-caller-identity >/dev/null 2>&1; then
    err "AWS CLI is not authenticated for root/systemd. Run AWS auth/discovery first."
    return 1
  fi
  local json name status enabled ips lcount
  json="$(get_accelerator_json "$CURRENT_ACCELERATOR_ARN")"
  name="$(echo "$json" | jq -r '.Accelerator.Name // empty')"
  [[ -z "$name" ]] && { err "Configured accelerator was not found. Run discovery again."; return 1; }
  status="$(echo "$json" | jq -r '.Accelerator.Status // empty')"
  enabled="$(echo "$json" | jq -r 'if (.Accelerator | has("Enabled")) then .Accelerator.Enabled else empty end')"
  ips="$(get_accelerator_ips "$CURRENT_ACCELERATOR_ARN" | paste -sd ',' -)"
  lcount="$(aws_cli globalaccelerator list-listeners --accelerator-arn "$CURRENT_ACCELERATOR_ARN" --query 'length(Listeners)' --output text 2>/dev/null || echo 0)"

  echo
  echo "${BOLD}Current Global Accelerator target${RESET}"
  echo "  Name:      $name"
  echo "  Status:    $status"
  echo "  Enabled:   $enabled"
  echo "  IPv4s:     ${ips:-not found}"
  echo "  Listeners: $lcount"

  [[ "$lcount" == "0" || "$lcount" == "None" ]] && { err "Current accelerator has no listeners; nothing to clone."; return 1; }
}

refresh_ip() {
  QUIET="${QUIET:-0}"
  load_config
  missing_config CURRENT_ACCELERATOR_ARN ACCELERATOR_NAME_PREFIX CF_API_TOKEN CF_ZONE_ID CF_RECORD_ID_1 CF_RECORD_ID_2 SUBDOMAIN || return 1

  if ! aws_cli sts get-caller-identity >/dev/null 2>&1; then
    err "AWS CLI is not authenticated for root/systemd. Run setup and choose AWS auth/discovery."
    return 1
  fi

  local old_arn old_name old_ips new_arn new_name new_ips ip1 ip2 delay
  old_arn="$CURRENT_ACCELERATOR_ARN"
  old_name="$(get_accelerator_name "$old_arn")"
  [[ -z "$old_name" ]] && { err "Current accelerator not found. Run discovery again."; return 1; }
  old_ips="$(get_accelerator_ips "$old_arn" | paste -sd ',' -)"
  info "Current accelerator: $old_name ($old_ips)"

  new_arn="$(create_replacement_accelerator "$old_arn")"
  if [[ -z "$new_arn" ]]; then
    err "Replacement accelerator creation failed. Old accelerator was not changed."
    return 1
  fi

  new_name="$(get_accelerator_name "$new_arn")"
  new_ips="$(get_accelerator_ips "$new_arn")"
  ip1="$(echo "$new_ips" | sed -n '1p')"
  ip2="$(echo "$new_ips" | sed -n '2p')"

  if [[ -z "$ip1" || -z "$ip2" ]]; then
    warn "New accelerator did not produce two IPv4s. Cleaning it up and keeping old accelerator."
    delete_accelerator_safely "$new_arn" 0
    return 1
  fi

  if ! cloudflare_update_two_records "$ip1" "$ip2"; then
    warn "Cloudflare failed. Cleaning up new accelerator and keeping old accelerator."
    delete_accelerator_safely "$new_arn" 0
    return 1
  fi

  set_conf CURRENT_ACCELERATOR_ARN "$new_arn"
  set_conf CURRENT_ACCELERATOR_NAME "$new_name"

  log "Done: $SUBDOMAIN now points to $ip1 and $ip2"

  if [[ "${DELETE_OLD_ACCELERATOR:-true}" == "true" ]]; then
    delay="${OLD_DELETE_DELAY_SECONDS:-90}"
    delete_accelerator_safely "$old_arn" "$delay"
  else
    warn "Old accelerator was kept: $old_name ($old_ips). Delete it manually when you are done to avoid extra charges."
  fi
}

normalize_interval() {
  local x="$1" n
  x="$(echo "$x" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
  case "$x" in
    *minutes) n="${x%minutes}"; echo "${n}min" ;;
    *minute)  n="${x%minute}";  echo "${n}min" ;;
    *mins)    n="${x%mins}";    echo "${n}min" ;;
    *min)     n="${x%min}";     echo "${n}min" ;;
    *m)       n="${x%m}";       echo "${n}min" ;;
    *hours)   n="${x%hours}";   echo "${n}h" ;;
    *hour)    n="${x%hour}";    echo "${n}h" ;;
    *hrs)     n="${x%hrs}";     echo "${n}h" ;;
    *hr)      n="${x%hr}";      echo "${n}h" ;;
    *h)       n="${x%h}";       echo "${n}h" ;;
    *seconds) n="${x%seconds}"; echo "${n}s" ;;
    *second)  n="${x%second}";  echo "${n}s" ;;
    *sec)     n="${x%sec}";     echo "${n}s" ;;
    *s)       n="${x%s}";       echo "${n}s" ;;
    *)
      if [[ "$x" =~ ^[0-9]+$ ]]; then echo "${x}min"; else echo ""; fi
      ;;
  esac
}

setup_timer() {
  install_self_and_wrapper || return 1
  local raw interval
  raw="$(ask "Refresh interval, examples: 30m, 1h, 90m, 6h" "1h")"
  interval="$(normalize_interval "$raw")"
  if [[ -z "$interval" || ! "$interval" =~ ^[0-9]+(s|min|h)$ ]]; then
    err "Invalid interval. Use examples like 30m, 1h, 90m."
    return 1
  fi

  cat > "/etc/systemd/system/$SERVICE_NAME" <<EOF2
[Unit]
Description=Refresh AWS Global Accelerator and Cloudflare dual A records
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$MANAGER --refresh --quiet
EOF2

  cat > "/etc/systemd/system/$TIMER_NAME" <<EOF2
[Unit]
Description=Run awsgaip automatically

[Timer]
OnBootSec=2min
OnUnitActiveSec=$interval
AccuracySec=30s
Persistent=true
Unit=$SERVICE_NAME

[Install]
WantedBy=timers.target
EOF2

  systemctl daemon-reload
  systemctl enable --now "$TIMER_NAME"
  log "Auto refresh enabled every $interval."
  systemctl list-timers "$TIMER_NAME" --no-pager || true
}

disable_timer() {
  systemctl disable --now "$TIMER_NAME" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$TIMER_NAME" "/etc/systemd/system/$SERVICE_NAME"
  systemctl daemon-reload
  log "Auto refresh disabled."
}

show_config_short() {
  load_config
  echo "${BOLD}Saved config${RESET}"
  echo "  AWS profile:         ${AWS_PROFILE:-default}"
  echo "  GA API region:       ${GA_AWS_REGION:-$DEFAULT_GA_REGION}"
  echo "  Current accelerator: ${CURRENT_ACCELERATOR_NAME:-}"
  echo "  Current ARN:         ${CURRENT_ACCELERATOR_ARN:-}"
  echo "  Replacement prefix:  ${ACCELERATOR_NAME_PREFIX:-}"
  echo "  Delete old:          ${DELETE_OLD_ACCELERATOR:-true}"
  echo "  Delete delay:        ${OLD_DELETE_DELAY_SECONDS:-90}s"
  echo "  Domain:              ${DOMAIN:-}"
  echo "  Subdomain:           ${SUBDOMAIN:-}"
  echo "  CF Zone ID:          ${CF_ZONE_ID:-}"
  echo "  CF Record #1:        ${CF_RECORD_ID_1:-}"
  echo "  CF Record #2:        ${CF_RECORD_ID_2:-}"
  if [[ -n "${CF_API_TOKEN:-}" ]]; then
    echo "  CF Token:            $(mask "$CF_API_TOKEN")"
  fi
}

status() {
  load_config
  show_config_short
  echo

  if require_cmd aws && [[ -n "${CURRENT_ACCELERATOR_ARN:-}" ]]; then
    echo "${BOLD}Global Accelerator status${RESET}"
    if aws_cli sts get-caller-identity >/dev/null 2>&1; then
      local json name status enabled ips dns listeners
      json="$(get_accelerator_json "$CURRENT_ACCELERATOR_ARN")"
      name="$(echo "$json" | jq -r '.Accelerator.Name // empty' 2>/dev/null || true)"
      status="$(echo "$json" | jq -r '.Accelerator.Status // empty' 2>/dev/null || true)"
      enabled="$(echo "$json" | jq -r 'if (.Accelerator | has("Enabled")) then .Accelerator.Enabled else empty end' 2>/dev/null || true)"
      ips="$(get_accelerator_ips "$CURRENT_ACCELERATOR_ARN" | paste -sd ',' -)"
      dns="$(echo "$json" | jq -r '.Accelerator.DnsName // empty' 2>/dev/null || true)"
      listeners="$(aws_cli globalaccelerator list-listeners --accelerator-arn "$CURRENT_ACCELERATOR_ARN" --query 'length(Listeners)' --output text 2>/dev/null || echo '?')"
      echo "  Name:      ${name:-not found}"
      echo "  Status:    ${status:-not found}"
      echo "  Enabled:   ${enabled:-not found}"
      echo "  IPv4s:     ${ips:-not found}"
      echo "  DNS name:  ${dns:-not found}"
      echo "  Listeners: ${listeners:-unknown}"
    else
      warn "AWS status unavailable. Authentication/profile may be missing."
    fi
  else
    warn "Global Accelerator status unavailable. Config may be missing."
  fi

  echo
  if [[ -n "${SUBDOMAIN:-}" ]]; then
    echo "${BOLD}DNS check${RESET}"
    echo "  dig +short $SUBDOMAIN A: $(dig +short "$SUBDOMAIN" A 2>/dev/null | paste -sd ',' - || true)"
  fi

  echo
  echo "${BOLD}Timer status${RESET}"
  systemctl is-enabled "$TIMER_NAME" >/dev/null 2>&1 && echo "  Enabled: yes" || echo "  Enabled: no"
  systemctl is-active "$TIMER_NAME" >/dev/null 2>&1 && echo "  Active:  yes" || echo "  Active:  no"
  systemctl list-timers "$TIMER_NAME" --no-pager 2>/dev/null || true
}

full_setup() {
  install_requirements || return 1
  install_self_and_wrapper || return 1
  discover_accelerator || return 1
  verify_current_target || return 1
  cloudflare_setup || return 1

  if ask_yes_no "Set up automatic refresh now" "y"; then
    setup_timer || return 1
  fi

  echo
  log "Full setup finished. Manual refresh command: awsgaip"
  warn "Use the Cloudflare subdomain in your client/service, not the raw Global Accelerator IPs."
}

show_iam_help() {
  cat <<'EOF'
Minimum-ish AWS permissions for this script:

{
  "Version": "2012-10-17",
  "Statement": [
    {"Effect":"Allow","Action":["sts:GetCallerIdentity"],"Resource":"*"},
    {"Effect":"Allow","Action":[
      "globalaccelerator:ListAccelerators",
      "globalaccelerator:DescribeAccelerator",
      "globalaccelerator:CreateAccelerator",
      "globalaccelerator:UpdateAccelerator",
      "globalaccelerator:DeleteAccelerator",
      "globalaccelerator:ListListeners",
      "globalaccelerator:CreateListener",
      "globalaccelerator:DeleteListener",
      "globalaccelerator:ListEndpointGroups",
      "globalaccelerator:DescribeEndpointGroup",
      "globalaccelerator:CreateEndpointGroup",
      "globalaccelerator:DeleteEndpointGroup"
    ],"Resource":"*"}
  ]
}

Cloudflare token needs: Zone:Zone:Read and Zone:DNS:Edit for the zone.
EOF
}

menu() {
  while true; do
    clear 2>/dev/null || true
    echo "${BOLD}AWS Global Accelerator + Cloudflare Dual-A Rotator${RESET}"
    echo "${DIM}Refresh = create replacement accelerator -> clone config -> update 2 Cloudflare A records -> optionally delete old accelerator.${RESET}"
    echo
    echo "  1) Full setup wizard"
    echo "  2) Install/update required tools"
    echo "  3) AWS auth + discover Global Accelerator"
    echo "  4) Verify selected accelerator"
    echo "  5) Cloudflare setup for two A records"
    echo "  6) Refresh Global Accelerator IPs now"
    echo "  7) Set/change automatic refresh interval"
    echo "  8) Show status"
    echo "  9) Disable automatic refresh"
    echo " 10) Manage/delete a Global Accelerator"
    echo " 11) Show IAM permissions needed"
    echo "  0) Exit"
    echo
    local choice
    read -r -p "Choose: " choice || true
    echo
    case "$choice" in
      1) full_setup; pause ;;
      2) install_requirements; install_self_and_wrapper; pause ;;
      3) discover_accelerator; pause ;;
      4) verify_current_target; pause ;;
      5) cloudflare_setup; pause ;;
      6) refresh_ip; pause ;;
      7) setup_timer; pause ;;
      8) status; pause ;;
      9) disable_timer; pause ;;
      10) manage_accelerators; pause ;;
      11) show_iam_help; pause ;;
      0) exit 0 ;;
      *) warn "Invalid choice"; pause ;;
    esac
  done
}

case "${1:-}" in
  --refresh)
    shift || true
    if [[ "${1:-}" == "--quiet" ]]; then QUIET=1; fi
    refresh_ip
    ;;
  --status)
    status
    ;;
  --iam)
    show_iam_help
    ;;
  --manage|manage)
    manage_accelerators
    ;;
  *)
    menu
    ;;
esac
