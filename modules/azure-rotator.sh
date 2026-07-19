#!/usr/bin/env bash
# Azure secondary Public IP + Cloudflare DNS rotator
# Run: bash azure-cf-ip-rotator.sh

set -uo pipefail

APP_DIR="/opt/refreship"
CONFIG_FILE="$APP_DIR/refreship.conf"
MANAGER="$APP_DIR/manager.sh"
WRAPPER="/usr/local/bin/refreship"
TIMER_NAME="refreship.timer"
SERVICE_NAME="refreship.service"
DEFAULT_IPCONFIG="vless-secondary"
PIP_PREFIX="refreship-pip"

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "This setup needs root for Azure NIC/Linux IP changes. Asking sudo..."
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

install_requirements() {
  info "Installing required packages..."
  if ! require_cmd apt-get; then
    err "This installer supports Debian/Ubuntu systems with apt-get. Install az, jq, curl, dig manually if your OS is different."
    return 1
  fi

  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y curl jq ca-certificates gnupg lsb-release dnsutils iproute2 systemd-sysv

  if ! require_cmd az; then
    info "Installing Azure CLI from Microsoft's official installer..."
    curl -sL https://aka.ms/InstallAzureCLIDeb | bash
  else
    log "Azure CLI already installed: $(az version --query '"azure-cli"' -o tsv 2>/dev/null || echo installed)"
  fi

  require_cmd az || { err "Azure CLI install failed."; return 1; }
  require_cmd jq || { err "jq install failed."; return 1; }
  require_cmd curl || { err "curl install failed."; return 1; }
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
    if ask_yes_no "Allow user '$REAL_USER' to type 'refreship' without sudo password" "y"; then
      cat > /etc/sudoers.d/refreship <<EOF2
$REAL_USER ALL=(root) NOPASSWD: $MANAGER --refresh, $MANAGER --refresh *, $MANAGER --status, $MANAGER
EOF2
      chmod 440 /etc/sudoers.d/refreship
      if visudo -cf /etc/sudoers.d/refreship >/dev/null; then
        log "Passwordless refreship command enabled for $REAL_USER."
      else
        rm -f /etc/sudoers.d/refreship
        warn "Sudoers validation failed. Passwordless mode was not enabled."
      fi
    fi
  fi
}

