#!/usr/bin/env bash
# Vultr Reserved IP + Cloudflare DNS rotator
# Run: bash vultr-cf-ip-rotator.sh

set -uo pipefail

APP_DIR="/opt/refreship-vultr"
CONFIG_FILE="$APP_DIR/refreship-vultr.conf"
MANAGER="$APP_DIR/manager.sh"
WRAPPER="/usr/local/bin/refreship-vultr"
TIMER_NAME="refreship-vultr.timer"
SERVICE_NAME="refreship-vultr.service"
RIP_PREFIX="refreship-rip"
DEFAULT_LINUX_PREFIX="32"
DEFAULT_DELETE_REPLACED_RESERVED_IP="true"
VULTR_CLI_CONFIG="/root/.vultr-cli.yaml"

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "This setup needs root for Vultr CLI config, Linux IP changes, and systemd. Asking sudo..."
  exec sudo bash "$0" "$@"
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

log()  { [[ "${QUIET:-0}" != "1" ]] && echo -e "${GREEN}✔${RESET} $*"; }
info() { [[ "${QUIET:-0}" != "1" ]] && echo -e "${BLUE}➜${RESET} $*"; }
warn() { echo -e "${YELLOW}!${RESET} $*"; }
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

require_cmd() {
  command -v "$1" >/dev/null 2>&1
}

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
  export VULTR_API_KEY="${VULTR_API_KEY:-}"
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

write_vultr_cli_config() {
  load_config
  [[ -z "${VULTR_API_KEY:-}" ]] && return 0
  umask 077
  printf 'api-key: %s\n' "$VULTR_API_KEY" > "$VULTR_CLI_CONFIG"
  chmod 600 "$VULTR_CLI_CONFIG"
}

vc() {
  load_config >/dev/null 2>&1 || true
  export VULTR_API_KEY="${VULTR_API_KEY:-}"
  vultr-cli --config "$VULTR_CLI_CONFIG" "$@"
}

vc_json() {
  load_config >/dev/null 2>&1 || true
  export VULTR_API_KEY="${VULTR_API_KEY:-}"
  vultr-cli --config "$VULTR_CLI_CONFIG" -o json "$@"
}

vultr_api_request() {
  local method="$1" endpoint="$2" data="${3:-}"
  missing_config VULTR_API_KEY || return 1
  if [[ -n "$data" ]]; then
    curl -fsS -X "$method" "https://api.vultr.com/v2$endpoint" \
      -H "Authorization: Bearer $VULTR_API_KEY" \
      -H "Content-Type: application/json" \
      --data "$data"
  else
    curl -fsS -X "$method" "https://api.vultr.com/v2$endpoint" \
      -H "Authorization: Bearer $VULTR_API_KEY" \
      -H "Content-Type: application/json"
  fi
}

jq_instances='def items:
  if type == "array" then .
  elif has("instances") then .instances
  elif has("instance") then [.instance]
  else [] end;
  items'

jq_reserved_ips='def items:
  if type == "array" then .
  elif has("reserved_ips") then .reserved_ips
  elif has("reserved_ip") then [.reserved_ip]
  else [] end;
  items'

install_vultr_cli() {
  if require_cmd vultr-cli; then
    log "vultr-cli already installed: $(vultr-cli version 2>/dev/null | head -n1 || echo installed)"
    return 0
  fi

  info "Installing vultr-cli from the latest GitHub release..."
  local os arch asset_url tmpdir asset
  os="linux"
  case "$(uname -m)" in
    x86_64|amd64) arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    armv7l|armhf) arch="arm" ;;
    i386|i686) arch="386" ;;
    *) err "Unsupported CPU architecture: $(uname -m). Install vultr-cli manually, then rerun."; return 1 ;;
  esac

  local release_json
  release_json="$(curl -fsSL https://api.github.com/repos/vultr/vultr-cli/releases/latest)"
  asset_url="$(echo "$release_json" | jq -r --arg os "$os" --arg arch "$arch" '
    .assets[].browser_download_url
    | select(test($os + "_" + $arch + "\\.tar\\.gz$"))
  ' | head -n1)"
  if [[ -z "$asset_url" || "$asset_url" == "null" ]]; then
    asset_url="$(echo "$release_json" | jq -r --arg os "$os" --arg arch "$arch" '
      .assets[].browser_download_url
      | select(test($os + "_" + $arch))
      | select((test("sha256|checksums|sig|txt") | not))
    ' | head -n1)"
  fi

  if [[ -z "$asset_url" || "$asset_url" == "null" ]]; then
    err "Could not find a vultr-cli release asset for ${os}_${arch}. Install vultr-cli manually."
    return 1
  fi

  tmpdir="$(mktemp -d)"
  asset="$tmpdir/vultr-cli-download"
  curl -fL "$asset_url" -o "$asset"

  if file "$asset" | grep -qi 'gzip compressed'; then
    tar -xzf "$asset" -C "$tmpdir"
    local found
    found="$(find "$tmpdir" -type f -name 'vultr-cli*' -perm -u+x | head -n1 || true)"
    if [[ -z "$found" ]]; then
      found="$(find "$tmpdir" -type f -name 'vultr-cli*' | head -n1 || true)"
      [[ -n "$found" ]] && chmod +x "$found"
    fi
    [[ -z "$found" ]] && { err "Could not find vultr-cli binary in release archive."; rm -rf "$tmpdir"; return 1; }
    install -m 755 "$found" /usr/local/bin/vultr-cli
  elif file "$asset" | grep -qi 'Debian binary package'; then
    dpkg -i "$asset" || { err "dpkg install failed for vultr-cli package."; rm -rf "$tmpdir"; return 1; }
  else
    chmod +x "$asset"
    install -m 755 "$asset" /usr/local/bin/vultr-cli
  fi

  rm -rf "$tmpdir"
  require_cmd vultr-cli || { err "vultr-cli install failed."; return 1; }
  log "Installed vultr-cli: $(vultr-cli version 2>/dev/null | head -n1 || echo installed)"
}

