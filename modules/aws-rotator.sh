#!/usr/bin/env bash
# AWS Elastic IP + Cloudflare DNS rotator
# Run: bash aws-eip-cf-rotator.sh
# Installed command after setup: awsrefreship

set -uo pipefail
export AWS_PAGER=""

APP_DIR="/opt/awsrefreship"
CONFIG_FILE="$APP_DIR/awsrefreship.conf"
MANAGER="$APP_DIR/manager.sh"
WRAPPER="/usr/local/bin/awsrefreship"
TIMER_NAME="awsrefreship.timer"
SERVICE_NAME="awsrefreship.service"
EIP_NAME_PREFIX="awsrefreship-eip"
DEFAULT_TARGET_MODE="secondary"
DEFAULT_LINUX_PREFIX="32"

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "This setup needs root for installing tools, systemd timer, and Linux secondary IP changes. Asking sudo..."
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

aws_cli() {
  local opts=(--no-cli-pager)
  [[ -n "${AWS_PROFILE:-}" && "${AWS_PROFILE:-}" != "default" ]] && opts+=(--profile "$AWS_PROFILE")
  [[ -n "${AWS_REGION:-}" ]] && opts+=(--region "$AWS_REGION")
  AWS_PAGER="" aws "${opts[@]}" "$@"
}

install_requirements() {
  info "Installing required packages..."
  if ! require_cmd apt-get; then
    err "This installer supports Debian/Ubuntu systems with apt-get. Install awscli v2, jq, curl, dig, unzip, and iproute2 manually if your OS is different."
    return 1
  fi

  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y curl jq ca-certificates unzip dnsutils iproute2 systemd-sysv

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
    if ask_yes_no "Allow user '$REAL_USER' to type 'awsrefreship' without sudo password" "y"; then
      cat > /etc/sudoers.d/awsrefreship <<EOF2
$REAL_USER ALL=(root) NOPASSWD: $MANAGER --refresh, $MANAGER --refresh *, $MANAGER --status, $MANAGER
EOF2
      chmod 440 /etc/sudoers.d/awsrefreship
      if visudo -cf /etc/sudoers.d/awsrefreship >/dev/null; then
        log "Passwordless awsrefreship command enabled for $REAL_USER."
      else
        rm -f /etc/sudoers.d/awsrefreship
        warn "Sudoers validation failed. Passwordless mode was not enabled."
      fi
    fi
  fi
}

imds_token() {
  curl -fsS -m 2 -X PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 21600" 2>/dev/null || true
}

imds_get() {
  local path="$1" token
  token="$(imds_token)"
  if [[ -n "$token" ]]; then
    curl -fsS -m 2 -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/$path" 2>/dev/null || true
  else
    curl -fsS -m 2 "http://169.254.169.254/latest/$path" 2>/dev/null || true
  fi
}

detect_local_instance_id() {
  imds_get "meta-data/instance-id"
}

detect_local_region() {
  local doc
  doc="$(imds_get "dynamic/instance-identity/document")"
  echo "$doc" | jq -r '.region // empty' 2>/dev/null || true
}

aws_auth_setup() {
  install_requirements || return 1
  load_config

  local profile region default_region account arn choice
  profile="$(ask "AWS CLI profile name" "${AWS_PROFILE:-default}")"
  [[ -z "$profile" ]] && profile="default"
  set_conf AWS_PROFILE "$profile"
  AWS_PROFILE="$profile"

  default_region="${AWS_REGION:-}"
  [[ -z "$default_region" ]] && default_region="$(detect_local_region)"
  if [[ -z "$default_region" ]]; then
    default_region="$(aws configure get region --profile "$profile" 2>/dev/null || true)"
  fi
  [[ -z "$default_region" || "$default_region" == "None" ]] && default_region="us-east-1"
  region="$(ask "AWS region to manage, example: eu-central-1" "$default_region")"
  [[ -z "$region" ]] && { err "AWS region cannot be empty."; return 1; }
  set_conf AWS_REGION "$region"
  AWS_REGION="$region"

  if account="$(aws_cli sts get-caller-identity --query Account --output text 2>/dev/null)"; then
    arn="$(aws_cli sts get-caller-identity --query Arn --output text 2>/dev/null || true)"
    log "AWS authentication works. Account: $account"
    echo "  ARN: ${arn:-unknown}"
    return 0
  fi

  warn "AWS CLI is not authenticated for profile '$profile'."
  echo
  echo "Choose how to configure AWS CLI for root/systemd:"
  echo "  1) aws configure        (access key + secret)"
  echo "  2) aws configure sso    (browser/SSO login)"
  echo "  3) Use EC2 IAM role / already configured, just test again"
  echo "  0) Cancel"
  choice="$(ask "Choose" "1")"
  case "$choice" in
    1)
      aws configure --profile "$profile" || return 1
      ;;
    2)
      aws configure sso --profile "$profile" || return 1
      aws sso login --profile "$profile" || return 1
      ;;
    3)
      ;;
    0)
      return 1
      ;;
    *)
      err "Invalid choice."
      return 1
      ;;
  esac

  if account="$(aws_cli sts get-caller-identity --query Account --output text 2>/dev/null)"; then
    arn="$(aws_cli sts get-caller-identity --query Arn --output text 2>/dev/null || true)"
    log "AWS authentication works. Account: $account"
    echo "  ARN: ${arn:-unknown}"
  else
    err "AWS authentication still failed. Check IAM permissions/profile/region."
    return 1
  fi
}