azure_login_and_discover() {
  install_requirements || return 1

  info "Opening Azure device-code login. Complete the login in your browser."
  az login --use-device-code || { err "Azure login failed."; return 1; }

  local subs_json sub_count i choice sub_id sub_name
  subs_json="$(az account list -o json)"
  sub_count="$(echo "$subs_json" | jq 'length')"
  if [[ "$sub_count" -eq 0 ]]; then
    err "No Azure subscriptions found."
    return 1
  fi

  echo
  echo "${BOLD}Azure subscriptions${RESET}"
  for ((i=0; i<sub_count; i++)); do
    sub_name="$(echo "$subs_json" | jq -r ".[$i].name")"
    sub_id="$(echo "$subs_json" | jq -r ".[$i].id")"
    local is_default
    is_default="$(echo "$subs_json" | jq -r ".[$i].isDefault")"
    printf "  %2d) %-35s %s" "$((i+1))" "$sub_name" "$sub_id"
    [[ "$is_default" == "true" ]] && printf "  default"
    printf "\n"
  done
  choice="$(ask "Choose subscription number" "1")"
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > sub_count )); then
    err "Invalid subscription choice."
    return 1
  fi
  sub_id="$(echo "$subs_json" | jq -r ".[$((choice-1))].id")"
  sub_name="$(echo "$subs_json" | jq -r ".[$((choice-1))].name")"
  az account set --subscription "$sub_id"
  set_conf AZURE_SUBSCRIPTION_ID "$sub_id"
  set_conf AZURE_SUBSCRIPTION_NAME "$sub_name"

  local vms_json vm_count vm rg loc power public_ips
  vms_json="$(az vm list -d -o json)"
  vm_count="$(echo "$vms_json" | jq 'length')"
  if [[ "$vm_count" -eq 0 ]]; then
    err "No VMs found in this subscription."
    return 1
  fi

  echo
  echo "${BOLD}Virtual machines${RESET}"
  printf "  %2s) %-28s %-24s %-14s %-18s %s\n" "#" "VM" "Resource group" "Location" "Power" "Public IPs"
  for ((i=0; i<vm_count; i++)); do
    vm="$(echo "$vms_json" | jq -r ".[$i].name")"
    rg="$(echo "$vms_json" | jq -r ".[$i].resourceGroup")"
    loc="$(echo "$vms_json" | jq -r ".[$i].location")"
    power="$(echo "$vms_json" | jq -r ".[$i].powerState")"
    public_ips="$(echo "$vms_json" | jq -r ".[$i].publicIps // \"-\"")"
    printf "  %2d) %-28s %-24s %-14s %-18s %s\n" "$((i+1))" "$vm" "$rg" "$loc" "$power" "$public_ips"
  done
  choice="$(ask "Choose VM number" "1")"
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > vm_count )); then
    err "Invalid VM choice."
    return 1
  fi

  vm="$(echo "$vms_json" | jq -r ".[$((choice-1))].name")"
  rg="$(echo "$vms_json" | jq -r ".[$((choice-1))].resourceGroup")"
  loc="$(echo "$vms_json" | jq -r ".[$((choice-1))].location")"

  local vm_json nic_count nic_id nic_name nic_rg nic_loc primary_nic
  vm_json="$(az vm show -g "$rg" -n "$vm" -o json)"
  nic_count="$(echo "$vm_json" | jq '.networkProfile.networkInterfaces | length')"

  echo
  echo "${BOLD}Network interfaces for $vm${RESET}"
  for ((i=0; i<nic_count; i++)); do
    nic_id="$(echo "$vm_json" | jq -r ".networkProfile.networkInterfaces[$i].id")"
    primary_nic="$(echo "$vm_json" | jq -r ".networkProfile.networkInterfaces[$i].primary // false")"
    nic_name="${nic_id##*/}"
    nic_rg="$(echo "$nic_id" | sed -n 's#.*resourceGroups/\([^/]*\)/providers/Microsoft.Network/networkInterfaces/.*#\1#p')"
    printf "  %2d) %-32s resourceGroup=%s" "$((i+1))" "$nic_name" "$nic_rg"
    [[ "$primary_nic" == "true" ]] && printf "  primary"
    printf "\n"
  done
  choice="$(ask "Choose NIC number" "1")"
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > nic_count )); then
    err "Invalid NIC choice."
    return 1
  fi

  nic_id="$(echo "$vm_json" | jq -r ".networkProfile.networkInterfaces[$((choice-1))].id")"
  nic_name="${nic_id##*/}"
  nic_rg="$(echo "$nic_id" | sed -n 's#.*resourceGroups/\([^/]*\)/providers/Microsoft.Network/networkInterfaces/.*#\1#p')"
  nic_loc="$(az network nic show --ids "$nic_id" --query location -o tsv)"

  echo
  echo "${BOLD}Existing IP configurations on $nic_name${RESET}"
  az network nic ip-config list --resource-group "$nic_rg" --nic-name "$nic_name" \
    --query '[].{Name:name,PrivateIP:privateIPAddress,Primary:primary,PublicIP:publicIPAddress.id}' -o table || true

  local ipconfig
  ipconfig="$(ask "Secondary IP config name to use/create" "$DEFAULT_IPCONFIG")"

  set_conf RG "$rg"
  set_conf LOCATION "$nic_loc"
  set_conf VM_NAME "$vm"
  set_conf NIC_RG "$nic_rg"
  set_conf NIC "$nic_name"
  set_conf IPCONFIG "$ipconfig"
  set_conf PUBLIC_IP_SKU "Standard"
  set_conf PUBLIC_IP_ALLOCATION "Static"
  set_conf PIP_PREFIX "$PIP_PREFIX"

  log "Azure config saved."
  echo
  show_config_short
}

get_public_ip_for_pip_name() {
  local pip_name="$1"
  az network public-ip show --resource-group "$RG" --name "$pip_name" --query ipAddress -o tsv 2>/dev/null || true
}

get_public_ip_for_pip_id() {
  local pip_id="$1"
  [[ -z "$pip_id" || "$pip_id" == "null" ]] && return 0
  az network public-ip show --ids "$pip_id" --query ipAddress -o tsv 2>/dev/null || true
}

get_attached_public_ip_id() {
  az network nic ip-config show --resource-group "$NIC_RG" --nic-name "$NIC" --name "$IPCONFIG" \
    --query publicIPAddress.id -o tsv 2>/dev/null || true
}