install_requirements() {
  info "Installing required packages..."
  if ! require_cmd apt-get; then
    err "This installer supports Debian/Ubuntu systems with apt-get. Install vultr-cli, jq, curl, dig, iproute2, and systemd manually if your OS is different."
    return 1
  fi

  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y curl jq ca-certificates dnsutils iproute2 systemd-sysv file tar

  install_vultr_cli || return 1
  require_cmd jq || { err "jq install failed."; return 1; }
  require_cmd curl || { err "curl install failed."; return 1; }
  require_cmd ip || { err "iproute2 install failed."; return 1; }
  log "Requirements are ready."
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
  status)
    exec sudo "$MANAGER" --status
    ;;
  *)
    exec sudo "$MANAGER" --refresh "\$@"
    ;;
esac
EOF2
  chmod +x "$WRAPPER"
  log "Installed command: $WRAPPER"

  if [[ "$REAL_USER" != "root" ]]; then
    if ask_yes_no "Allow user '$REAL_USER' to type 'refreship-vultr' without sudo password" "y"; then
      cat > /etc/sudoers.d/refreship-vultr <<EOF2
$REAL_USER ALL=(root) NOPASSWD: $MANAGER, $MANAGER --refresh, $MANAGER --refresh *, $MANAGER --status
EOF2
      chmod 440 /etc/sudoers.d/refreship-vultr
      if visudo -cf /etc/sudoers.d/refreship-vultr >/dev/null; then
        log "Passwordless refreship-vultr command enabled for $REAL_USER."
      else
        rm -f /etc/sudoers.d/refreship-vultr
        warn "Sudoers validation failed. Passwordless mode was not enabled."
      fi
    fi
  fi
}

finish_vultr_discovery() {
  local attached_count="$1"
  if [[ "$attached_count" -eq 0 ]]; then
    warn "No Reserved IP is attached to this instance. Creating and attaching one now..."
    create_or_verify_secondary || return 1
  else
    log "Vultr config saved."
    echo
    show_config_short
  fi
}