jq_name_tag() {
  jq -r '([.Tags[]? | select(.Key=="Name") | .Value][0]) // "-"'
}

discover_aws_resources() {
  aws_auth_setup || return 1
  load_config

  local instances_json count i local_instance default_choice choice instance_id name state az priv pub vpc subnet enis
  info "Discovering EC2 instances in $AWS_REGION..."
  instances_json="$(aws_cli ec2 describe-instances \
    --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[]' \
    --output json)" || { err "Could not list EC2 instances."; return 1; }
  count="$(echo "$instances_json" | jq 'length')"
  if [[ "$count" -eq 0 ]]; then
    err "No EC2 instances found in region $AWS_REGION."
    return 1
  fi

  local_instance="$(detect_local_instance_id)"
  default_choice="1"
  echo
  echo "${BOLD}EC2 instances in $AWS_REGION${RESET}"
  printf "  %2s) %-21s %-24s %-12s %-14s %-16s %-15s %s\n" "#" "Instance ID" "Name" "State" "AZ" "Private IP" "Public IP" "ENIs"
  for ((i=0; i<count; i++)); do
    instance_id="$(echo "$instances_json" | jq -r ".[$i].InstanceId")"
    name="$(echo "$instances_json" | jq -r ".[$i] | ([.Tags[]? | select(.Key==\"Name\") | .Value][0]) // \"-\"")"
    state="$(echo "$instances_json" | jq -r ".[$i].State.Name")"
    az="$(echo "$instances_json" | jq -r ".[$i].Placement.AvailabilityZone")"
    priv="$(echo "$instances_json" | jq -r ".[$i].PrivateIpAddress // \"-\"")"
    pub="$(echo "$instances_json" | jq -r ".[$i].PublicIpAddress // \"-\"")"
    enis="$(echo "$instances_json" | jq -r ".[$i].NetworkInterfaces | length")"
    [[ -n "$local_instance" && "$local_instance" == "$instance_id" ]] && default_choice="$((i+1))"
    printf "  %2d) %-21s %-24s %-12s %-14s %-16s %-15s %s" "$((i+1))" "$instance_id" "$name" "$state" "$az" "$priv" "$pub" "$enis"
    [[ -n "$local_instance" && "$local_instance" == "$instance_id" ]] && printf "  this-server"
    printf "\n"
  done

  choice="$(ask "Choose instance number" "$default_choice")"
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > count )); then
    err "Invalid instance choice."
    return 1
  fi
  instance_id="$(echo "$instances_json" | jq -r ".[$((choice-1))].InstanceId")"
  name="$(echo "$instances_json" | jq -r ".[$((choice-1))] | ([.Tags[]? | select(.Key==\"Name\") | .Value][0]) // \"-\"")"

  local enis_json eni_count eni_id dev mac primary_private ips public_ips attachment_idx
  enis_json="$(aws_cli ec2 describe-network-interfaces \
    --filters "Name=attachment.instance-id,Values=$instance_id" \
    --output json)" || { err "Could not list network interfaces."; return 1; }
  eni_count="$(echo "$enis_json" | jq '.NetworkInterfaces | length')"
  if [[ "$eni_count" -eq 0 ]]; then
    err "No ENIs found for $instance_id."
    return 1
  fi

  echo
  echo "${BOLD}Network interfaces for $instance_id${RESET}"
  printf "  %2s) %-22s %-6s %-18s %-18s %-16s %s\n" "#" "ENI" "dev" "MAC" "Primary private" "Subnet" "Private/Public IPs"
  for ((i=0; i<eni_count; i++)); do
    eni_id="$(echo "$enis_json" | jq -r ".NetworkInterfaces[$i].NetworkInterfaceId")"
    attachment_idx="$(echo "$enis_json" | jq -r ".NetworkInterfaces[$i].Attachment.DeviceIndex // \"-\"")"
    mac="$(echo "$enis_json" | jq -r ".NetworkInterfaces[$i].MacAddress")"
    primary_private="$(echo "$enis_json" | jq -r ".NetworkInterfaces[$i].PrivateIpAddresses[] | select(.Primary==true) | .PrivateIpAddress")"
    subnet="$(echo "$enis_json" | jq -r ".NetworkInterfaces[$i].SubnetId")"
    ips="$(echo "$enis_json" | jq -r ".NetworkInterfaces[$i].PrivateIpAddresses[] | (.PrivateIpAddress + \"=>\" + (.Association.PublicIp // \"-\"))" | paste -sd ',' -)"
    printf "  %2d) %-22s %-6s %-18s %-18s %-16s %s\n" "$((i+1))" "$eni_id" "$attachment_idx" "$mac" "$primary_private" "$subnet" "$ips"
  done
  choice="$(ask "Choose ENI number" "1")"
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > eni_count )); then
    err "Invalid ENI choice."
    return 1
  fi

  local eni_json mode_choice mode private_choice secondary_count all_count selected_private is_primary release_unmanaged
  eni_json="$(echo "$enis_json" | jq ".NetworkInterfaces[$((choice-1))]")"
  eni_id="$(echo "$eni_json" | jq -r '.NetworkInterfaceId')"
  mac="$(echo "$eni_json" | jq -r '.MacAddress')"
  subnet="$(echo "$eni_json" | jq -r '.SubnetId')"
  vpc="$(echo "$eni_json" | jq -r '.VpcId')"
  primary_private="$(echo "$eni_json" | jq -r '.PrivateIpAddresses[] | select(.Primary==true) | .PrivateIpAddress')"

  echo
  echo "${BOLD}Rotation target mode${RESET}"
  echo "  1) Secondary private IP mode  (recommended; main EC2 public IP stays untouched)"
  echo "  2) Replace EIP on a chosen existing private IP  (advanced; can interrupt SSH if primary)"
  mode_choice="$(ask "Choose mode" "1")"
  case "$mode_choice" in
    1)
      mode="secondary"
      secondary_count="$(echo "$eni_json" | jq '[.PrivateIpAddresses[] | select(.Primary!=true)] | length')"
      if [[ "$secondary_count" -gt 0 ]]; then
        echo
        echo "${BOLD}Existing secondary private IPs${RESET}"
        for ((i=0; i<secondary_count; i++)); do
          selected_private="$(echo "$eni_json" | jq -r "[.PrivateIpAddresses[] | select(.Primary!=true)][$i].PrivateIpAddress")"
          pub="$(echo "$eni_json" | jq -r "[.PrivateIpAddresses[] | select(.Primary!=true)][$i].Association.PublicIp // \"-\"")"
          printf "  %2d) %-16s public=%s\n" "$((i+1))" "$selected_private" "$pub"
        done
        echo "  C) Create a new secondary private IP automatically"
        private_choice="$(ask "Choose secondary private IP number or C" "C")"
        if [[ "$private_choice" =~ ^[Cc]$ ]]; then
          selected_private="AUTO"
        elif [[ "$private_choice" =~ ^[0-9]+$ ]] && (( private_choice >= 1 && private_choice <= secondary_count )); then
          selected_private="$(echo "$eni_json" | jq -r "[.PrivateIpAddresses[] | select(.Primary!=true)][$((private_choice-1))].PrivateIpAddress")"
        else
          err "Invalid secondary private IP choice."
          return 1
        fi
      else
        selected_private="AUTO"
        log "No secondary private IPs found. Setup will create one automatically."
      fi
      set_conf AWS_TARGET_MODE "$mode"
      set_conf AWS_PRIVATE_IP "$selected_private"
      set_conf RELEASE_OLD_UNMANAGED "false"
      ;;
    2)
      mode="replace"
      all_count="$(echo "$eni_json" | jq '.PrivateIpAddresses | length')"
      echo
      echo "${BOLD}Private IPs on $eni_id${RESET}"
      for ((i=0; i<all_count; i++)); do
        selected_private="$(echo "$eni_json" | jq -r ".PrivateIpAddresses[$i].PrivateIpAddress")"
        is_primary="$(echo "$eni_json" | jq -r ".PrivateIpAddresses[$i].Primary")"
        pub="$(echo "$eni_json" | jq -r ".PrivateIpAddresses[$i].Association.PublicIp // \"-\"")"
        printf "  %2d) %-16s primary=%-5s public=%s\n" "$((i+1))" "$selected_private" "$is_primary" "$pub"
      done
      private_choice="$(ask "Choose private IP number to replace/rotate its EIP" "1")"
      if ! [[ "$private_choice" =~ ^[0-9]+$ ]] || (( private_choice < 1 || private_choice > all_count )); then
        err "Invalid private IP choice."
        return 1
      fi
      selected_private="$(echo "$eni_json" | jq -r ".PrivateIpAddresses[$((private_choice-1))].PrivateIpAddress")"
      is_primary="$(echo "$eni_json" | jq -r ".PrivateIpAddresses[$((private_choice-1))].Primary")"
      if [[ "$is_primary" == "true" ]]; then
        warn "You selected the PRIMARY private IP. Rotating this EIP can drop your current SSH session if you connect through it."
        ask_yes_no "I understand; continue with primary EIP replacement" "n" || return 1
      fi
      release_unmanaged="false"
      if ask_yes_no "Release the old EIP even if this tool did not create it? Dangerous if you care about that IP" "n"; then
        release_unmanaged="true"
      fi
      set_conf AWS_TARGET_MODE "$mode"
      set_conf AWS_PRIVATE_IP "$selected_private"
      set_conf RELEASE_OLD_UNMANAGED "$release_unmanaged"
      ;;
    *)
      err "Invalid mode choice."
      return 1
      ;;
  esac

  set_conf AWS_INSTANCE_ID "$instance_id"
  set_conf AWS_INSTANCE_NAME "$name"
  set_conf AWS_ENI_ID "$eni_id"
  set_conf AWS_ENI_MAC "$mac"
  set_conf AWS_SUBNET_ID "$subnet"
  set_conf AWS_VPC_ID "$vpc"
  set_conf EIP_NAME_PREFIX "$EIP_NAME_PREFIX"
  set_conf LINUX_PREFIX "$DEFAULT_LINUX_PREFIX"
  set_conf RELEASE_OLD_MANAGED "true"

  log "AWS EC2/ENI config saved."
  echo
  show_config_short
}