get_attached_public_ip_name() {
  get_attached_public_ip_id | awk -F/ 'NF{print $NF}' || true
}

get_secondary_private_ip() {
  az network nic ip-config show --resource-group "$NIC_RG" --nic-name "$NIC" --name "$IPCONFIG" \
    --query privateIPAddress -o tsv 2>/dev/null || true
}

ensure_linux_private_ip() {
  local private_ip="$1"
  [[ -z "$private_ip" || "$private_ip" == "null" ]] && { err "No secondary private IP found."; return 1; }

  local iface prefix
  iface="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
  if [[ -z "$iface" ]]; then
    err "Could not detect default network interface."
    return 1
  fi

  prefix="$(ip -o -f inet addr show "$iface" scope global | awk 'NR==1 {split($4,a,"/"); print a[2]}')"
  prefix="${prefix:-24}"

  if ip -o -f inet addr show dev "$iface" | grep -qw "$private_ip"; then
    log "Linux already has secondary private IP $private_ip on $iface."
  else
    info "Adding secondary private IP inside Linux: $private_ip/$prefix on $iface"
    ip addr add "$private_ip/$prefix" dev "$iface"
    log "Linux IP enabled."
  fi
}

create_or_verify_secondary() {
  load_config
  missing_config AZURE_SUBSCRIPTION_ID RG LOCATION NIC_RG NIC IPCONFIG || return 1
  az account set --subscription "$AZURE_SUBSCRIPTION_ID" >/dev/null 2>&1 || true

  info "Checking secondary IP config '$IPCONFIG' on NIC '$NIC'..."
  local ipcfg_json exists primary pip_name private_ip new_pip public_ip
  ipcfg_json="$(az network nic ip-config show --resource-group "$NIC_RG" --nic-name "$NIC" --name "$IPCONFIG" -o json 2>/dev/null || true)"

  if [[ -z "$ipcfg_json" ]]; then
    info "Secondary IP config does not exist. Creating it now."
    new_pip="$PIP_PREFIX-initial-$(date +%Y%m%d%H%M%S)"
    az network public-ip create \
      --resource-group "$RG" \
      --name "$new_pip" \
      --location "$LOCATION" \
      --sku "${PUBLIC_IP_SKU:-Standard}" \
      --allocation-method "${PUBLIC_IP_ALLOCATION:-Static}" \
      --tags refreship=managed \
      >/dev/null

    az network nic ip-config create \
      --resource-group "$NIC_RG" \
      --nic-name "$NIC" \
      --name "$IPCONFIG" \
      --private-ip-address-version IPv4 \
      --public-ip-address "$new_pip" \
      >/dev/null
  else
    primary="$(echo "$ipcfg_json" | jq -r '.primary // false')"
    if [[ "$primary" == "true" ]]; then
      err "'$IPCONFIG' is the PRIMARY NIC config. Refusing to touch it. Use a secondary config name."
      return 1
    fi

    pip_name="$(get_attached_public_ip_name)"
    if [[ -z "$pip_name" || "$pip_name" == "null" ]]; then
      info "Secondary config exists but has no public IP. Creating and attaching one."
      new_pip="$PIP_PREFIX-initial-$(date +%Y%m%d%H%M%S)"
      az network public-ip create \
        --resource-group "$RG" \
        --name "$new_pip" \
        --location "$LOCATION" \
        --sku "${PUBLIC_IP_SKU:-Standard}" \
        --allocation-method "${PUBLIC_IP_ALLOCATION:-Static}" \
        --tags refreship=managed \
        >/dev/null
      az network nic ip-config update \
        --resource-group "$NIC_RG" \
        --nic-name "$NIC" \
        --name "$IPCONFIG" \
        --public-ip-address "$new_pip" \
        >/dev/null
    fi
  fi

  private_ip="$(get_secondary_private_ip)"
  pip_name="$(get_attached_public_ip_name)"
  public_ip="$(get_public_ip_for_pip_name "$pip_name")"

  echo
  echo "${BOLD}Secondary config ready${RESET}"
  echo "  NIC:              $NIC"
  echo "  IP config:        $IPCONFIG"
  echo "  Private IP:       $private_ip"
  echo "  Public IP object: $pip_name"
  echo "  Public IP:        $public_ip"

  ensure_linux_private_ip "$private_ip"

  if [[ -n "${CF_RECORD_ID:-}" && -n "${CF_ZONE_ID:-}" && -n "${CF_API_TOKEN:-}" && -n "${SUBDOMAIN:-}" && -n "$public_ip" ]]; then
    if ask_yes_no "Update Cloudflare $SUBDOMAIN to current secondary public IP $public_ip now" "y"; then
      cloudflare_update_record "$public_ip" || return 1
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
  local token domain subdomain zone_json zone_id record_json record_id record_count create_answer current_pip current_ip data response ttl proxied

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
    current_pip="$(get_attached_public_ip_id 2>/dev/null || true)"
    current_ip=""
    if [[ -n "$current_pip" ]]; then
      current_ip="$(get_public_ip_for_pip_id "$current_pip")"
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
  missing_config AZURE_SUBSCRIPTION_ID RG LOCATION NIC_RG NIC IPCONFIG CF_API_TOKEN CF_ZONE_ID CF_RECORD_ID SUBDOMAIN || return 1

  if ! az account show >/dev/null 2>&1; then
    err "Azure CLI is not logged in for root. Run the setup menu and choose Azure login/discovery."
    return 1
  fi
  az account set --subscription "$AZURE_SUBSCRIPTION_ID" >/dev/null

  local primary private_ip old_pip old_pip_id old_private new_pip new_public_ip cf_ok
  primary="$(az network nic ip-config show --resource-group "$NIC_RG" --nic-name "$NIC" --name "$IPCONFIG" --query 'primary' -o tsv 2>/dev/null || true)"
  if [[ -z "$primary" ]]; then
    err "IP config '$IPCONFIG' does not exist. Run secondary IP setup first."
    return 1
  fi
  if [[ "$primary" == "true" ]]; then
    err "Refusing to rotate primary IP config '$IPCONFIG'."
    return 1
  fi

  old_pip_id="$(get_attached_public_ip_id)"
  old_pip="$(echo "$old_pip_id" | awk -F/ 'NF{print $NF}')"
  old_private="$(get_secondary_private_ip)"

  new_pip="$PIP_PREFIX-$(date +%Y%m%d%H%M%S)"
  info "Creating new Azure Public IP: $new_pip"
  az network public-ip create \
    --resource-group "$RG" \
    --name "$new_pip" \
    --location "$LOCATION" \
    --sku "${PUBLIC_IP_SKU:-Standard}" \
    --allocation-method "${PUBLIC_IP_ALLOCATION:-Static}" \
    --tags refreship=managed \
    >/dev/null

  new_public_ip="$(get_public_ip_for_pip_name "$new_pip")"
  if [[ -z "$new_public_ip" || "$new_public_ip" == "null" ]]; then
    err "Failed to read new public IP. Deleting $new_pip."
    az network public-ip delete --resource-group "$RG" --name "$new_pip" >/dev/null 2>&1 || true
    return 1
  fi
  log "New public IP: $new_public_ip"

  info "Attaching new public IP to secondary config '$IPCONFIG'..."
  az network nic ip-config update \
    --resource-group "$NIC_RG" \
    --nic-name "$NIC" \
    --name "$IPCONFIG" \
    --public-ip-address "$new_pip" \
    >/dev/null

  private_ip="$(get_secondary_private_ip)"
  ensure_linux_private_ip "$private_ip" || true

  info "Updating Cloudflare: $SUBDOMAIN -> $new_public_ip"
  if cloudflare_update_record "$new_public_ip"; then
    cf_ok=1
  else
    cf_ok=0
  fi

  if [[ "$cf_ok" != "1" ]]; then
    warn "Rolling back Azure attachment because Cloudflare failed."
    if [[ -n "$old_pip_id" && "$old_pip_id" != "null" ]]; then
      az network nic ip-config update \
        --resource-group "$NIC_RG" \
        --nic-name "$NIC" \
        --name "$IPCONFIG" \
        --public-ip-address "$old_pip_id" \
        >/dev/null || true
    fi
    az network public-ip delete --resource-group "$RG" --name "$new_pip" >/dev/null 2>&1 || true
    return 1
  fi

  if [[ -n "$old_pip" && "$old_pip" != "null" && "$old_pip" != "$new_pip" ]]; then
    if [[ "$old_pip" == "$PIP_PREFIX"* ]]; then
      info "Deleting old managed Azure Public IP: $old_pip"
      az network public-ip delete --ids "$old_pip_id" >/dev/null 2>&1 || true
    else
      warn "Old public IP '$old_pip' was not created by this tool, so I did not delete it. Delete manually if you want."
    fi
  fi

  if [[ -n "$old_private" && "$old_private" != "$private_ip" ]]; then
    local iface prefix
    iface="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
    prefix="$(ip -o -f inet addr show "$iface" scope global | awk 'NR==1 {split($4,a,"/"); print a[2]}')"
    prefix="${prefix:-24}"
    ip addr del "$old_private/$prefix" dev "$iface" >/dev/null 2>&1 || true
  fi

  log "Done: $SUBDOMAIN now points to $new_public_ip"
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
Description=Refresh Azure secondary Public IP and Cloudflare DNS
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$MANAGER --refresh --quiet
EOF2

  cat > "/etc/systemd/system/$TIMER_NAME" <<EOF2
[Unit]
Description=Run refreship automatically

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
  echo "  Azure subscription: ${AZURE_SUBSCRIPTION_NAME:-} ${AZURE_SUBSCRIPTION_ID:-}"
  echo "  VM:                 ${VM_NAME:-}"
  echo "  VM resource group:  ${RG:-}"
  echo "  Location:           ${LOCATION:-}"
  echo "  NIC resource group: ${NIC_RG:-}"
  echo "  NIC:                ${NIC:-}"
  echo "  Secondary config:   ${IPCONFIG:-}"
  echo "  Domain:             ${DOMAIN:-}"
  echo "  Subdomain:          ${SUBDOMAIN:-}"
  echo "  CF Zone ID:         ${CF_ZONE_ID:-}"
  echo "  CF Record ID:       ${CF_RECORD_ID:-}"
  if [[ -n "${CF_API_TOKEN:-}" ]]; then
    echo "  CF Token:           $(mask "$CF_API_TOKEN")"
  fi
}