vultr_login_and_discover() {
  install_requirements || return 1
  load_config

  local token
  echo
  echo "${BOLD}Vultr API setup${RESET}"
  echo "Create a Vultr API key in the Vultr dashboard, then paste it here."

  if [[ -n "${VULTR_API_KEY:-}" ]]; then
    if ask_yes_no "Keep existing Vultr API key $(mask "$VULTR_API_KEY")" "y"; then
      token="$VULTR_API_KEY"
    else
      token="$(ask_secret "Paste Vultr API key")"
    fi
  else
    token="$(ask_secret "Paste Vultr API key")"
  fi

  [[ -z "$token" ]] && { err "Vultr API key cannot be empty."; return 1; }
  set_conf VULTR_API_KEY "$token"
  VULTR_API_KEY="$token"
  export VULTR_API_KEY
  write_vultr_cli_config

  info "Testing Vultr CLI authentication and listing instances..."
  local instances_json instance_count i choice id label hostname region main_ip status power plan
  instances_json="$(vc_json instance list --per-page 500 2>/tmp/refreship-vultr-instance-list.err || true)"
  if [[ -z "$instances_json" ]] || ! echo "$instances_json" | jq . >/dev/null 2>&1; then
    err "Could not list Vultr instances. CLI/API error:"
    cat /tmp/refreship-vultr-instance-list.err >&2 2>/dev/null || true
    return 1
  fi

  instance_count="$(echo "$instances_json" | jq "$jq_instances | length")"
  if [[ "$instance_count" -eq 0 ]]; then
    err "No Vultr instances found for this API key."
    return 1
  fi

  echo
  echo "${BOLD}Vultr instances${RESET}"
  printf "  %2s) %-24s %-14s %-15s %-12s %-12s %s\n" "#" "Label/Host" "Region" "Main IP" "Status" "Power" "ID"
  for ((i=0; i<instance_count; i++)); do
    id="$(echo "$instances_json" | jq -r "$jq_instances | .[$i].id // empty")"
    label="$(echo "$instances_json" | jq -r "$jq_instances | .[$i].label // empty")"
    hostname="$(echo "$instances_json" | jq -r "$jq_instances | .[$i].hostname // empty")"
    region="$(echo "$instances_json" | jq -r "$jq_instances | .[$i].region // empty")"
    main_ip="$(echo "$instances_json" | jq -r "$jq_instances | .[$i].main_ip // empty")"
    status="$(echo "$instances_json" | jq -r "$jq_instances | .[$i].status // empty")"
    power="$(echo "$instances_json" | jq -r "$jq_instances | .[$i].power_status // empty")"
    plan="$(echo "$instances_json" | jq -r "$jq_instances | .[$i].plan // empty")"
    [[ -z "$label" || "$label" == "null" ]] && label="$hostname"
    [[ -z "$label" || "$label" == "null" ]] && label="-"
    printf "  %2d) %-24s %-14s %-15s %-12s %-12s %s\n" "$((i+1))" "$label" "$region" "$main_ip" "$status" "$power" "$id"
  done

  choice="$(ask "Choose instance number" "1")"
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > instance_count )); then
    err "Invalid instance choice."
    return 1
  fi

  id="$(echo "$instances_json" | jq -r "$jq_instances | .[$((choice-1))].id")"
  label="$(echo "$instances_json" | jq -r "$jq_instances | .[$((choice-1))].label // empty")"
  hostname="$(echo "$instances_json" | jq -r "$jq_instances | .[$((choice-1))].hostname // empty")"
  region="$(echo "$instances_json" | jq -r "$jq_instances | .[$((choice-1))].region")"
  main_ip="$(echo "$instances_json" | jq -r "$jq_instances | .[$((choice-1))].main_ip // empty")"
  plan="$(echo "$instances_json" | jq -r "$jq_instances | .[$((choice-1))].plan // empty")"
  [[ -z "$label" || "$label" == "null" ]] && label="$hostname"

  set_conf INSTANCE_ID "$id"
  set_conf INSTANCE_LABEL "$label"
  set_conf REGION "$region"
  set_conf MAIN_IP "$main_ip"
  set_conf PLAN "$plan"
  set_conf RIP_PREFIX "$RIP_PREFIX"
  set_conf LINUX_PREFIX "$DEFAULT_LINUX_PREFIX"

  echo
  echo "${BOLD}Reserved IPs already attached to this instance${RESET}"
  local rips_json attached_count rip_choice selected_rip_id selected_rip_ip selected_rip_prefix
  if ! rips_json="$(vc_json reserved-ip list --per-page 500 2>/dev/null)"; then
    err "Could not list Reserved IPs for the selected instance."
    return 1
  fi
  if ! echo "$rips_json" | jq -e 'type == "array" or (type == "object" and (has("reserved_ips") or has("reserved_ip")))' >/dev/null 2>&1; then
    err "Vultr returned an invalid Reserved IP list."
    return 1
  fi
  attached_count="$(echo "$rips_json" | jq --arg iid "$id" "$jq_reserved_ips | map(select((.instance_id // \"\") == \$iid)) | length" 2>/dev/null || echo 0)"
  if [[ "$attached_count" -gt 0 ]]; then
    echo "$rips_json" | jq -r --arg iid "$id" "$jq_reserved_ips | map(select((.instance_id // \"\") == \$iid)) | to_entries[] | \"  \(.key + 1)) \(.value.ip // .value.subnet // \"unknown-ip\")  id=\(.value.id)  label=\(.value.label // \"\")\""
    rip_choice="1"
    if [[ "$attached_count" -gt 1 ]]; then
      rip_choice="$(ask "Choose the current Reserved IP to replace" "1")"
      if ! [[ "$rip_choice" =~ ^[0-9]+$ ]] || (( rip_choice < 1 || rip_choice > attached_count )); then
        err "Invalid Reserved IP choice."
        return 1
      fi
    fi
    selected_rip_id="$(echo "$rips_json" | jq -r --arg iid "$id" --argjson n "$rip_choice" "$jq_reserved_ips | map(select((.instance_id // \"\") == \$iid)) | .[\$n - 1].id // empty")"
    selected_rip_ip="$(get_reserved_ip_address "$selected_rip_id")"
    selected_rip_prefix="$(get_reserved_ip_prefix "$selected_rip_id")"
    set_conf CURRENT_RESERVED_IP_ID "$selected_rip_id"
    set_conf CURRENT_RESERVED_IP "$selected_rip_ip"
    set_conf LINUX_PREFIX "$selected_rip_prefix"
    log "Selected existing attached Reserved IP: $selected_rip_ip ($selected_rip_id)"
  else
    echo "  none"
    set_conf CURRENT_RESERVED_IP_ID ""
    set_conf CURRENT_RESERVED_IP ""
  fi

  finish_vultr_discovery "$attached_count" || return 1
}

get_reserved_ip_json() {
  local rip_id="$1"
  [[ -z "$rip_id" ]] && return 0
  vc_json reserved-ip get "$rip_id" 2>/dev/null || true
}

get_reserved_ip_address() {
  local rip_id="$1" json
  json="$(get_reserved_ip_json "$rip_id")"
  [[ -z "$json" ]] && return 0
  echo "$json" | jq -r "$jq_reserved_ips | .[0].ip // .[0].subnet // empty" 2>/dev/null || true
}

get_reserved_ip_prefix() {
  local rip_id="$1" json prefix
  json="$(get_reserved_ip_json "$rip_id")"
  prefix="$(echo "$json" | jq -r "$jq_reserved_ips | .[0].subnet_size // empty" 2>/dev/null || true)"
  if [[ "$prefix" =~ ^[0-9]+$ ]] && (( prefix >= 1 && prefix <= 32 )); then
    echo "$prefix"
  else
    echo "${LINUX_PREFIX:-$DEFAULT_LINUX_PREFIX}"
  fi
}

find_current_managed_reserved_ip_id() {
  load_config
  local rips_json by_saved by_label by_attached
  if ! rips_json="$(vc_json reserved-ip list --per-page 500 2>/dev/null)"; then
    err "Could not list Reserved IPs. I will not create another IP until Vultr responds normally."
    return 1
  fi
  if ! echo "$rips_json" | jq -e 'type == "array" or (type == "object" and (has("reserved_ips") or has("reserved_ip")))' >/dev/null 2>&1; then
    err "Vultr returned an invalid Reserved IP list. I will not create another IP."
    return 1
  fi

  if [[ -n "${CURRENT_RESERVED_IP_ID:-}" ]]; then
    by_saved="$(echo "$rips_json" | jq -r --arg id "$CURRENT_RESERVED_IP_ID" --arg iid "${INSTANCE_ID:-}" "$jq_reserved_ips | map(select(.id == \$id and ((.instance_id // \"\") == \$iid))) | .[0].id // empty" 2>/dev/null || true)"
    [[ -n "$by_saved" ]] && { echo "$by_saved"; return 0; }
  fi

  by_label="$(echo "$rips_json" | jq -r --arg prefix "${RIP_PREFIX:-$RIP_PREFIX}" --arg iid "${INSTANCE_ID:-}" "$jq_reserved_ips | map(select(((.instance_id // \"\") == \$iid) and ((.label // \"\") | startswith(\$prefix)))) | .[0].id // empty" 2>/dev/null || true)"
  [[ -n "$by_label" ]] && { echo "$by_label"; return 0; }

  # Existing Reserved IPs do not necessarily use this tool's label prefix.
  # If the saved ID and label lookup both miss, adopt the first Reserved IP
  # currently attached to the configured instance instead of creating another
  # unmanaged IP on every refresh.
  by_attached="$(echo "$rips_json" | jq -r --arg iid "${INSTANCE_ID:-}" "$jq_reserved_ips | map(select((.instance_id // \"\") == \$iid)) | .[0].id // empty" 2>/dev/null || true)"
  [[ -n "$by_attached" ]] && echo "$by_attached"
  return 0
}

find_reserved_ip_id_by_label() {
  local label="$1" rips_json
  rips_json="$(vc_json reserved-ip list --per-page 500 2>/dev/null || true)"
  echo "$rips_json" | jq -r --arg label "$label" "$jq_reserved_ips | map(select((.label // \"\") == \$label)) | .[0].id // empty" 2>/dev/null || true
}

wait_reserved_ip_id_by_label() {
  local label="$1" attempts="${2:-15}" attempt rip_id
  for ((attempt=1; attempt<=attempts; attempt++)); do
    rip_id="$(find_reserved_ip_id_by_label "$label")"
    if [[ -n "$rip_id" ]]; then
      echo "$rip_id"
      return 0
    fi
    [[ "$attempt" -lt "$attempts" ]] && sleep 2
  done
  return 1
}

create_reserved_ip() {
  load_config
  missing_config VULTR_API_KEY REGION INSTANCE_ID || return 1
  local label="$1" out rip_id rip_ip cli_rc api_data api_out

  info "Creating new Vultr Reserved IP in region '$REGION': $label" >&2
  cli_rc=0
  out="$(vc_json reserved-ip create --region="$REGION" --type="v4" --label="$label" 2>/tmp/refreship-vultr-rip-create.err)" || cli_rc=$?

  if [[ -n "$out" ]] && echo "$out" | jq . >/dev/null 2>&1; then
    rip_id="$(echo "$out" | jq -r "$jq_reserved_ips | .[0].id // empty" 2>/dev/null || true)"
    rip_ip="$(echo "$out" | jq -r "$jq_reserved_ips | .[0].ip // .[0].subnet // empty" 2>/dev/null || true)"
  else
    rip_id=""
  fi

  # Some CLI builds return text or report an error after the API accepted the
  # request. Poll by the unique label before attempting a second create.
  if [[ -z "$rip_id" ]]; then
    rip_id="$(wait_reserved_ip_id_by_label "$label" 15 || true)"
  fi

  # If the CLI command itself failed and no resource appeared, use the
  # documented REST API as a fallback. This avoids depending on a particular
  # vultr-cli output format while still preventing duplicate creates after a
  # successful but poorly formatted CLI response.
  if [[ -z "$rip_id" && "$cli_rc" -ne 0 ]]; then
    api_data="$(jq -n \
      --arg region "$REGION" \
      --arg ip_type "v4" \
      --arg label "$label" \
      '{region:$region,ip_type:$ip_type,label:$label}')"
    api_out="$(vultr_api_request POST "/reserved-ips" "$api_data" 2>/tmp/refreship-vultr-rip-api-create.err || true)"
    rip_id="$(echo "$api_out" | jq -r "$jq_reserved_ips | .[0].id // empty" 2>/dev/null || true)"
    if [[ -n "$rip_id" ]]; then
      out="$api_out"
      rip_ip="$(echo "$api_out" | jq -r "$jq_reserved_ips | .[0].ip // .[0].subnet // empty" 2>/dev/null || true)"
    fi
  fi

  if [[ -z "$rip_id" ]]; then
    err "Reserved IP creation failed or the new ID could not be found. CLI output/error:"
    [[ -n "$out" ]] && echo "$out" >&2
    cat /tmp/refreship-vultr-rip-create.err >&2 2>/dev/null || true
    cat /tmp/refreship-vultr-rip-api-create.err >&2 2>/dev/null || true
    return 1
  fi

  if [[ -z "${rip_ip:-}" ]]; then
    rip_ip="$(get_reserved_ip_address "$rip_id")"
  fi

  echo "$rip_id"
}

wait_reserved_ip_attached() {
  local rip_id="$1" attempts="${2:-20}" attempt json attached_to
  for ((attempt=1; attempt<=attempts; attempt++)); do
    json="$(get_reserved_ip_json "$rip_id")"
    attached_to="$(echo "$json" | jq -r "$jq_reserved_ips | .[0].instance_id // empty" 2>/dev/null || true)"
    if [[ "$attached_to" == "$INSTANCE_ID" ]]; then
      log "Reserved IP $rip_id is attached to instance $INSTANCE_ID."
      return 0
    fi
    if [[ -n "$attached_to" && "$attached_to" != "$INSTANCE_ID" ]]; then
      err "Reserved IP $rip_id is attached to a different instance: $attached_to"
      return 1
    fi
    [[ "$attempt" -lt "$attempts" ]] && sleep 2
  done
  err "Reserved IP $rip_id was not confirmed as attached to instance $INSTANCE_ID."
  return 1
}

attach_reserved_ip_api() {
  local rip_id="$1" data
  data="$(jq -n --arg instance_id "$INSTANCE_ID" '{instance_id:$instance_id}')"
  vultr_api_request POST "/reserved-ips/$rip_id/attach" "$data"
}

attach_reserved_ip() {
  local rip_id="$1"
  local cli_out cli_err
  [[ -z "$rip_id" ]] && { err "attach_reserved_ip called with empty ID"; return 1; }
  missing_config INSTANCE_ID || return 1

  info "Attaching Reserved IP $rip_id to instance $INSTANCE_ID..."
  cli_out="/tmp/refreship-vultr-rip-attach.out"
  cli_err="/tmp/refreship-vultr-rip-attach.err"
  if ! vc reserved-ip attach "$rip_id" --instance-id="$INSTANCE_ID" >"$cli_out" 2>"$cli_err"; then
    warn "vultr-cli attach failed; checking whether the API applied it anyway."
  fi

  if wait_reserved_ip_attached "$rip_id" 10; then
    return 0
  fi

  warn "Reserved IP attach was not confirmed through vultr-cli. Retrying through the Vultr API..."
  if ! attach_reserved_ip_api "$rip_id" >/tmp/refreship-vultr-rip-api-attach.out 2>/tmp/refreship-vultr-rip-api-attach.err; then
    if wait_reserved_ip_attached "$rip_id" 20; then
      return 0
    fi
    err "Vultr API attach failed:"
    cat "$cli_out" >&2 2>/dev/null || true
    cat "$cli_err" >&2 2>/dev/null || true
    cat /tmp/refreship-vultr-rip-api-attach.err >&2 2>/dev/null || true
    return 1
  fi

  wait_reserved_ip_attached "$rip_id" 20 || {
    err "Vultr accepted the attach request but the Reserved IP is still not attached."
    cat "$cli_out" >&2 2>/dev/null || true
    cat "$cli_err" >&2 2>/dev/null || true
    cat /tmp/refreship-vultr-rip-api-attach.out >&2 2>/dev/null || true
    return 1
  }
}

detach_reserved_ip() {
  local rip_id="$1" json attached_to cli_out cli_err
  [[ -z "$rip_id" ]] && return 0
  load_config
  missing_config INSTANCE_ID || return 1

  json="$(get_reserved_ip_json "$rip_id")"
  if [[ -z "$json" ]]; then
    err "Could not inspect Reserved IP $rip_id before detaching."
    return 1
  fi
  attached_to="$(echo "$json" | jq -r "$jq_reserved_ips | .[0].instance_id // empty" 2>/dev/null || true)"
  [[ -z "$attached_to" ]] && return 0
  if [[ "$attached_to" != "$INSTANCE_ID" ]]; then
    err "Reserved IP $rip_id is attached to a different instance: $attached_to"
    return 1
  fi

  info "Detaching old Reserved IP $rip_id..."
  cli_out="/tmp/refreship-vultr-rip-detach.out"
  cli_err="/tmp/refreship-vultr-rip-detach.err"
  vc reserved-ip detach "$rip_id" >"$cli_out" 2>"$cli_err" || true
  if wait_reserved_ip_detached "$rip_id" 10; then
    return 0
  fi

  warn "vultr-cli did not confirm detachment; retrying through the Vultr API..."
  if ! vultr_api_request POST "/reserved-ips/$rip_id/detach" > /tmp/refreship-vultr-rip-api-detach.out 2>/tmp/refreship-vultr-rip-api-detach.err; then
    err "Vultr API detach failed:"
    cat "$cli_out" >&2 2>/dev/null || true
    cat "$cli_err" >&2 2>/dev/null || true
    cat /tmp/refreship-vultr-rip-api-detach.err >&2 2>/dev/null || true
    return 1
  fi
  wait_reserved_ip_detached "$rip_id" 20 || {
    err "Reserved IP $rip_id is still attached after the detach request."
    return 1
  }
}

wait_reserved_ip_detached() {
  local rip_id="$1" attempts="${2:-20}" attempt json attached_to
  for ((attempt=1; attempt<=attempts; attempt++)); do
    json="$(get_reserved_ip_json "$rip_id")"
    if [[ -n "$json" ]]; then
      attached_to="$(echo "$json" | jq -r "$jq_reserved_ips | .[0].instance_id // empty" 2>/dev/null || true)"
      if [[ -z "$attached_to" ]]; then
        log "Reserved IP $rip_id is detached."
        return 0
      fi
    fi
    [[ "$attempt" -lt "$attempts" ]] && sleep 2
  done
  return 1
}

wait_reserved_ip_deleted() {
  local rip_id="$1" attempts="${2:-20}" attempt rips_json exists
  for ((attempt=1; attempt<=attempts; attempt++)); do
    rips_json="$(vc_json reserved-ip list --per-page 500 2>/dev/null || true)"
    if echo "$rips_json" | jq -e 'type == "array" or (type == "object" and (has("reserved_ips") or has("reserved_ip")))' >/dev/null 2>&1; then
      exists="$(echo "$rips_json" | jq -r --arg id "$rip_id" "$jq_reserved_ips | map(select(.id == \$id)) | length" 2>/dev/null || echo 1)"
      if [[ "$exists" == "0" ]]; then
        log "Reserved IP $rip_id is released."
        return 0
      fi
    fi
    [[ "$attempt" -lt "$attempts" ]] && sleep 2
  done
  return 1
}

delete_reserved_ip() {
  local rip_id="$1" api_err
  [[ -z "$rip_id" ]] && return 0
  detach_reserved_ip "$rip_id" || return 1
  info "Releasing Reserved IP $rip_id..."
  api_err="/tmp/refreship-vultr-rip-api-delete.err"
  if ! vultr_api_request DELETE "/reserved-ips/$rip_id" >/tmp/refreship-vultr-rip-api-delete.out 2>"$api_err"; then
    err "Vultr REST delete failed for Reserved IP $rip_id:"
    cat "$api_err" >&2 2>/dev/null || true
    return 1
  fi
  wait_reserved_ip_deleted "$rip_id" 20 || {
    err "Vultr accepted deletion but Reserved IP $rip_id is still listed."
    return 1
  }
}

cleanup_old_managed_reserved_ips() {
  local keep_id="$1" rips_json ids rip_id failed
  failed=0
  rips_json="$(vc_json reserved-ip list --per-page 500 2>/dev/null || true)"
  if ! echo "$rips_json" | jq -e 'type == "array" or (type == "object" and (has("reserved_ips") or has("reserved_ip")))' >/dev/null 2>&1; then
    err "Could not list Reserved IPs while cleaning old toolkit IPs."
    return 1
  fi

  ids="$(echo "$rips_json" | jq -r \
    --arg keep "$keep_id" \
    --arg prefix "${RIP_PREFIX:-refreship-rip}" \
    --arg region "${REGION:-}" \
    "$jq_reserved_ips | .[] | select(.id != \$keep and ((.label // \"\") | startswith(\$prefix)) and ((.region // \"\") == \$region)) | .id" 2>/dev/null || true)"

  while IFS= read -r rip_id; do
    [[ -z "$rip_id" ]] && continue
    info "Cleaning old toolkit Reserved IP: $rip_id"
    if ! delete_reserved_ip "$rip_id"; then
      failed=1
    fi
  done <<< "$ids"

  return "$failed"
}

get_default_iface() {
  ip route show default 2>/dev/null | awk '{print $5; exit}'
}

ensure_linux_ip() {
  local ipaddr="$1" prefix="${2:-$DEFAULT_LINUX_PREFIX}" iface
  [[ -z "$ipaddr" || "$ipaddr" == "null" ]] && { err "No Reserved IP address found."; return 1; }

  iface="$(get_default_iface)"
  if [[ -z "$iface" ]]; then
    err "Could not detect default network interface."
    return 1
  fi

  if ip -o -f inet addr show dev "$iface" | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$ipaddr"; then
    log "Linux already has Reserved IP $ipaddr on $iface."
  else
    info "Adding Reserved IP inside Linux: $ipaddr/$prefix on $iface"
    ip addr add "$ipaddr/$prefix" dev "$iface" || {
      err "Failed to add $ipaddr/$prefix on $iface."
      return 1
    }
    log "Linux IP enabled."
  fi
}

remove_linux_ip() {
  local ipaddr="$1" prefix="${2:-$DEFAULT_LINUX_PREFIX}" iface
  [[ -z "$ipaddr" || "$ipaddr" == "null" ]] && return 0
  iface="$(get_default_iface)"
  [[ -z "$iface" ]] && return 0
  if ip -o -f inet addr show dev "$iface" | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$ipaddr"; then
    info "Removing old Linux IP: $ipaddr/$prefix from $iface"
    ip addr del "$ipaddr/$prefix" dev "$iface" >/dev/null 2>&1 || ip addr del "$ipaddr/32" dev "$iface" >/dev/null 2>&1 || true
  fi
}

create_or_verify_secondary() {
  load_config
  write_vultr_cli_config
  missing_config VULTR_API_KEY INSTANCE_ID REGION || return 1

  local current_id current_ip current_prefix label delete_replaced had_existing
  current_id="$(find_current_managed_reserved_ip_id)" || return 1
  had_existing=0

  if [[ -z "$current_id" ]]; then
    label="${RIP_PREFIX:-$RIP_PREFIX}-initial-$(date +%Y%m%d%H%M%S)"
    current_id="$(create_reserved_ip "$label")" || return 1
    attach_reserved_ip "$current_id" || { delete_reserved_ip "$current_id"; return 1; }
  else
    had_existing=1
    info "Found managed Reserved IP already attached: $current_id"
  fi

  current_ip="$(get_reserved_ip_address "$current_id")"
  current_prefix="$(get_reserved_ip_prefix "$current_id")"
  if [[ -z "$current_ip" ]]; then
    err "Could not read the Reserved IP address for $current_id."
    return 1
  fi

  delete_replaced="${DELETE_REPLACED_RESERVED_IP:-$DEFAULT_DELETE_REPLACED_RESERVED_IP}"
  if (( had_existing )) && [[ -z "${DELETE_REPLACED_RESERVED_IP+x}" ]]; then
    if ask_yes_no "After a successful DNS update, detach and delete the old Reserved IP $current_ip" "y"; then
      delete_replaced="true"
    else
      delete_replaced="false"
      warn "The old Reserved IP will be kept. This can leave multiple Reserved IPs attached or billed."
    fi
    set_conf DELETE_REPLACED_RESERVED_IP "$delete_replaced"
  elif (( ! had_existing )); then
    delete_replaced="${DELETE_REPLACED_RESERVED_IP:-$DEFAULT_DELETE_REPLACED_RESERVED_IP}"
    set_conf DELETE_REPLACED_RESERVED_IP "$delete_replaced"
  fi

  set_conf CURRENT_RESERVED_IP_ID "$current_id"
  set_conf CURRENT_RESERVED_IP "$current_ip"
  set_conf LINUX_PREFIX "$current_prefix"

  echo
  echo "${BOLD}Reserved IP ready${RESET}"
  echo "  Instance:       ${INSTANCE_LABEL:-$INSTANCE_ID}"
  echo "  Instance ID:    $INSTANCE_ID"
  echo "  Region:         $REGION"
  echo "  Reserved IP ID: $current_id"
  echo "  Public IP:      $current_ip"
  echo "  Linux prefix:   /$current_prefix"
  echo "  Delete replaced IP: $delete_replaced"

  ensure_linux_ip "$current_ip" "$current_prefix"

  if [[ -n "${CF_RECORD_ID:-}" && -n "${CF_ZONE_ID:-}" && -n "${CF_API_TOKEN:-}" && -n "${SUBDOMAIN:-}" ]]; then
    if ask_yes_no "Update Cloudflare $SUBDOMAIN to current Reserved IP $current_ip now" "y"; then
      cloudflare_update_record "$current_ip" || return 1
    fi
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

cloudflare_update_record() {
  local new_ip="$1" response success data ttl proxied
  load_config
  missing_config CF_API_TOKEN CF_ZONE_ID CF_RECORD_ID SUBDOMAIN || return 1
  ttl="${CF_TTL:-60}"
  proxied="${CF_PROXIED:-false}"
  data="$(jq -n \
    --arg type "A" \
    --arg name "$SUBDOMAIN" \
    --arg content "$new_ip" \
    --argjson ttl "$ttl" \
    --argjson proxied "$proxied" \
    '{type:$type,name:$name,content:$content,ttl:$ttl,proxied:$proxied}')"

  response="$(cf_request PATCH "/zones/$CF_ZONE_ID/dns_records/$CF_RECORD_ID" "$data")"
  success="$(echo "$response" | jq -r '.success // false' 2>/dev/null)"
  if [[ "$success" != "true" ]]; then
    err "Cloudflare update failed:"
    echo "$response" | jq . 2>/dev/null || echo "$response"
    return 1
  fi
  log "Cloudflare updated: $SUBDOMAIN -> $new_ip"
}

cloudflare_setup() {
  load_config
  local token domain subdomain zone_json zone_id record_json record_id record_count current_ip data response ttl

  echo
  echo "${BOLD}Cloudflare setup${RESET}"
  echo "Token permission needed: Zone:DNS:Edit and Zone:Zone:Read for your domain."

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

  subdomain="$(ask "Full subdomain for VLESS" "${SUBDOMAIN:-vless.$DOMAIN}")"
  [[ -z "$subdomain" ]] && { err "Subdomain cannot be empty."; return 1; }
  set_conf SUBDOMAIN "$subdomain"
  SUBDOMAIN="$subdomain"

  ttl="$(ask "Cloudflare TTL seconds" "${CF_TTL:-60}")"
  [[ "$ttl" =~ ^[0-9]+$ ]] || ttl="60"
  set_conf CF_TTL "$ttl"
  CF_TTL="$ttl"

  set_conf CF_PROXIED "false"
  CF_PROXIED="false"

  record_json="$(cf_request GET "/zones/$CF_ZONE_ID/dns_records?type=A&name=$SUBDOMAIN")"
  record_count="$(echo "$record_json" | jq '.result | length' 2>/dev/null || echo 0)"

  if [[ "$record_count" -gt 0 ]]; then
    record_id="$(echo "$record_json" | jq -r '.result[0].id')"
    set_conf CF_RECORD_ID "$record_id"
    log "Found existing A record for $SUBDOMAIN."
  else
    warn "No A record found for $SUBDOMAIN."
    load_config
    current_ip="${CURRENT_RESERVED_IP:-}"
    if [[ -z "$current_ip" && -n "${CURRENT_RESERVED_IP_ID:-}" ]]; then
      current_ip="$(get_reserved_ip_address "$CURRENT_RESERVED_IP_ID")"
    fi
    current_ip="$(ask "Initial IP for new A record" "${current_ip:-}")"
    [[ -z "$current_ip" ]] && { err "Initial IP cannot be empty."; return 1; }

    if ask_yes_no "Create DNS-only A record $SUBDOMAIN -> $current_ip" "y"; then
      data="$(jq -n \
        --arg type "A" \
        --arg name "$SUBDOMAIN" \
        --arg content "$current_ip" \
        --argjson ttl "$ttl" \
        --argjson proxied false \
        '{type:$type,name:$name,content:$content,ttl:$ttl,proxied:$proxied}')"
      response="$(cf_request POST "/zones/$CF_ZONE_ID/dns_records" "$data")"
      if [[ "$(echo "$response" | jq -r '.success // false')" != "true" ]]; then
        err "Could not create DNS record:"
        echo "$response" | jq . 2>/dev/null || echo "$response"
        return 1
      fi
      record_id="$(echo "$response" | jq -r '.result.id')"
      set_conf CF_RECORD_ID "$record_id"
      log "Created A record."
    else
      err "Cloudflare setup cancelled."
      return 1
    fi
  fi

  log "Cloudflare config saved."
}

refresh_ip() {
  QUIET="${QUIET:-0}"
  load_config
  write_vultr_cli_config
  missing_config VULTR_API_KEY INSTANCE_ID REGION CF_API_TOKEN CF_ZONE_ID CF_RECORD_ID SUBDOMAIN || return 1

  if ! vc_json instance list --per-page 1 >/dev/null 2>&1; then
    err "Vultr CLI is not authenticated. Run the setup menu and choose Vultr API login/discovery."
    return 1
  fi

  local old_id old_ip old_prefix new_label new_id new_ip new_prefix cf_ok
  old_id="$(find_current_managed_reserved_ip_id)" || return 1
  old_ip=""
  old_prefix="${LINUX_PREFIX:-$DEFAULT_LINUX_PREFIX}"
  if [[ -n "$old_id" ]]; then
    old_ip="$(get_reserved_ip_address "$old_id")"
    old_prefix="$(get_reserved_ip_prefix "$old_id")"
  fi

  new_label="${RIP_PREFIX:-$RIP_PREFIX}-$(date +%Y%m%d%H%M%S)"
  new_id="$(create_reserved_ip "$new_label")" || return 1
  attach_reserved_ip "$new_id" || { delete_reserved_ip "$new_id"; return 1; }

  new_ip="$(get_reserved_ip_address "$new_id")"
  new_prefix="$(get_reserved_ip_prefix "$new_id")"
  if [[ -z "$new_ip" ]]; then
    err "Failed to read new Reserved IP. Deleting $new_id."
    detach_reserved_ip "$new_id"
    delete_reserved_ip "$new_id"
    return 1
  fi
  log "New Reserved IP: $new_ip ($new_id)"

  ensure_linux_ip "$new_ip" "$new_prefix" || warn "Vultr attached the IP, but Linux IP add failed. Check network config manually."

  info "Updating Cloudflare: $SUBDOMAIN -> $new_ip"
  if cloudflare_update_record "$new_ip"; then
    cf_ok=1
  else
    cf_ok=0
  fi

  if [[ "$cf_ok" != "1" ]]; then
    warn "Rolling back Vultr attachment because Cloudflare failed."
    remove_linux_ip "$new_ip" "$new_prefix"
    detach_reserved_ip "$new_id"
    delete_reserved_ip "$new_id"
    if [[ -n "$old_id" ]]; then
      attach_reserved_ip "$old_id" || true
      [[ -n "$old_ip" ]] && ensure_linux_ip "$old_ip" "$old_prefix" || true
    fi
    return 1
  fi

  set_conf CURRENT_RESERVED_IP_ID "$new_id"
  set_conf CURRENT_RESERVED_IP "$new_ip"
  set_conf LINUX_PREFIX "$new_prefix"

  if [[ -n "$old_id" && "$old_id" != "$new_id" && "${DELETE_REPLACED_RESERVED_IP:-$DEFAULT_DELETE_REPLACED_RESERVED_IP}" == "true" ]]; then
    remove_linux_ip "$old_ip" "$old_prefix"
    if ! delete_reserved_ip "$old_id"; then
      warn "The new IP is active, but the previous Reserved IP could not be released."
      return 1
    fi
  elif [[ -n "$old_id" && "$old_id" != "$new_id" ]]; then
    warn "Old Reserved IP '$old_id' ($old_ip) was kept by configuration."
  fi

  if [[ "${DELETE_REPLACED_RESERVED_IP:-$DEFAULT_DELETE_REPLACED_RESERVED_IP}" == "true" ]]; then
    if ! cleanup_old_managed_reserved_ips "$new_id"; then
      warn "The new IP is active, but one or more older toolkit Reserved IPs could not be released."
      return 1
    fi
  fi

  log "Done: $SUBDOMAIN now points to $new_ip"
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
Description=Refresh Vultr Reserved IP and Cloudflare DNS
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$MANAGER --refresh --quiet
EOF2

  cat > "/etc/systemd/system/$TIMER_NAME" <<EOF2
[Unit]
Description=Run Vultr refreship automatically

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
  echo "  Provider:            Vultr"
  echo "  Instance:            ${INSTANCE_LABEL:-}"
  echo "  Instance ID:         ${INSTANCE_ID:-}"
  echo "  Region:              ${REGION:-}"
  echo "  Main IP untouched:   ${MAIN_IP:-}"
  echo "  Reserved IP prefix:  ${RIP_PREFIX:-$RIP_PREFIX}"
  echo "  Current RIP ID:      ${CURRENT_RESERVED_IP_ID:-}"
  echo "  Current RIP IP:      ${CURRENT_RESERVED_IP:-}"
  echo "  Delete replaced IP:  ${DELETE_REPLACED_RESERVED_IP:-$DEFAULT_DELETE_REPLACED_RESERVED_IP}"
  echo "  Linux prefix:        /${LINUX_PREFIX:-$DEFAULT_LINUX_PREFIX}"
  echo "  Domain:              ${DOMAIN:-}"
  echo "  Subdomain:           ${SUBDOMAIN:-}"
  echo "  CF Zone ID:          ${CF_ZONE_ID:-}"
  echo "  CF Record ID:        ${CF_RECORD_ID:-}"
  if [[ -n "${VULTR_API_KEY:-}" ]]; then
    echo "  Vultr API key:       $(mask "$VULTR_API_KEY")"
  fi
  if [[ -n "${CF_API_TOKEN:-}" ]]; then
    echo "  CF Token:            $(mask "$CF_API_TOKEN")"
  fi
}

status() {
  load_config
  write_vultr_cli_config
  show_config_short
  echo

  if require_cmd vultr-cli && [[ -n "${VULTR_API_KEY:-}" && -n "${INSTANCE_ID:-}" ]]; then
    echo "${BOLD}Vultr Reserved IP status${RESET}"
    local rips_json count
    rips_json="$(vc_json reserved-ip list --per-page 500 2>/dev/null || echo '{}')"
    count="$(echo "$rips_json" | jq --arg iid "$INSTANCE_ID" "$jq_reserved_ips | map(select((.instance_id // \"\") == \$iid)) | length" 2>/dev/null || echo 0)"
    if [[ "$count" -gt 0 ]]; then
      echo "$rips_json" | jq -r --arg iid "$INSTANCE_ID" "$jq_reserved_ips | map(select((.instance_id // \"\") == \$iid))[] | \"  Reserved IP: \(.ip // .subnet // \"unknown-ip\")  id=\(.id)  label=\(.label // \"\")  region=\(.region // \"\")\""
    else
      echo "  No Reserved IPs attached to configured instance."
    fi
  else
    warn "Vultr status unavailable. CLI/auth/config may be missing."
  fi

  echo
  if [[ -n "${SUBDOMAIN:-}" ]]; then
    echo "${BOLD}DNS check${RESET}"
    echo "  dig +short $SUBDOMAIN: $(dig +short "$SUBDOMAIN" A 2>/dev/null | paste -sd ',' - || true)"
  fi

  echo
  echo "${BOLD}Linux IP check${RESET}"
  if [[ -n "${CURRENT_RESERVED_IP:-}" ]]; then
    ip -o -f inet addr show | grep -F "$CURRENT_RESERVED_IP" || echo "  $CURRENT_RESERVED_IP not currently added to Linux."
  else
    echo "  No current Reserved IP saved."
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
  vultr_login_and_discover || return 1
  create_or_verify_secondary || return 1
  cloudflare_setup || return 1

  load_config
  if [[ -n "${CURRENT_RESERVED_IP:-}" ]]; then
    cloudflare_update_record "$CURRENT_RESERVED_IP" || true
  fi

  if ask_yes_no "Set up automatic refresh now" "y"; then
    setup_timer || return 1
  fi

  echo
  log "Full setup finished. Manual refresh command: refreship-vultr"
  warn "Make sure your VLESS client uses the subdomain, not the raw Vultr IP."
  warn "This keeps the instance main IP untouched; it rotates only the managed Vultr Reserved IP."
}

menu() {
  while true; do
    clear 2>/dev/null || true
    echo "${BOLD}Vultr Reserved IP + Cloudflare DNS Rotator${RESET}"
    echo "${DIM}Main IP stays untouched. A Vultr Reserved IP rotates and Cloudflare A record updates.${RESET}"
    echo
    echo "  1) Full setup wizard"
    echo "  2) Install/update required tools"
    echo "  3) Vultr API key + discover instance"
    echo "  4) Create/verify attached Reserved IP"
    echo "  5) Cloudflare setup"
    echo "  6) Replace current Reserved IP now"
    echo "  7) Set/change automatic refresh interval"
    echo "  8) Show status"
    echo "  9) Disable automatic refresh"
    echo "  0) Exit"
    echo
    local choice
    read -r -p "Choose: " choice || true
    echo
    case "$choice" in
      1) full_setup; pause ;;
      2) install_requirements; install_self_and_wrapper; pause ;;
      3) vultr_login_and_discover; pause ;;
      4) create_or_verify_secondary; pause ;;
      5) cloudflare_setup; pause ;;
      6) refresh_ip; pause ;;
      7) setup_timer; pause ;;
      8) status; pause ;;
      9) disable_timer; pause ;;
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
  *)
    menu
    ;;
esac