private_ip_exists_on_eni() {
  local ip="$1" n
  n="$(aws_cli ec2 describe-network-interfaces --network-interface-ids "$AWS_ENI_ID" \
    --query "NetworkInterfaces[0].PrivateIpAddresses[?PrivateIpAddress=='$ip'] | length(@)" \
    --output text 2>/dev/null || echo 0)"
  [[ "$n" != "0" && "$n" != "None" ]]
}

private_ip_is_primary() {
  local ip="$1" v
  v="$(aws_cli ec2 describe-network-interfaces --network-interface-ids "$AWS_ENI_ID" \
    --query "NetworkInterfaces[0].PrivateIpAddresses[?PrivateIpAddress=='$ip'].Primary | [0]" \
    --output text 2>/dev/null || true)"
  [[ "$v" == "True" || "$v" == "true" ]]
}

assign_new_secondary_private_ip() {
  local json ip
  info "Assigning a new secondary private IPv4 to $AWS_ENI_ID..."
  json="$(aws_cli ec2 assign-private-ip-addresses \
    --network-interface-id "$AWS_ENI_ID" \
    --secondary-private-ip-address-count 1 \
    --output json)" || { err "Could not assign secondary private IP. Check instance type/IP quota/subnet capacity."; return 1; }
  ip="$(echo "$json" | jq -r '.AssignedPrivateIpAddresses[0].PrivateIpAddress // empty')"
  if [[ -z "$ip" ]]; then
    # Fallback for unusual CLI output: pick the newest secondary without an EIP.
    ip="$(aws_cli ec2 describe-network-interfaces --network-interface-ids "$AWS_ENI_ID" \
      --query 'NetworkInterfaces[0].PrivateIpAddresses[?Primary==`false` && !Association].PrivateIpAddress | [-1]' \
      --output text 2>/dev/null || true)"
  fi
  [[ -z "$ip" || "$ip" == "None" ]] && { err "AWS assigned a private IP but I could not read it."; return 1; }
  set_conf AWS_PRIVATE_IP "$ip"
  AWS_PRIVATE_IP="$ip"
  log "Secondary private IP assigned: $ip"
}