status() {
  load_config
  show_config_short
  echo

  if require_cmd az && az account show >/dev/null 2>&1 && [[ -n "${NIC_RG:-}" && -n "${NIC:-}" && -n "${IPCONFIG:-}" ]]; then
    echo "${BOLD}Azure secondary IP status${RESET}"
    local pip_id pip private public
    private="$(get_secondary_private_ip)"
    pip_id="$(get_attached_public_ip_id)"
    pip="$(echo "$pip_id" | awk -F/ 'NF{print $NF}')"
    public="$(get_public_ip_for_pip_id "$pip_id")"
    echo "  Private IP:       ${private:-not found}"
    echo "  Public IP object: ${pip:-not found}"
    echo "  Public IP:        ${public:-not found}"
  else
    warn "Azure status unavailable. Login/config may be missing."
  fi

  echo
  if [[ -n "${SUBDOMAIN:-}" ]]; then
    echo "${BOLD}DNS check${RESET}"
    echo "  dig +short $SUBDOMAIN: $(dig +short "$SUBDOMAIN" A 2>/dev/null | paste -sd ',' - || true)"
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
  azure_login_and_discover || return 1
  create_or_verify_secondary || return 1
  cloudflare_setup || return 1

  local pip public_ip
  load_config
  pip="$(get_attached_public_ip_id)"
  public_ip="$(get_public_ip_for_pip_id "$pip")"
  if [[ -n "$public_ip" ]]; then
    cloudflare_update_record "$public_ip" || true
  fi

  if ask_yes_no "Set up automatic refresh now" "y"; then
    setup_timer || return 1
  fi

  echo
  log "Full setup finished. Manual refresh command: refreship"
  warn "Make sure your VLESS client uses the subdomain, not the raw Azure IP."
}

menu() {
  while true; do
    clear 2>/dev/null || true
    echo "${BOLD}Azure Secondary IP + Cloudflare DNS Rotator${RESET}"
    echo "${DIM}Main IP stays untouched. Secondary Public IP rotates and Cloudflare A record updates.${RESET}"
    echo
    echo "  1) Full setup wizard"
    echo "  2) Install/update required tools"
    echo "  3) Azure login + discover VM/NIC"
    echo "  4) Create/verify secondary IP config"
    echo "  5) Cloudflare setup"
    echo "  6) Refresh IP now"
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
      3) azure_login_and_discover; pause ;;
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