find_linux_iface_for_eni() {
  local mac="${AWS_ENI_MAC:-}" p iface
  if [[ -n "$mac" ]]; then
    mac="$(echo "$mac" | tr '[:upper:]' '[:lower:]')"
    for p in /sys/class/net/*/address; do
      [[ -f "$p" ]] || continue
      if [[ "$(tr '[:upper:]' '[:lower:]' < "$p")" == "$mac" ]]; then
        iface="$(basename "$(dirname "$p")")"
        echo "$iface"
        return 0
      fi
    done
  fi
  ip route show default 2>/dev/null | awk '{print $5; exit}'
}

ensure_linux_private_ip() {
  local private_ip="$1" local_id iface prefix
  [[ -z "$private_ip" || "$private_ip" == "AUTO" || "$private_ip" == "None" ]] && return 0

  local_id="$(detect_local_instance_id)"
  if [[ -z "$local_id" ]]; then
    warn "This does not look like the target EC2 instance, so I cannot add $private_ip inside Linux. Run this script on the EC2 instance or add the IP manually."
    return 0
  fi
  if [[ -n "${AWS_INSTANCE_ID:-}" && "$local_id" != "$AWS_INSTANCE_ID" ]]; then
    warn "This script is running on $local_id, not target $AWS_INSTANCE_ID. Skipping Linux private IP add."
    return 0
  fi

  iface="$(find_linux_iface_for_eni)"
  if [[ -z "$iface" ]]; then
    warn "Could not detect Linux interface for $AWS_ENI_ID. Add $private_ip manually inside the instance."
    return 0
  fi

  if ip -o -f inet addr show dev "$iface" | grep -qE "[[:space:]]${private_ip}/"; then
    log "Linux already has $private_ip on $iface."
  else
    prefix="${LINUX_PREFIX:-$DEFAULT_LINUX_PREFIX}"
    info "Adding secondary private IP inside Linux: $private_ip/$prefix on $iface"
    ip addr add "$private_ip/$prefix" dev "$iface" || { warn "Linux IP add failed. You may need to add $private_ip manually or via netplan/cloud-init."; return 0; }
    log "Linux IP enabled."
  fi
}

get_target_address_json() {
  aws_cli ec2 describe-addresses \
    --filters "Name=network-interface-id,Values=$AWS_ENI_ID" "Name=private-ip-address,Values=$AWS_PRIVATE_IP" \
    --query 'Addresses[0]' \
    --output json 2>/dev/null || true
}

get_current_target_public_ip() {
  local json
  json="$(get_target_address_json)"
  echo "$json" | jq -r '.PublicIp // empty' 2>/dev/null || true
}

get_current_target_allocation_id() {
  local json
  json="$(get_target_address_json)"
  echo "$json" | jq -r '.AllocationId // empty' 2>/dev/null || true
}

get_current_target_association_id() {
  local json
  json="$(get_target_address_json)"
  echo "$json" | jq -r '.AssociationId // empty' 2>/dev/null || true
}

allocation_is_managed() {
  local allocation_id="$1" n
  [[ -z "$allocation_id" || "$allocation_id" == "None" ]] && return 1
  n="$(aws_cli ec2 describe-addresses --allocation-ids "$allocation_id" \
    --query "Addresses[0].Tags[?Key=='refreship' && Value=='managed'] | length(@)" \
    --output text 2>/dev/null || echo 0)"
  [[ "$n" != "0" && "$n" != "None" ]]
}

allocation_public_ip() {
  local allocation_id="$1"
  aws_cli ec2 describe-addresses --allocation-ids "$allocation_id" --query 'Addresses[0].PublicIp' --output text 2>/dev/null || true
}

allocate_managed_eip() {
  local stamp json allocation_id public_ip name
  stamp="$(date +%Y%m%d%H%M%S)"
  name="${EIP_NAME_PREFIX:-awsrefreship-eip}-$stamp"
  info "Allocating new Elastic IP: $name" >&2
  json="$(aws_cli ec2 allocate-address --domain vpc --output json)" || { err "Elastic IP allocation failed. Check EIP quota and AWS billing/permissions."; return 1; }
  allocation_id="$(echo "$json" | jq -r '.AllocationId // empty')"
  public_ip="$(echo "$json" | jq -r '.PublicIp // empty')"
  if [[ -z "$allocation_id" || -z "$public_ip" ]]; then
    err "Could not read newly allocated EIP details. AWS response:"
    echo "$json" | jq . 2>/dev/null || echo "$json"
    return 1
  fi
  aws_cli ec2 create-tags --resources "$allocation_id" --tags \
    "Key=Name,Value=$name" \
    "Key=refreship,Value=managed" \
    "Key=managed-by,Value=awsrefreship" \
    >/dev/null 2>&1 || warn "Could not tag $allocation_id, but allocation succeeded." >&2
  echo "$allocation_id $public_ip"
}

associate_eip_to_target() {
  local allocation_id="$1" attempt out errfile
  errfile="$(mktemp)"
  for attempt in 1 2 3 4 5 6 7 8; do
    out="$(aws_cli ec2 associate-address \
      --allocation-id "$allocation_id" \
      --network-interface-id "$AWS_ENI_ID" \
      --private-ip-address "$AWS_PRIVATE_IP" \
      --allow-reassociation \
      --query 'AssociationId' \
      --output text 2>"$errfile")"
    if [[ $? -eq 0 && -n "$out" && "$out" != "None" ]]; then
      rm -f "$errfile"
      echo "$out"
      return 0
    fi
    sleep 2
  done
  err "Could not associate $allocation_id to $AWS_ENI_ID / $AWS_PRIVATE_IP:"
  cat "$errfile" >&2 || true
  rm -f "$errfile"
  return 1
}

disassociate_address() {
  local association_id="$1"
  [[ -z "$association_id" || "$association_id" == "None" ]] && return 0
  info "Disassociating old EIP association: $association_id"
  aws_cli ec2 disassociate-address --association-id "$association_id" >/dev/null 2>&1 || warn "Disassociate failed or was already done: $association_id"
  sleep 2
}

release_eip_safely() {
  local allocation_id="$1" assoc attempt
  [[ -z "$allocation_id" || "$allocation_id" == "None" ]] && return 0
  assoc="$(aws_cli ec2 describe-addresses --allocation-ids "$allocation_id" --query 'Addresses[0].AssociationId' --output text 2>/dev/null || true)"
  if [[ -n "$assoc" && "$assoc" != "None" ]]; then
    disassociate_address "$assoc"
  fi
  info "Releasing Elastic IP allocation: $allocation_id"
  for attempt in 1 2 3 4 5; do
    if aws_cli ec2 release-address --allocation-id "$allocation_id" >/dev/null 2>&1; then
      log "Released $allocation_id."
      return 0
    fi
    sleep 2
  done
  warn "Could not release $allocation_id. Check it manually to avoid idle EIP charges."
}

ensure_target_ready() {
  load_config
  missing_config AWS_REGION AWS_ENI_ID AWS_TARGET_MODE AWS_PRIVATE_IP || return 1

  if [[ "${AWS_PRIVATE_IP:-}" == "AUTO" ]]; then
    if [[ "${AWS_TARGET_MODE:-}" != "secondary" ]]; then
      err "AWS_PRIVATE_IP is AUTO but target mode is not secondary. Run discovery again."
      return 1
    fi
    assign_new_secondary_private_ip || return 1
  fi

  if ! private_ip_exists_on_eni "$AWS_PRIVATE_IP"; then
    if [[ "${AWS_TARGET_MODE:-}" == "secondary" ]]; then
      info "Configured secondary private IP $AWS_PRIVATE_IP is not on $AWS_ENI_ID. Assigning it now."
      aws_cli ec2 assign-private-ip-addresses --network-interface-id "$AWS_ENI_ID" --private-ip-addresses "$AWS_PRIVATE_IP" >/dev/null || return 1
    else
      err "Configured private IP $AWS_PRIVATE_IP is not assigned to $AWS_ENI_ID. Run discovery again."
      return 1
    fi
  fi

  if [[ "${AWS_TARGET_MODE:-}" == "secondary" ]]; then
    if private_ip_is_primary "$AWS_PRIVATE_IP"; then
      err "$AWS_PRIVATE_IP is primary, but target mode is secondary. Refusing. Run discovery again."
      return 1
    fi
    ensure_linux_private_ip "$AWS_PRIVATE_IP" || true
  fi
}

create_or_verify_target() {
  load_config
  missing_config AWS_REGION AWS_ENI_ID AWS_TARGET_MODE AWS_PRIVATE_IP || return 1
  aws_cli sts get-caller-identity >/dev/null 2>&1 || { err "AWS CLI is not authenticated. Run AWS auth/discovery first."; return 1; }
  ensure_target_ready || return 1

  local current_json allocation_id association_id public_ip new_info new_allocation new_public new_assoc
  current_json="$(get_target_address_json)"
  allocation_id="$(echo "$current_json" | jq -r '.AllocationId // empty' 2>/dev/null || true)"
  association_id="$(echo "$current_json" | jq -r '.AssociationId // empty' 2>/dev/null || true)"
  public_ip="$(echo "$current_json" | jq -r '.PublicIp // empty' 2>/dev/null || true)"

  if [[ -n "$allocation_id" && -n "$association_id" && -n "$public_ip" ]]; then
    log "Target already has Elastic IP: $public_ip ($allocation_id)"
  else
    warn "Target has no Elastic IP. Creating and attaching one now."
    new_info="$(allocate_managed_eip)" || return 1
    new_allocation="$(echo "$new_info" | awk '{print $1}')"
    new_public="$(echo "$new_info" | awk '{print $2}')"
    new_assoc="$(associate_eip_to_target "$new_allocation")" || { release_eip_safely "$new_allocation"; return 1; }
    allocation_id="$new_allocation"
    association_id="$new_assoc"
    public_ip="$new_public"
    log "Elastic IP attached: $public_ip ($allocation_id / $association_id)"
  fi

  echo
  echo "${BOLD}AWS target ready${RESET}"
  echo "  Mode:             ${AWS_TARGET_MODE:-}"
  echo "  Region:           ${AWS_REGION:-}"
  echo "  Instance:         ${AWS_INSTANCE_ID:-} ${AWS_INSTANCE_NAME:-}"
  echo "  ENI:              ${AWS_ENI_ID:-}"
  echo "  Private IP:       ${AWS_PRIVATE_IP:-}"
  echo "  Elastic IP:       ${public_ip:-not found}"
  echo "  Allocation ID:    ${allocation_id:-not found}"
  echo "  Association ID:   ${association_id:-not found}"

  if [[ -n "${CF_RECORD_ID:-}" && -n "${CF_ZONE_ID:-}" && -n "${CF_API_TOKEN:-}" && -n "${SUBDOMAIN:-}" && -n "$public_ip" ]]; then
    if ask_yes_no "Update Cloudflare $SUBDOMAIN to current Elastic IP $public_ip now" "y"; then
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

  subdomain="$(ask "Full subdomain for VLESS/service" "${SUBDOMAIN:-vless.$DOMAIN}")"
  [[ -z "$subdomain" ]] && { err "Subdomain cannot be empty."; return 1; }
  set_conf SUBDOMAIN "$subdomain"
  SUBDOMAIN="$subdomain"

  ttl="$(ask "Cloudflare TTL seconds; use 60 for fast DNS-only rotation" "${CF_TTL:-60}")"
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
    log "Found existing DNS-only/Cloudflare A record for $SUBDOMAIN."
  else
    warn "No A record found for $SUBDOMAIN."
    current_ip="$(get_current_target_public_ip 2>/dev/null || true)"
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
  missing_config AWS_REGION AWS_ENI_ID AWS_TARGET_MODE AWS_PRIVATE_IP CF_API_TOKEN CF_ZONE_ID CF_RECORD_ID SUBDOMAIN || return 1

  if ! aws_cli sts get-caller-identity >/dev/null 2>&1; then
    err "AWS CLI is not authenticated for root/systemd. Run setup and choose AWS auth/discovery."
    return 1
  fi
  ensure_target_ready || return 1

  local old_json old_allocation old_association old_public old_managed new_info new_allocation new_public new_association cf_ok should_release
  old_json="$(get_target_address_json)"
  old_allocation="$(echo "$old_json" | jq -r '.AllocationId // empty' 2>/dev/null || true)"
  old_association="$(echo "$old_json" | jq -r '.AssociationId // empty' 2>/dev/null || true)"
  old_public="$(echo "$old_json" | jq -r '.PublicIp // empty' 2>/dev/null || true)"
  old_managed=0
  allocation_is_managed "$old_allocation" && old_managed=1

  new_info="$(allocate_managed_eip)" || return 1
  new_allocation="$(echo "$new_info" | awk '{print $1}')"
  new_public="$(echo "$new_info" | awk '{print $2}')"
  log "New Elastic IP: $new_public ($new_allocation)"

  if [[ -n "$old_association" && "$old_association" != "None" ]]; then
    disassociate_address "$old_association"
  fi

  info "Associating new Elastic IP to $AWS_ENI_ID / $AWS_PRIVATE_IP..."
  new_association="$(associate_eip_to_target "$new_allocation")"
  if [[ -z "$new_association" ]]; then
    warn "Rolling back because new EIP association failed."
    if [[ -n "$old_allocation" && "$old_allocation" != "None" ]]; then
      associate_eip_to_target "$old_allocation" >/dev/null || true
    fi
    release_eip_safely "$new_allocation"
    return 1
  fi
  log "New EIP associated: $new_association"

  info "Updating Cloudflare: $SUBDOMAIN -> $new_public"
  if cloudflare_update_record "$new_public"; then
    cf_ok=1
  else
    cf_ok=0
  fi

  if [[ "$cf_ok" != "1" ]]; then
    warn "Rolling back AWS because Cloudflare failed."
    disassociate_address "$new_association"
    if [[ -n "$old_allocation" && "$old_allocation" != "None" ]]; then
      associate_eip_to_target "$old_allocation" >/dev/null || true
    fi
    release_eip_safely "$new_allocation"
    return 1
  fi

  if [[ -n "$old_allocation" && "$old_allocation" != "None" && "$old_allocation" != "$new_allocation" ]]; then
    should_release=0
    if [[ "$old_managed" == "1" && "${RELEASE_OLD_MANAGED:-true}" == "true" ]]; then
      should_release=1
    elif [[ "$old_managed" != "1" && "${RELEASE_OLD_UNMANAGED:-false}" == "true" ]]; then
      should_release=1
    fi

    if [[ "$should_release" == "1" ]]; then
      release_eip_safely "$old_allocation"
    else
      warn "Old EIP $old_public ($old_allocation) was not released because it was not created by this tool. It may now be idle and billable."
    fi
  fi

  log "Done: $SUBDOMAIN now points to $new_public"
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
Description=Refresh AWS Elastic IP and Cloudflare DNS
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$MANAGER --refresh --quiet
EOF2

  cat > "/etc/systemd/system/$TIMER_NAME" <<EOF2
[Unit]
Description=Run awsrefreship automatically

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
  echo "  AWS profile:       ${AWS_PROFILE:-default}"
  echo "  AWS region:        ${AWS_REGION:-}"
  echo "  Instance:          ${AWS_INSTANCE_ID:-} ${AWS_INSTANCE_NAME:-}"
  echo "  VPC/Subnet:        ${AWS_VPC_ID:-} / ${AWS_SUBNET_ID:-}"
  echo "  ENI:               ${AWS_ENI_ID:-}"
  echo "  ENI MAC:           ${AWS_ENI_MAC:-}"
  echo "  Target mode:       ${AWS_TARGET_MODE:-}"
  echo "  Target private IP: ${AWS_PRIVATE_IP:-}"
  echo "  Release managed:   ${RELEASE_OLD_MANAGED:-true}"
  echo "  Release unmanaged: ${RELEASE_OLD_UNMANAGED:-false}"
  echo "  Domain:            ${DOMAIN:-}"
  echo "  Subdomain:         ${SUBDOMAIN:-}"
  echo "  CF Zone ID:        ${CF_ZONE_ID:-}"
  echo "  CF Record ID:      ${CF_RECORD_ID:-}"
  if [[ -n "${CF_API_TOKEN:-}" ]]; then
    echo "  CF Token:          $(mask "$CF_API_TOKEN")"
  fi
}

status() {
  load_config
  show_config_short
  echo

  if require_cmd aws && [[ -n "${AWS_REGION:-}" && -n "${AWS_ENI_ID:-}" && -n "${AWS_PRIVATE_IP:-}" && "${AWS_PRIVATE_IP:-}" != "AUTO" ]]; then
    echo "${BOLD}AWS Elastic IP target status${RESET}"
    if aws_cli sts get-caller-identity >/dev/null 2>&1; then
      local json public allocation association managed
      json="$(get_target_address_json)"
      public="$(echo "$json" | jq -r '.PublicIp // empty' 2>/dev/null || true)"
      allocation="$(echo "$json" | jq -r '.AllocationId // empty' 2>/dev/null || true)"
      association="$(echo "$json" | jq -r '.AssociationId // empty' 2>/dev/null || true)"
      managed="no"
      allocation_is_managed "$allocation" && managed="yes"
      echo "  Private IP:       ${AWS_PRIVATE_IP:-not found}"
      echo "  Elastic IP:       ${public:-not found}"
      echo "  Allocation ID:    ${allocation:-not found}"
      echo "  Association ID:   ${association:-not found}"
      echo "  Managed by tool:  $managed"
    else
      warn "AWS status unavailable. Authentication/profile may be missing."
    fi
  else
    warn "AWS status unavailable. Config may be missing or private IP is still AUTO."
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
  discover_aws_resources || return 1
  create_or_verify_target || return 1
  cloudflare_setup || return 1

  local public_ip
  public_ip="$(get_current_target_public_ip)"
  if [[ -n "$public_ip" ]]; then
    cloudflare_update_record "$public_ip" || true
  fi

  if ask_yes_no "Set up automatic refresh now" "y"; then
    setup_timer || return 1
  fi

  echo
  log "Full setup finished. Manual refresh command: awsrefreship"
  warn "Use the Cloudflare subdomain in your VLESS/service client, not the raw AWS IP."
}

menu() {
  while true; do
    clear 2>/dev/null || true
    echo "${BOLD}AWS Elastic IP + Cloudflare DNS Rotator${RESET}"
    echo "${DIM}Recommended mode: secondary private IP. Main EC2 public IP stays untouched; the service EIP rotates and Cloudflare updates.${RESET}"
    echo
    echo "  1) Full setup wizard"
    echo "  2) Install/update required tools"
    echo "  3) AWS auth + discover EC2/ENI"
    echo "  4) Create/verify target private IP + Elastic IP"
    echo "  5) Cloudflare setup"
    echo "  6) Refresh Elastic IP now"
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
      3) discover_aws_resources; pause ;;
      4) create_or_verify_target; pause ;;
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
