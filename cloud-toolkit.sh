#!/usr/bin/env bash
# Cloud Toolkit - all-in-one cloud IP rotators and tunnel manager.
# Run: sudo bash cloud-toolkit.sh
#
# Embedded tools:
#   - AWS Elastic IP + Cloudflare
#   - AWS Global Accelerator + Cloudflare
#   - Azure Public IP + Cloudflare
#   - Vultr Reserved IP + Cloudflare
#   - Reverse tunnel and port forwarding manager

set -uo pipefail
export AWS_PAGER=""

TOOLKIT_VERSION="1.0.0"
PROJECT_REPOSITORY="i5Git/cloud-toolkit"
APP_DIR="/opt/cloud-toolkit"
MODULE_DIR="$APP_DIR/modules"
SHARED_CONFIG="$APP_DIR/shared.conf"
INSTALLED_SCRIPT="$APP_DIR/cloud-toolkit.sh"
WRAPPER="/usr/local/bin/cloud-toolkit"

AWS_EIP_CONFIG="/opt/awsrefreship/awsrefreship.conf"
AWS_GA_CONFIG="/opt/awsgaip/awsgaip.conf"
AZURE_CONFIG="/opt/refreship/refreship.conf"
VULTR_CONFIG="/opt/refreship-vultr/refreship-vultr.conf"

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "Cloud Toolkit needs root access for provider tools, systemd, and networking."
  exec sudo -E bash "$0" "$@"
fi

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  BOLD="$(tput bold 2>/dev/null || true)"
  DIM="$(tput dim 2>/dev/null || true)"
  RED="$(tput setaf 1 2>/dev/null || true)"
  GREEN="$(tput setaf 2 2>/dev/null || true)"
  YELLOW="$(tput setaf 3 2>/dev/null || true)"
  CYAN="$(tput setaf 6 2>/dev/null || true)"
  RESET="$(tput sgr0 2>/dev/null || true)"
else
  BOLD=""; DIM=""; RED=""; GREEN=""; YELLOW=""; CYAN=""; RESET=""
fi

ok()    { printf '%b[OK]%b %s\n' "$GREEN" "$RESET" "$*"; }
info()  { printf '%b[->]%b %s\n' "$CYAN" "$RESET" "$*"; }
warn()  { printf '%b[!]%b %s\n' "$YELLOW" "$RESET" "$*"; }
error() { printf '%b[X]%b %s\n' "$RED" "$RESET" "$*" >&2; }

pause() {
  echo
  read -r -p "Press Enter to return..." _ || true
}

clear_screen() {
  [[ -t 1 ]] && clear 2>/dev/null || true
}

line() {
  printf '%s\n' "+------------------------------------------------------------------+"
}

header() {
  clear_screen
  line
  printf "| %-64s |\n" "CLOUD TOOLKIT  v$TOOLKIT_VERSION"
  printf "| %-64s |\n" "IP rotation, Cloudflare DNS, tunnels and forwarding"
  line
}

section() {
  printf '\n%b%s%b\n' "$BOLD" "$1" "$RESET"
}

menu_item() {
  printf '  %b%2s%b) %-56s\n' "$CYAN" "$1" "$RESET" "$2"
}

ensure_dirs() {
  mkdir -p "$APP_DIR" "$MODULE_DIR"
  chmod 700 "$APP_DIR" "$MODULE_DIR"
  touch "$SHARED_CONFIG"
  chmod 600 "$SHARED_CONFIG"
}

script_path() {
  readlink -f "$0" 2>/dev/null || printf '%s\n' "$0"
}

decode_base64() {
  if command -v base64 >/dev/null 2>&1; then
    base64 --decode 2>/dev/null || base64 -d
  elif command -v openssl >/dev/null 2>&1; then
    openssl base64 -d -A
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import base64,sys; sys.stdout.buffer.write(base64.b64decode(sys.stdin.buffer.read()))'
  else
    error "No base64 decoder found. Install coreutils, openssl, or python3."
    return 1
  fi
}

module_filename() {
  case "$1" in
    aws-eip) printf '%s\n' "aws-rotator.sh" ;;
    aws-ga)  printf '%s\n' "aws-ga-rot.sh" ;;
    azure)   printf '%s\n' "azure-rotator.sh" ;;
    vultr)   printf '%s\n' "vultr-cf-ip-rotator.sh" ;;
    tunnel)  printf '%s\n' "reverse-tunnel-manager.sh" ;;
    *) return 1 ;;
  esac
}

module_marker() {
  case "$1" in
    aws-eip) printf '%s\n' "AWS_EIP" ;;
    aws-ga)  printf '%s\n' "AWS_GA" ;;
    azure)   printf '%s\n' "AZURE" ;;
    vultr)   printf '%s\n' "VULTR" ;;
    tunnel)  printf '%s\n' "TUNNEL" ;;
    *) return 1 ;;
  esac
}

extract_module() {
  local key="$1" filename marker target self temp
  filename="$(module_filename "$key")" || return 1
  marker="$(module_marker "$key")" || return 1
  target="$MODULE_DIR/$filename"
  self="$(script_path)"
  temp="$(mktemp)"

  if ! awk -v begin="__BEGIN_${marker}__" -v end="__END_${marker}__" '
      $0 == begin { inside=1; next }
      $0 == end   { found_end=1; exit }
      inside      { print }
      END         { if (!inside || !found_end) exit 1 }
    ' "$self" | decode_base64 > "$temp"; then
    rm -f "$temp"
    error "Could not extract embedded module: $filename"
    return 1
  fi

  if [[ ! -s "$temp" ]] || ! head -n 1 "$temp" | grep -q '^#!/usr/bin/env bash'; then
    rm -f "$temp"
    error "Embedded module is missing or damaged: $filename"
    return 1
  fi

  install -m 700 "$temp" "$target"
  rm -f "$temp"
}

extract_all_modules() {
  ensure_dirs
  local key
  for key in aws-eip aws-ga azure vultr tunnel; do
    extract_module "$key" || return 1
  done
}

set_shell_value() {
  local file="$1" key="$2" value="$3" dir temp
  dir="$(dirname "$file")"
  mkdir -p "$dir"
  chmod 700 "$dir"
  touch "$file"
  chmod 600 "$file"
  temp="$(mktemp)"
  grep -v -E "^${key}=" "$file" > "$temp" 2>/dev/null || true
  printf '%s=%q\n' "$key" "$value" >> "$temp"
  install -m 600 "$temp" "$file"
  rm -f "$temp"
}

read_shell_value() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  bash -c 'source "$1" 2>/dev/null || true; printf "%s" "${!2:-}"' _ "$file" "$key"
}

mask_secret() {
  local value="${1:-}" length
  length="${#value}"
  if (( length == 0 )); then
    printf '%s' "not set"
  elif (( length <= 8 )); then
    printf '%s' "********"
  else
    printf '%s...%s' "${value:0:4}" "${value: -4}"
  fi
}

ask_secret() {
  local prompt="$1" value
  read -r -s -p "$prompt: " value || true
  echo
  printf '%s' "$value"
}

ask_yes_no() {
  local prompt="$1" default="${2:-n}" answer suffix
  [[ "$default" =~ ^[Yy]$ ]] && suffix="Y/n" || suffix="y/N"
  read -r -p "$prompt [$suffix]: " answer || true
  answer="${answer:-$default}"
  [[ "$answer" =~ ^[Yy]$ ]]
}

sync_cloudflare_token() {
  local token="$1" config
  set_shell_value "$SHARED_CONFIG" CF_API_TOKEN "$token"
  for config in "$AWS_EIP_CONFIG" "$AWS_GA_CONFIG" "$AZURE_CONFIG" "$VULTR_CONFIG"; do
    set_shell_value "$config" CF_API_TOKEN "$token"
  done
}

sync_aws_profile() {
  local profile="$1"
  set_shell_value "$SHARED_CONFIG" AWS_PROFILE "$profile"
  set_shell_value "$AWS_EIP_CONFIG" AWS_PROFILE "$profile"
  set_shell_value "$AWS_GA_CONFIG" AWS_PROFILE "$profile"
}

update_ini_section() {
  local file="$1" section="$2" block="$3" temp
  mkdir -p "$(dirname "$file")"
  touch "$file"
  chmod 600 "$file"
  temp="$(mktemp)"
  awk -v target="[$section]" -v replacement="$block" '
    BEGIN { in_target=0; written=0 }
    /^\[[^]]+\][[:space:]]*$/ {
      if ($0 == target) {
        if (!written) {
          if (NR > 1) print ""
          print replacement
          written=1
        }
        in_target=1
        next
      }
      in_target=0
    }
    !in_target { print }
    END {
      if (!written) {
        if (NR > 0) print ""
        print replacement
      }
    }
  ' "$file" > "$temp"
  install -m 600 "$temp" "$file"
  rm -f "$temp"
}

configure_cloudflare() {
  local current token
  current="$(read_shell_value "$SHARED_CONFIG" CF_API_TOKEN)"
  header
  section "Shared Cloudflare API token"
  printf '  Current token: %s\n\n' "$(mask_secret "$current")"
  info "The token is shared; each provider keeps its own zone, domain, and DNS record."
  token="$(ask_secret "Cloudflare API token (leave blank to cancel)")"
  [[ -n "$token" ]] || { warn "No changes made."; return 0; }
  sync_cloudflare_token "$token"
  ok "Cloudflare token synchronized to all four rotators."
}

configure_aws() {
  local profile access secret session region cred_section config_section cred_block config_block
  header
  section "Shared AWS credentials"
  read -r -p "AWS profile [default]: " profile || true
  profile="${profile:-default}"
  if [[ ! "$profile" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    error "Profile names may only contain letters, numbers, dot, underscore, and dash."
    return 1
  fi

  access="$(ask_secret "AWS access key ID (leave blank to cancel)")"
  [[ -n "$access" ]] || { warn "No changes made."; return 0; }
  secret="$(ask_secret "AWS secret access key")"
  [[ -n "$secret" ]] || { error "Secret access key cannot be blank."; return 1; }
  session="$(ask_secret "AWS session token (optional)")"
  read -r -p "Default AWS region [us-east-1]: " region || true
  region="${region:-us-east-1}"

  cred_section="$profile"
  [[ "$profile" == "default" ]] && config_section="default" || config_section="profile $profile"
  cred_block="[$cred_section]
aws_access_key_id = $access
aws_secret_access_key = $secret"
  [[ -n "$session" ]] && cred_block="$cred_block
aws_session_token = $session"
  config_block="[$config_section]
region = $region
output = json"

  update_ini_section "/root/.aws/credentials" "$cred_section" "$cred_block"
  update_ini_section "/root/.aws/config" "$config_section" "$config_block"
  sync_aws_profile "$profile"
  set_shell_value "$AWS_EIP_CONFIG" AWS_REGION "$region"
  ok "AWS profile '$profile' is ready for both AWS rotators."
}

configure_vultr() {
  local current token
  current="$(read_shell_value "$SHARED_CONFIG" VULTR_API_KEY)"
  header
  section "Shared Vultr API key"
  printf '  Current key: %s\n\n' "$(mask_secret "$current")"
  token="$(ask_secret "Vultr API key (leave blank to cancel)")"
  [[ -n "$token" ]] || { warn "No changes made."; return 0; }
  set_shell_value "$SHARED_CONFIG" VULTR_API_KEY "$token"
  set_shell_value "$VULTR_CONFIG" VULTR_API_KEY "$token"
  ok "Vultr API key saved."
}

configure_azure() {
  header
  section "Azure sign-in"
  if ! command -v az >/dev/null 2>&1; then
    warn "Azure CLI is not installed yet."
    info "Open the Azure rotator and choose 'Install/update required tools' first."
    return 0
  fi
  az login --use-device-code
}

credentials_menu() {
  local choice
  while true; do
    header
    section "Shared credentials"
    menu_item 1 "Cloudflare API token (shared by all rotators)"
    menu_item 2 "AWS access keys/profile (shared by both AWS tools)"
    menu_item 3 "Vultr API key"
    menu_item 4 "Azure sign-in"
    menu_item 5 "Show credential summary"
    menu_item 0 "Back to main menu"
    echo
    read -r -p "Select an option: " choice || true
    case "$choice" in
      1) configure_cloudflare; pause ;;
      2) configure_aws; pause ;;
      3) configure_vultr; pause ;;
      4) configure_azure; pause ;;
      5) credential_summary; pause ;;
      0|b|B) return 0 ;;
      *) warn "Invalid option."; sleep 1 ;;
    esac
  done
}

credential_summary() {
  local cf vultr profile
  cf="$(read_shell_value "$SHARED_CONFIG" CF_API_TOKEN)"
  vultr="$(read_shell_value "$SHARED_CONFIG" VULTR_API_KEY)"
  profile="$(read_shell_value "$SHARED_CONFIG" AWS_PROFILE)"
  header
  section "Credential summary"
  printf '  %-22s %s\n' "Cloudflare token:" "$(mask_secret "$cf")"
  printf '  %-22s %s\n' "AWS profile:" "${profile:-not set}"
  printf '  %-22s %s\n' "AWS credentials:" "$([[ -f /root/.aws/credentials ]] && echo configured || echo 'not set')"
  printf '  %-22s %s\n' "Vultr API key:" "$(mask_secret "$vultr")"
  printf '  %-22s %s\n' "Azure CLI session:" "$(command -v az >/dev/null 2>&1 && echo available || echo 'CLI not installed')"
}

config_domain() {
  local config="$1" value
  value="$(read_shell_value "$config" SUBDOMAIN)"
  [[ -n "$value" ]] || value="$(read_shell_value "$config" DOMAIN)"
  printf '%s' "${value:-not configured}"
}

overview() {
  header
  section "Provider overview"
  printf '  %-26s %s\n' "AWS Elastic IP:" "$(config_domain "$AWS_EIP_CONFIG")"
  printf '  %-26s %s\n' "AWS Global Accelerator:" "$(config_domain "$AWS_GA_CONFIG")"
  printf '  %-26s %s\n' "Azure Public IP:" "$(config_domain "$AZURE_CONFIG")"
  printf '  %-26s %s\n' "Vultr Reserved IP:" "$(config_domain "$VULTR_CONFIG")"
  printf '  %-26s %s\n' "Reverse tunnel manager:" "local system configuration"
  echo
  info "Domains and DNS record IDs stay separate for every provider."
  info "Use each provider's Status option for live cloud and timer details."
}

install_toolkit() {
  local source
  ensure_dirs
  source="$(script_path)"
  if [[ ! -f "$source" ]]; then
    error "Run this command from the saved cloud-toolkit.sh file."
    return 1
  fi
  extract_all_modules || return 1
  if [[ "$source" != "$INSTALLED_SCRIPT" ]]; then
    install -m 700 "$source" "$INSTALLED_SCRIPT"
  else
    chmod 700 "$INSTALLED_SCRIPT"
  fi
  cat > "$WRAPPER" <<EOF
#!/usr/bin/env bash
if [[ \${EUID:-\$(id -u)} -eq 0 ]]; then
  exec bash "$INSTALLED_SCRIPT" "\$@"
fi
exec sudo -E bash "$INSTALLED_SCRIPT" "\$@"
EOF
  chmod 755 "$WRAPPER"
  ok "Installed command: cloud-toolkit"
  info "Examples: cloud-toolkit aws-eip --status"
  info "          cloud-toolkit aws-ga --refresh --quiet"
}

run_module() {
  local key="$1"
  shift || true
  extract_module "$key" || return 1
  exec_or_return "$MODULE_DIR/$(module_filename "$key")" "$@"
}

exec_or_return() {
  local module="$1"
  shift || true
  if (($#)); then
    bash "$module" "$@"
  else
    bash "$module"
  fi
}

main_menu() {
  local choice
  extract_all_modules || return 1
  while true; do
    header
    section "Cloud IP rotators"
    menu_item 1 "AWS Elastic IP + Cloudflare DNS"
    menu_item 2 "AWS Global Accelerator + Cloudflare dual A records"
    menu_item 3 "Azure Public IP + Cloudflare DNS"
    menu_item 4 "Vultr Reserved IP + Cloudflare DNS"
    section "Networking and toolkit"
    menu_item 5 "Reverse tunnel and port forwarding manager"
    menu_item 6 "Shared credentials"
    menu_item 7 "Provider/domain overview"
    menu_item 8 "Install or update the cloud-toolkit command"
    menu_item 0 "Exit"
    echo
    printf '%bTip:%b exiting a provider menu returns here.\n\n' "$DIM" "$RESET"
    read -r -p "Select an option: " choice || true
    case "$choice" in
      1) exec_or_return "$MODULE_DIR/aws-rotator.sh" ;;
      2) exec_or_return "$MODULE_DIR/aws-ga-rot.sh" ;;
      3) exec_or_return "$MODULE_DIR/azure-rotator.sh" ;;
      4) exec_or_return "$MODULE_DIR/vultr-cf-ip-rotator.sh" ;;
      5) exec_or_return "$MODULE_DIR/reverse-tunnel-manager.sh" ;;
      6) credentials_menu ;;
      7) overview; pause ;;
      8) header; install_toolkit; pause ;;
      0|q|Q) clear_screen; exit 0 ;;
      *) warn "Invalid option."; sleep 1 ;;
    esac
  done
}

usage() {
  cat <<EOF
Cloud Toolkit v$TOOLKIT_VERSION
Repository: https://github.com/$PROJECT_REPOSITORY

Usage:
  cloud-toolkit                         Open the interactive menu
  cloud-toolkit credentials             Manage shared credentials
  cloud-toolkit overview                Show configured provider domains
  cloud-toolkit install                 Install/update the command
  cloud-toolkit aws-eip [arguments]     AWS Elastic IP rotator
  cloud-toolkit aws-ga [arguments]      AWS Global Accelerator rotator
  cloud-toolkit azure [arguments]       Azure Public IP rotator
  cloud-toolkit vultr [arguments]       Vultr Reserved IP rotator
  cloud-toolkit tunnel [arguments]      Reverse tunnel manager
  cloud-toolkit --version               Print the installed version

Provider arguments such as --status, --refresh, and --quiet are passed through.
EOF
}

ensure_dirs
case "${1:-menu}" in
  menu|"")       main_menu ;;
  credentials)  credentials_menu ;;
  overview)     overview ;;
  install)      install_toolkit ;;
  aws-eip)      shift; run_module aws-eip "$@" ;;
  aws-ga)       shift; run_module aws-ga "$@" ;;
  azure)        shift; run_module azure "$@" ;;
  vultr)        shift; run_module vultr "$@" ;;
  tunnel)       shift; run_module tunnel "$@" ;;
  -v|--version|version) printf 'cloud-toolkit %s\n' "$TOOLKIT_VERSION" ;;
  -h|--help|help) usage ;;
  *)
    error "Unknown command: $1"
    echo
    usage
    exit 2
    ;;
esac

exit 0

# Embedded module payloads are appended below by the bundle build step.
__BEGIN_AWS_EIP__
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIEFXUyBFbGFzdGljIElQICsgQ2xvdWRmbGFyZSBETlMgcm90
YXRvcgojIFJ1bjogYmFzaCBhd3MtZWlwLWNmLXJvdGF0b3Iuc2gKIyBJbnN0YWxsZWQgY29tbWFu
ZCBhZnRlciBzZXR1cDogYXdzcmVmcmVzaGlwCgpzZXQgLXVvIHBpcGVmYWlsCmV4cG9ydCBBV1Nf
UEFHRVI9IiIKCkFQUF9ESVI9Ii9vcHQvYXdzcmVmcmVzaGlwIgpDT05GSUdfRklMRT0iJEFQUF9E
SVIvYXdzcmVmcmVzaGlwLmNvbmYiCk1BTkFHRVI9IiRBUFBfRElSL21hbmFnZXIuc2giCldSQVBQ
RVI9Ii91c3IvbG9jYWwvYmluL2F3c3JlZnJlc2hpcCIKVElNRVJfTkFNRT0iYXdzcmVmcmVzaGlw
LnRpbWVyIgpTRVJWSUNFX05BTUU9ImF3c3JlZnJlc2hpcC5zZXJ2aWNlIgpFSVBfTkFNRV9QUkVG
SVg9ImF3c3JlZnJlc2hpcC1laXAiCkRFRkFVTFRfVEFSR0VUX01PREU9InNlY29uZGFyeSIKREVG
QVVMVF9MSU5VWF9QUkVGSVg9IjMyIgoKaWYgW1sgJHtFVUlEOi0kKGlkIC11KX0gLW5lIDAgXV07
IHRoZW4KICBlY2hvICJUaGlzIHNldHVwIG5lZWRzIHJvb3QgZm9yIGluc3RhbGxpbmcgdG9vbHMs
IHN5c3RlbWQgdGltZXIsIGFuZCBMaW51eCBzZWNvbmRhcnkgSVAgY2hhbmdlcy4gQXNraW5nIHN1
ZG8uLi4iCiAgZXhlYyBzdWRvIC1FIGJhc2ggIiQwIiAiJEAiCmZpCgpSRUFMX1VTRVI9IiR7U1VE
T19VU0VSOi1yb290fSIKCmlmIFtbIC10IDEgXV07IHRoZW4KICBCT0xEPSIkKHRwdXQgYm9sZCAy
Pi9kZXYvbnVsbCB8fCB0cnVlKSIKICBESU09IiQodHB1dCBkaW0gMj4vZGV2L251bGwgfHwgdHJ1
ZSkiCiAgUkVEPSIkKHRwdXQgc2V0YWYgMSAyPi9kZXYvbnVsbCB8fCB0cnVlKSIKICBHUkVFTj0i
JCh0cHV0IHNldGFmIDIgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgWUVMTE9XPSIkKHRwdXQgc2V0
YWYgMyAyPi9kZXYvbnVsbCB8fCB0cnVlKSIKICBCTFVFPSIkKHRwdXQgc2V0YWYgNCAyPi9kZXYv
bnVsbCB8fCB0cnVlKSIKICBSRVNFVD0iJCh0cHV0IHNncjAgMj4vZGV2L251bGwgfHwgdHJ1ZSki
CmVsc2UKICBCT0xEPSIiOyBESU09IiI7IFJFRD0iIjsgR1JFRU49IiI7IFlFTExPVz0iIjsgQkxV
RT0iIjsgUkVTRVQ9IiIKZmkKCmxvZygpICB7IFtbICIke1FVSUVUOi0wfSIgIT0gIjEiIF1dICYm
IGVjaG8gLWUgIiR7R1JFRU594pyUJHtSRVNFVH0gJCoiOyB9CmluZm8oKSB7IFtbICIke1FVSUVU
Oi0wfSIgIT0gIjEiIF1dICYmIGVjaG8gLWUgIiR7QkxVRX3inpwke1JFU0VUfSAkKiI7IH0Kd2Fy
bigpIHsgZWNobyAtZSAiJHtZRUxMT1d9ISR7UkVTRVR9ICQqIjsgfQplcnIoKSAgeyBlY2hvIC1l
ICIke1JFRH3inJYke1JFU0VUfSAkKiIgPiYyOyB9CgpwYXVzZSgpIHsKICBbWyAiJHtRVUlFVDot
MH0iID09ICIxIiBdXSAmJiByZXR1cm4gMAogIHJlYWQgLXIgLXAgIlByZXNzIEVudGVyIHRvIGNv
bnRpbnVlLi4uIiBfIHx8IHRydWUKfQoKYXNrKCkgewogIGxvY2FsIHByb21wdD0iJDEiIGRlZmF1
bHQ9IiR7MjotfSIgdmFsdWUKICBpZiBbWyAtbiAiJGRlZmF1bHQiIF1dOyB0aGVuCiAgICByZWFk
IC1yIC1wICIkcHJvbXB0IFskZGVmYXVsdF06ICIgdmFsdWUgfHwgdHJ1ZQogICAgZWNobyAiJHt2
YWx1ZTotJGRlZmF1bHR9IgogIGVsc2UKICAgIHJlYWQgLXIgLXAgIiRwcm9tcHQ6ICIgdmFsdWUg
fHwgdHJ1ZQogICAgZWNobyAiJHZhbHVlIgogIGZpCn0KCmFza19zZWNyZXQoKSB7CiAgbG9jYWwg
cHJvbXB0PSIkMSIgdmFsdWUKICByZWFkIC1yIC1zIC1wICIkcHJvbXB0OiAiIHZhbHVlIHx8IHRy
dWUKICBlY2hvID4mMgogIGVjaG8gIiR2YWx1ZSIKfQoKYXNrX3llc19ubygpIHsKICBsb2NhbCBw
cm9tcHQ9IiQxIiBkZWZhdWx0PSIkezI6LW59IiBhbnN3ZXIgc3VmZml4CiAgaWYgW1sgIiRkZWZh
dWx0IiA9fiBeW1l5XSQgXV07IHRoZW4gc3VmZml4PSJZL24iOyBlbHNlIHN1ZmZpeD0ieS9OIjsg
ZmkKICByZWFkIC1yIC1wICIkcHJvbXB0IFskc3VmZml4XTogIiBhbnN3ZXIgfHwgdHJ1ZQogIGFu
c3dlcj0iJHthbnN3ZXI6LSRkZWZhdWx0fSIKICBbWyAiJGFuc3dlciIgPX4gXltZeV0kIF1dCn0K
CnJlcXVpcmVfY21kKCkgewogIGNvbW1hbmQgLXYgIiQxIiA+L2Rldi9udWxsIDI+JjEKfQoKZW5z
dXJlX2FwcF9kaXIoKSB7CiAgbWtkaXIgLXAgIiRBUFBfRElSIgogIGNobW9kIDcwMCAiJEFQUF9E
SVIiCiAgdG91Y2ggIiRDT05GSUdfRklMRSIKICBjaG1vZCA2MDAgIiRDT05GSUdfRklMRSIKfQoK
bG9hZF9jb25maWcoKSB7CiAgZW5zdXJlX2FwcF9kaXIKICAjIHNoZWxsY2hlY2sgZGlzYWJsZT1T
QzEwOTAKICBzb3VyY2UgIiRDT05GSUdfRklMRSIgfHwgdHJ1ZQp9CgpzZXRfY29uZigpIHsKICBs
b2NhbCBrZXk9IiQxIiB2YWw9IiQyIiB0bXAKICBlbnN1cmVfYXBwX2RpcgogIHRtcD0iJChta3Rl
bXApIgogIGdyZXAgLXYgLUUgIl4ke2tleX09IiAiJENPTkZJR19GSUxFIiA+ICIkdG1wIiAyPi9k
ZXYvbnVsbCB8fCB0cnVlCiAgcHJpbnRmICclcz0lcVxuJyAiJGtleSIgIiR2YWwiID4+ICIkdG1w
IgogIGluc3RhbGwgLW0gNjAwICIkdG1wIiAiJENPTkZJR19GSUxFIgogIHJtIC1mICIkdG1wIgp9
CgptYXNrKCkgewogIGxvY2FsIHM9IiR7MTotfSIKICBpZiBbWyAkeyNzfSAtbGUgOCBdXTsgdGhl
biBlY2hvICIqKioqIjsgZWxzZSBlY2hvICIke3M6MDo0fS4uLiR7czogLTR9IjsgZmkKfQoKbWlz
c2luZ19jb25maWcoKSB7CiAgbG9jYWwgbWlzc2luZz0wIGtleQogIGZvciBrZXkgaW4gIiRAIjsg
ZG8KICAgIGlmIFtbIC16ICIkeyFrZXk6LX0iIF1dOyB0aGVuCiAgICAgIGVyciAiTWlzc2luZyBj
b25maWc6ICRrZXkiCiAgICAgIG1pc3Npbmc9MQogICAgZmkKICBkb25lCiAgcmV0dXJuICIkbWlz
c2luZyIKfQoKYXdzX2NsaSgpIHsKICBsb2NhbCBvcHRzPSgtLW5vLWNsaS1wYWdlcikKICBbWyAt
biAiJHtBV1NfUFJPRklMRTotfSIgJiYgIiR7QVdTX1BST0ZJTEU6LX0iICE9ICJkZWZhdWx0IiBd
XSAmJiBvcHRzKz0oLS1wcm9maWxlICIkQVdTX1BST0ZJTEUiKQogIFtbIC1uICIke0FXU19SRUdJ
T046LX0iIF1dICYmIG9wdHMrPSgtLXJlZ2lvbiAiJEFXU19SRUdJT04iKQogIEFXU19QQUdFUj0i
IiBhd3MgIiR7b3B0c1tAXX0iICIkQCIKfQoKaW5zdGFsbF9yZXF1aXJlbWVudHMoKSB7CiAgaW5m
byAiSW5zdGFsbGluZyByZXF1aXJlZCBwYWNrYWdlcy4uLiIKICBpZiAhIHJlcXVpcmVfY21kIGFw
dC1nZXQ7IHRoZW4KICAgIGVyciAiVGhpcyBpbnN0YWxsZXIgc3VwcG9ydHMgRGViaWFuL1VidW50
dSBzeXN0ZW1zIHdpdGggYXB0LWdldC4gSW5zdGFsbCBhd3NjbGkgdjIsIGpxLCBjdXJsLCBkaWcs
IHVuemlwLCBhbmQgaXByb3V0ZTIgbWFudWFsbHkgaWYgeW91ciBPUyBpcyBkaWZmZXJlbnQuIgog
ICAgcmV0dXJuIDEKICBmaQoKICBleHBvcnQgREVCSUFOX0ZST05URU5EPW5vbmludGVyYWN0aXZl
CiAgYXB0LWdldCB1cGRhdGUKICBhcHQtZ2V0IGluc3RhbGwgLXkgY3VybCBqcSBjYS1jZXJ0aWZp
Y2F0ZXMgdW56aXAgZG5zdXRpbHMgaXByb3V0ZTIgc3lzdGVtZC1zeXN2CgogIGxvY2FsIGF3c192
ZXIgYXJjaCBhd3NfYXJjaCB0bXBkaXIKICBhd3NfdmVyPSIkKGF3cyAtLXZlcnNpb24gMj4vZGV2
L251bGwgfHwgdHJ1ZSkiCiAgaWYgW1sgIiRhd3NfdmVyIiAhPSBhd3MtY2xpLzIqIF1dOyB0aGVu
CiAgICBpbmZvICJJbnN0YWxsaW5nL3VwZGF0aW5nIEFXUyBDTEkgdjIgZnJvbSBBV1MncyBvZmZp
Y2lhbCBidW5kbGUuLi4iCiAgICBhcmNoPSIkKHVuYW1lIC1tKSIKICAgIGNhc2UgIiRhcmNoIiBp
bgogICAgICB4ODZfNjR8YW1kNjQpIGF3c19hcmNoPSJ4ODZfNjQiIDs7CiAgICAgIGFhcmNoNjR8
YXJtNjQpIGF3c19hcmNoPSJhYXJjaDY0IiA7OwogICAgICAqKSBlcnIgIlVuc3VwcG9ydGVkIENQ
VSBhcmNoaXRlY3R1cmUgZm9yIEFXUyBDTEkgaW5zdGFsbGVyOiAkYXJjaCI7IHJldHVybiAxIDs7
CiAgICBlc2FjCiAgICB0bXBkaXI9IiQobWt0ZW1wIC1kKSIKICAgIGN1cmwgLWZzU0wgImh0dHBz
Oi8vYXdzY2xpLmFtYXpvbmF3cy5jb20vYXdzY2xpLWV4ZS1saW51eC0ke2F3c19hcmNofS56aXAi
IC1vICIkdG1wZGlyL2F3c2NsaXYyLnppcCIgfHwgeyBybSAtcmYgIiR0bXBkaXIiOyBlcnIgIkFX
UyBDTEkgZG93bmxvYWQgZmFpbGVkLiI7IHJldHVybiAxOyB9CiAgICB1bnppcCAtcSAiJHRtcGRp
ci9hd3NjbGl2Mi56aXAiIC1kICIkdG1wZGlyIiB8fCB7IHJtIC1yZiAiJHRtcGRpciI7IGVyciAi
QVdTIENMSSB1bnppcCBmYWlsZWQuIjsgcmV0dXJuIDE7IH0KICAgICIkdG1wZGlyL2F3cy9pbnN0
YWxsIiAtLXVwZGF0ZSA+L2Rldi9udWxsIHx8IHsgcm0gLXJmICIkdG1wZGlyIjsgZXJyICJBV1Mg
Q0xJIGluc3RhbGwgZmFpbGVkLiI7IHJldHVybiAxOyB9CiAgICBybSAtcmYgIiR0bXBkaXIiCiAg
ZWxzZQogICAgbG9nICJBV1MgQ0xJIGFscmVhZHkgaW5zdGFsbGVkOiAkYXdzX3ZlciIKICBmaQoK
ICByZXF1aXJlX2NtZCBhd3MgfHwgeyBlcnIgIkFXUyBDTEkgaW5zdGFsbCBmYWlsZWQuIjsgcmV0
dXJuIDE7IH0KICByZXF1aXJlX2NtZCBqcSB8fCB7IGVyciAianEgaW5zdGFsbCBmYWlsZWQuIjsg
cmV0dXJuIDE7IH0KICByZXF1aXJlX2NtZCBjdXJsIHx8IHsgZXJyICJjdXJsIGluc3RhbGwgZmFp
bGVkLiI7IHJldHVybiAxOyB9CiAgcmVxdWlyZV9jbWQgZGlnIHx8IHsgZXJyICJkaWcgaW5zdGFs
bCBmYWlsZWQuIjsgcmV0dXJuIDE7IH0KICBsb2cgIlJlcXVpcmVtZW50cyBhcmUgcmVhZHkuICQo
YXdzIC0tdmVyc2lvbiAyPi9kZXYvbnVsbCkiCn0KCmluc3RhbGxfc2VsZl9hbmRfd3JhcHBlcigp
IHsKICBlbnN1cmVfYXBwX2RpcgogIGxvY2FsIHNyYwogIHNyYz0iJChyZWFkbGluayAtZiAiJDAi
IDI+L2Rldi9udWxsIHx8IGVjaG8gIiQwIikiCiAgaWYgW1sgISAtZiAiJHNyYyIgXV07IHRoZW4K
ICAgIHdhcm4gIkNhbm5vdCBhdXRvLWNvcHkgdGhpcyBzY3JpcHQgYmVjYXVzZSBpdCB3YXMgbm90
IHJ1biBmcm9tIGEgbm9ybWFsIGZpbGUuIgogICAgd2FybiAiU2F2ZSBpdCBhcyBhIC5zaCBmaWxl
LCB0aGVuIHJ1biBpdCBhZ2Fpbi4iCiAgICByZXR1cm4gMQogIGZpCiAgY3AgIiRzcmMiICIkTUFO
QUdFUiIKICBjaG1vZCA3MDAgIiRNQU5BR0VSIgoKICBjYXQgPiAiJFdSQVBQRVIiIDw8RU9GMgoj
IS91c3IvYmluL2VudiBiYXNoCmNhc2UgIlwkezE6LX0iIGluCiAgbWVudXxzZXR1cCkKICAgIGV4
ZWMgc3VkbyAiJE1BTkFHRVIiCiAgICA7OwogIHN0YXR1c3wtLXN0YXR1cykKICAgIGV4ZWMgc3Vk
byAiJE1BTkFHRVIiIC0tc3RhdHVzCiAgICA7OwogIHJlZnJlc2h8LS1yZWZyZXNofCIiKQogICAg
W1sgIlwkezE6LX0iID09ICJyZWZyZXNoIiB8fCAiXCR7MTotfSIgPT0gIi0tcmVmcmVzaCIgXV0g
JiYgc2hpZnQgfHwgdHJ1ZQogICAgZXhlYyBzdWRvICIkTUFOQUdFUiIgLS1yZWZyZXNoICJcJEAi
CiAgICA7OwogICopCiAgICBleGVjIHN1ZG8gIiRNQU5BR0VSIiAiXCRAIgogICAgOzsKZXNhYwpF
T0YyCiAgY2htb2QgK3ggIiRXUkFQUEVSIgogIGxvZyAiSW5zdGFsbGVkIGNvbW1hbmQ6ICRXUkFQ
UEVSIgoKICBpZiBbWyAiJFJFQUxfVVNFUiIgIT0gInJvb3QiIF1dOyB0aGVuCiAgICBpZiBhc2tf
eWVzX25vICJBbGxvdyB1c2VyICckUkVBTF9VU0VSJyB0byB0eXBlICdhd3NyZWZyZXNoaXAnIHdp
dGhvdXQgc3VkbyBwYXNzd29yZCIgInkiOyB0aGVuCiAgICAgIGNhdCA+IC9ldGMvc3Vkb2Vycy5k
L2F3c3JlZnJlc2hpcCA8PEVPRjIKJFJFQUxfVVNFUiBBTEw9KHJvb3QpIE5PUEFTU1dEOiAkTUFO
QUdFUiAtLXJlZnJlc2gsICRNQU5BR0VSIC0tcmVmcmVzaCAqLCAkTUFOQUdFUiAtLXN0YXR1cywg
JE1BTkFHRVIKRU9GMgogICAgICBjaG1vZCA0NDAgL2V0Yy9zdWRvZXJzLmQvYXdzcmVmcmVzaGlw
CiAgICAgIGlmIHZpc3VkbyAtY2YgL2V0Yy9zdWRvZXJzLmQvYXdzcmVmcmVzaGlwID4vZGV2L251
bGw7IHRoZW4KICAgICAgICBsb2cgIlBhc3N3b3JkbGVzcyBhd3NyZWZyZXNoaXAgY29tbWFuZCBl
bmFibGVkIGZvciAkUkVBTF9VU0VSLiIKICAgICAgZWxzZQogICAgICAgIHJtIC1mIC9ldGMvc3Vk
b2Vycy5kL2F3c3JlZnJlc2hpcAogICAgICAgIHdhcm4gIlN1ZG9lcnMgdmFsaWRhdGlvbiBmYWls
ZWQuIFBhc3N3b3JkbGVzcyBtb2RlIHdhcyBub3QgZW5hYmxlZC4iCiAgICAgIGZpCiAgICBmaQog
IGZpCn0KCmltZHNfdG9rZW4oKSB7CiAgY3VybCAtZnNTIC1tIDIgLVggUFVUICJodHRwOi8vMTY5
LjI1NC4xNjkuMjU0L2xhdGVzdC9hcGkvdG9rZW4iIFwKICAgIC1IICJYLWF3cy1lYzItbWV0YWRh
dGEtdG9rZW4tdHRsLXNlY29uZHM6IDIxNjAwIiAyPi9kZXYvbnVsbCB8fCB0cnVlCn0KCmltZHNf
Z2V0KCkgewogIGxvY2FsIHBhdGg9IiQxIiB0b2tlbgogIHRva2VuPSIkKGltZHNfdG9rZW4pIgog
IGlmIFtbIC1uICIkdG9rZW4iIF1dOyB0aGVuCiAgICBjdXJsIC1mc1MgLW0gMiAtSCAiWC1hd3Mt
ZWMyLW1ldGFkYXRhLXRva2VuOiAkdG9rZW4iICJodHRwOi8vMTY5LjI1NC4xNjkuMjU0L2xhdGVz
dC8kcGF0aCIgMj4vZGV2L251bGwgfHwgdHJ1ZQogIGVsc2UKICAgIGN1cmwgLWZzUyAtbSAyICJo
dHRwOi8vMTY5LjI1NC4xNjkuMjU0L2xhdGVzdC8kcGF0aCIgMj4vZGV2L251bGwgfHwgdHJ1ZQog
IGZpCn0KCmRldGVjdF9sb2NhbF9pbnN0YW5jZV9pZCgpIHsKICBpbWRzX2dldCAibWV0YS1kYXRh
L2luc3RhbmNlLWlkIgp9CgpkZXRlY3RfbG9jYWxfcmVnaW9uKCkgewogIGxvY2FsIGRvYwogIGRv
Yz0iJChpbWRzX2dldCAiZHluYW1pYy9pbnN0YW5jZS1pZGVudGl0eS9kb2N1bWVudCIpIgogIGVj
aG8gIiRkb2MiIHwganEgLXIgJy5yZWdpb24gLy8gZW1wdHknIDI+L2Rldi9udWxsIHx8IHRydWUK
fQoKYXdzX2F1dGhfc2V0dXAoKSB7CiAgaW5zdGFsbF9yZXF1aXJlbWVudHMgfHwgcmV0dXJuIDEK
ICBsb2FkX2NvbmZpZwoKICBsb2NhbCBwcm9maWxlIHJlZ2lvbiBkZWZhdWx0X3JlZ2lvbiBhY2Nv
dW50IGFybiBjaG9pY2UKICBwcm9maWxlPSIkKGFzayAiQVdTIENMSSBwcm9maWxlIG5hbWUiICIk
e0FXU19QUk9GSUxFOi1kZWZhdWx0fSIpIgogIFtbIC16ICIkcHJvZmlsZSIgXV0gJiYgcHJvZmls
ZT0iZGVmYXVsdCIKICBzZXRfY29uZiBBV1NfUFJPRklMRSAiJHByb2ZpbGUiCiAgQVdTX1BST0ZJ
TEU9IiRwcm9maWxlIgoKICBkZWZhdWx0X3JlZ2lvbj0iJHtBV1NfUkVHSU9OOi19IgogIFtbIC16
ICIkZGVmYXVsdF9yZWdpb24iIF1dICYmIGRlZmF1bHRfcmVnaW9uPSIkKGRldGVjdF9sb2NhbF9y
ZWdpb24pIgogIGlmIFtbIC16ICIkZGVmYXVsdF9yZWdpb24iIF1dOyB0aGVuCiAgICBkZWZhdWx0
X3JlZ2lvbj0iJChhd3MgY29uZmlndXJlIGdldCByZWdpb24gLS1wcm9maWxlICIkcHJvZmlsZSIg
Mj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgZmkKICBbWyAteiAiJGRlZmF1bHRfcmVnaW9uIiB8fCAi
JGRlZmF1bHRfcmVnaW9uIiA9PSAiTm9uZSIgXV0gJiYgZGVmYXVsdF9yZWdpb249InVzLWVhc3Qt
MSIKICByZWdpb249IiQoYXNrICJBV1MgcmVnaW9uIHRvIG1hbmFnZSwgZXhhbXBsZTogZXUtY2Vu
dHJhbC0xIiAiJGRlZmF1bHRfcmVnaW9uIikiCiAgW1sgLXogIiRyZWdpb24iIF1dICYmIHsgZXJy
ICJBV1MgcmVnaW9uIGNhbm5vdCBiZSBlbXB0eS4iOyByZXR1cm4gMTsgfQogIHNldF9jb25mIEFX
U19SRUdJT04gIiRyZWdpb24iCiAgQVdTX1JFR0lPTj0iJHJlZ2lvbiIKCiAgaWYgYWNjb3VudD0i
JChhd3NfY2xpIHN0cyBnZXQtY2FsbGVyLWlkZW50aXR5IC0tcXVlcnkgQWNjb3VudCAtLW91dHB1
dCB0ZXh0IDI+L2Rldi9udWxsKSI7IHRoZW4KICAgIGFybj0iJChhd3NfY2xpIHN0cyBnZXQtY2Fs
bGVyLWlkZW50aXR5IC0tcXVlcnkgQXJuIC0tb3V0cHV0IHRleHQgMj4vZGV2L251bGwgfHwgdHJ1
ZSkiCiAgICBsb2cgIkFXUyBhdXRoZW50aWNhdGlvbiB3b3Jrcy4gQWNjb3VudDogJGFjY291bnQi
CiAgICBlY2hvICIgIEFSTjogJHthcm46LXVua25vd259IgogICAgcmV0dXJuIDAKICBmaQoKICB3
YXJuICJBV1MgQ0xJIGlzIG5vdCBhdXRoZW50aWNhdGVkIGZvciBwcm9maWxlICckcHJvZmlsZScu
IgogIGVjaG8KICBlY2hvICJDaG9vc2UgaG93IHRvIGNvbmZpZ3VyZSBBV1MgQ0xJIGZvciByb290
L3N5c3RlbWQ6IgogIGVjaG8gIiAgMSkgYXdzIGNvbmZpZ3VyZSAgICAgICAgKGFjY2VzcyBrZXkg
KyBzZWNyZXQpIgogIGVjaG8gIiAgMikgYXdzIGNvbmZpZ3VyZSBzc28gICAgKGJyb3dzZXIvU1NP
IGxvZ2luKSIKICBlY2hvICIgIDMpIFVzZSBFQzIgSUFNIHJvbGUgLyBhbHJlYWR5IGNvbmZpZ3Vy
ZWQsIGp1c3QgdGVzdCBhZ2FpbiIKICBlY2hvICIgIDApIENhbmNlbCIKICBjaG9pY2U9IiQoYXNr
ICJDaG9vc2UiICIxIikiCiAgY2FzZSAiJGNob2ljZSIgaW4KICAgIDEpCiAgICAgIGF3cyBjb25m
aWd1cmUgLS1wcm9maWxlICIkcHJvZmlsZSIgfHwgcmV0dXJuIDEKICAgICAgOzsKICAgIDIpCiAg
ICAgIGF3cyBjb25maWd1cmUgc3NvIC0tcHJvZmlsZSAiJHByb2ZpbGUiIHx8IHJldHVybiAxCiAg
ICAgIGF3cyBzc28gbG9naW4gLS1wcm9maWxlICIkcHJvZmlsZSIgfHwgcmV0dXJuIDEKICAgICAg
OzsKICAgIDMpCiAgICAgIDs7CiAgICAwKQogICAgICByZXR1cm4gMQogICAgICA7OwogICAgKikK
ICAgICAgZXJyICJJbnZhbGlkIGNob2ljZS4iCiAgICAgIHJldHVybiAxCiAgICAgIDs7CiAgZXNh
YwoKICBpZiBhY2NvdW50PSIkKGF3c19jbGkgc3RzIGdldC1jYWxsZXItaWRlbnRpdHkgLS1xdWVy
eSBBY2NvdW50IC0tb3V0cHV0IHRleHQgMj4vZGV2L251bGwpIjsgdGhlbgogICAgYXJuPSIkKGF3
c19jbGkgc3RzIGdldC1jYWxsZXItaWRlbnRpdHkgLS1xdWVyeSBBcm4gLS1vdXRwdXQgdGV4dCAy
Pi9kZXYvbnVsbCB8fCB0cnVlKSIKICAgIGxvZyAiQVdTIGF1dGhlbnRpY2F0aW9uIHdvcmtzLiBB
Y2NvdW50OiAkYWNjb3VudCIKICAgIGVjaG8gIiAgQVJOOiAke2FybjotdW5rbm93bn0iCiAgZWxz
ZQogICAgZXJyICJBV1MgYXV0aGVudGljYXRpb24gc3RpbGwgZmFpbGVkLiBDaGVjayBJQU0gcGVy
bWlzc2lvbnMvcHJvZmlsZS9yZWdpb24uIgogICAgcmV0dXJuIDEKICBmaQp9CgpqcV9uYW1lX3Rh
ZygpIHsKICBqcSAtciAnKFsuVGFnc1tdPyB8IHNlbGVjdCguS2V5PT0iTmFtZSIpIHwgLlZhbHVl
XVswXSkgLy8gIi0iJwp9CgpkaXNjb3Zlcl9hd3NfcmVzb3VyY2VzKCkgewogIGF3c19hdXRoX3Nl
dHVwIHx8IHJldHVybiAxCiAgbG9hZF9jb25maWcKCiAgbG9jYWwgaW5zdGFuY2VzX2pzb24gY291
bnQgaSBsb2NhbF9pbnN0YW5jZSBkZWZhdWx0X2Nob2ljZSBjaG9pY2UgaW5zdGFuY2VfaWQgbmFt
ZSBzdGF0ZSBheiBwcml2IHB1YiB2cGMgc3VibmV0IGVuaXMKICBpbmZvICJEaXNjb3ZlcmluZyBF
QzIgaW5zdGFuY2VzIGluICRBV1NfUkVHSU9OLi4uIgogIGluc3RhbmNlc19qc29uPSIkKGF3c19j
bGkgZWMyIGRlc2NyaWJlLWluc3RhbmNlcyBcCiAgICAtLWZpbHRlcnMgIk5hbWU9aW5zdGFuY2Ut
c3RhdGUtbmFtZSxWYWx1ZXM9cGVuZGluZyxydW5uaW5nLHN0b3BwaW5nLHN0b3BwZWQiIFwKICAg
IC0tcXVlcnkgJ1Jlc2VydmF0aW9uc1tdLkluc3RhbmNlc1tdJyBcCiAgICAtLW91dHB1dCBqc29u
KSIgfHwgeyBlcnIgIkNvdWxkIG5vdCBsaXN0IEVDMiBpbnN0YW5jZXMuIjsgcmV0dXJuIDE7IH0K
ICBjb3VudD0iJChlY2hvICIkaW5zdGFuY2VzX2pzb24iIHwganEgJ2xlbmd0aCcpIgogIGlmIFtb
ICIkY291bnQiIC1lcSAwIF1dOyB0aGVuCiAgICBlcnIgIk5vIEVDMiBpbnN0YW5jZXMgZm91bmQg
aW4gcmVnaW9uICRBV1NfUkVHSU9OLiIKICAgIHJldHVybiAxCiAgZmkKCiAgbG9jYWxfaW5zdGFu
Y2U9IiQoZGV0ZWN0X2xvY2FsX2luc3RhbmNlX2lkKSIKICBkZWZhdWx0X2Nob2ljZT0iMSIKICBl
Y2hvCiAgZWNobyAiJHtCT0xEfUVDMiBpbnN0YW5jZXMgaW4gJEFXU19SRUdJT04ke1JFU0VUfSIK
ICBwcmludGYgIiAgJTJzKSAlLTIxcyAlLTI0cyAlLTEycyAlLTE0cyAlLTE2cyAlLTE1cyAlc1xu
IiAiIyIgIkluc3RhbmNlIElEIiAiTmFtZSIgIlN0YXRlIiAiQVoiICJQcml2YXRlIElQIiAiUHVi
bGljIElQIiAiRU5JcyIKICBmb3IgKChpPTA7IGk8Y291bnQ7IGkrKykpOyBkbwogICAgaW5zdGFu
Y2VfaWQ9IiQoZWNobyAiJGluc3RhbmNlc19qc29uIiB8IGpxIC1yICIuWyRpXS5JbnN0YW5jZUlk
IikiCiAgICBuYW1lPSIkKGVjaG8gIiRpbnN0YW5jZXNfanNvbiIgfCBqcSAtciAiLlskaV0gfCAo
Wy5UYWdzW10/IHwgc2VsZWN0KC5LZXk9PVwiTmFtZVwiKSB8IC5WYWx1ZV1bMF0pIC8vIFwiLVwi
IikiCiAgICBzdGF0ZT0iJChlY2hvICIkaW5zdGFuY2VzX2pzb24iIHwganEgLXIgIi5bJGldLlN0
YXRlLk5hbWUiKSIKICAgIGF6PSIkKGVjaG8gIiRpbnN0YW5jZXNfanNvbiIgfCBqcSAtciAiLlsk
aV0uUGxhY2VtZW50LkF2YWlsYWJpbGl0eVpvbmUiKSIKICAgIHByaXY9IiQoZWNobyAiJGluc3Rh
bmNlc19qc29uIiB8IGpxIC1yICIuWyRpXS5Qcml2YXRlSXBBZGRyZXNzIC8vIFwiLVwiIikiCiAg
ICBwdWI9IiQoZWNobyAiJGluc3RhbmNlc19qc29uIiB8IGpxIC1yICIuWyRpXS5QdWJsaWNJcEFk
ZHJlc3MgLy8gXCItXCIiKSIKICAgIGVuaXM9IiQoZWNobyAiJGluc3RhbmNlc19qc29uIiB8IGpx
IC1yICIuWyRpXS5OZXR3b3JrSW50ZXJmYWNlcyB8IGxlbmd0aCIpIgogICAgW1sgLW4gIiRsb2Nh
bF9pbnN0YW5jZSIgJiYgIiRsb2NhbF9pbnN0YW5jZSIgPT0gIiRpbnN0YW5jZV9pZCIgXV0gJiYg
ZGVmYXVsdF9jaG9pY2U9IiQoKGkrMSkpIgogICAgcHJpbnRmICIgICUyZCkgJS0yMXMgJS0yNHMg
JS0xMnMgJS0xNHMgJS0xNnMgJS0xNXMgJXMiICIkKChpKzEpKSIgIiRpbnN0YW5jZV9pZCIgIiRu
YW1lIiAiJHN0YXRlIiAiJGF6IiAiJHByaXYiICIkcHViIiAiJGVuaXMiCiAgICBbWyAtbiAiJGxv
Y2FsX2luc3RhbmNlIiAmJiAiJGxvY2FsX2luc3RhbmNlIiA9PSAiJGluc3RhbmNlX2lkIiBdXSAm
JiBwcmludGYgIiAgdGhpcy1zZXJ2ZXIiCiAgICBwcmludGYgIlxuIgogIGRvbmUKCiAgY2hvaWNl
PSIkKGFzayAiQ2hvb3NlIGluc3RhbmNlIG51bWJlciIgIiRkZWZhdWx0X2Nob2ljZSIpIgogIGlm
ICEgW1sgIiRjaG9pY2UiID1+IF5bMC05XSskIF1dIHx8ICgoIGNob2ljZSA8IDEgfHwgY2hvaWNl
ID4gY291bnQgKSk7IHRoZW4KICAgIGVyciAiSW52YWxpZCBpbnN0YW5jZSBjaG9pY2UuIgogICAg
cmV0dXJuIDEKICBmaQogIGluc3RhbmNlX2lkPSIkKGVjaG8gIiRpbnN0YW5jZXNfanNvbiIgfCBq
cSAtciAiLlskKChjaG9pY2UtMSkpXS5JbnN0YW5jZUlkIikiCiAgbmFtZT0iJChlY2hvICIkaW5z
dGFuY2VzX2pzb24iIHwganEgLXIgIi5bJCgoY2hvaWNlLTEpKV0gfCAoWy5UYWdzW10/IHwgc2Vs
ZWN0KC5LZXk9PVwiTmFtZVwiKSB8IC5WYWx1ZV1bMF0pIC8vIFwiLVwiIikiCgogIGxvY2FsIGVu
aXNfanNvbiBlbmlfY291bnQgZW5pX2lkIGRldiBtYWMgcHJpbWFyeV9wcml2YXRlIGlwcyBwdWJs
aWNfaXBzIGF0dGFjaG1lbnRfaWR4CiAgZW5pc19qc29uPSIkKGF3c19jbGkgZWMyIGRlc2NyaWJl
LW5ldHdvcmstaW50ZXJmYWNlcyBcCiAgICAtLWZpbHRlcnMgIk5hbWU9YXR0YWNobWVudC5pbnN0
YW5jZS1pZCxWYWx1ZXM9JGluc3RhbmNlX2lkIiBcCiAgICAtLW91dHB1dCBqc29uKSIgfHwgeyBl
cnIgIkNvdWxkIG5vdCBsaXN0IG5ldHdvcmsgaW50ZXJmYWNlcy4iOyByZXR1cm4gMTsgfQogIGVu
aV9jb3VudD0iJChlY2hvICIkZW5pc19qc29uIiB8IGpxICcuTmV0d29ya0ludGVyZmFjZXMgfCBs
ZW5ndGgnKSIKICBpZiBbWyAiJGVuaV9jb3VudCIgLWVxIDAgXV07IHRoZW4KICAgIGVyciAiTm8g
RU5JcyBmb3VuZCBmb3IgJGluc3RhbmNlX2lkLiIKICAgIHJldHVybiAxCiAgZmkKCiAgZWNobwog
IGVjaG8gIiR7Qk9MRH1OZXR3b3JrIGludGVyZmFjZXMgZm9yICRpbnN0YW5jZV9pZCR7UkVTRVR9
IgogIHByaW50ZiAiICAlMnMpICUtMjJzICUtNnMgJS0xOHMgJS0xOHMgJS0xNnMgJXNcbiIgIiMi
ICJFTkkiICJkZXYiICJNQUMiICJQcmltYXJ5IHByaXZhdGUiICJTdWJuZXQiICJQcml2YXRlL1B1
YmxpYyBJUHMiCiAgZm9yICgoaT0wOyBpPGVuaV9jb3VudDsgaSsrKSk7IGRvCiAgICBlbmlfaWQ9
IiQoZWNobyAiJGVuaXNfanNvbiIgfCBqcSAtciAiLk5ldHdvcmtJbnRlcmZhY2VzWyRpXS5OZXR3
b3JrSW50ZXJmYWNlSWQiKSIKICAgIGF0dGFjaG1lbnRfaWR4PSIkKGVjaG8gIiRlbmlzX2pzb24i
IHwganEgLXIgIi5OZXR3b3JrSW50ZXJmYWNlc1skaV0uQXR0YWNobWVudC5EZXZpY2VJbmRleCAv
LyBcIi1cIiIpIgogICAgbWFjPSIkKGVjaG8gIiRlbmlzX2pzb24iIHwganEgLXIgIi5OZXR3b3Jr
SW50ZXJmYWNlc1skaV0uTWFjQWRkcmVzcyIpIgogICAgcHJpbWFyeV9wcml2YXRlPSIkKGVjaG8g
IiRlbmlzX2pzb24iIHwganEgLXIgIi5OZXR3b3JrSW50ZXJmYWNlc1skaV0uUHJpdmF0ZUlwQWRk
cmVzc2VzW10gfCBzZWxlY3QoLlByaW1hcnk9PXRydWUpIHwgLlByaXZhdGVJcEFkZHJlc3MiKSIK
ICAgIHN1Ym5ldD0iJChlY2hvICIkZW5pc19qc29uIiB8IGpxIC1yICIuTmV0d29ya0ludGVyZmFj
ZXNbJGldLlN1Ym5ldElkIikiCiAgICBpcHM9IiQoZWNobyAiJGVuaXNfanNvbiIgfCBqcSAtciAi
Lk5ldHdvcmtJbnRlcmZhY2VzWyRpXS5Qcml2YXRlSXBBZGRyZXNzZXNbXSB8ICguUHJpdmF0ZUlw
QWRkcmVzcyArIFwiPT5cIiArICguQXNzb2NpYXRpb24uUHVibGljSXAgLy8gXCItXCIpKSIgfCBw
YXN0ZSAtc2QgJywnIC0pIgogICAgcHJpbnRmICIgICUyZCkgJS0yMnMgJS02cyAlLTE4cyAlLTE4
cyAlLTE2cyAlc1xuIiAiJCgoaSsxKSkiICIkZW5pX2lkIiAiJGF0dGFjaG1lbnRfaWR4IiAiJG1h
YyIgIiRwcmltYXJ5X3ByaXZhdGUiICIkc3VibmV0IiAiJGlwcyIKICBkb25lCiAgY2hvaWNlPSIk
KGFzayAiQ2hvb3NlIEVOSSBudW1iZXIiICIxIikiCiAgaWYgISBbWyAiJGNob2ljZSIgPX4gXlsw
LTldKyQgXV0gfHwgKCggY2hvaWNlIDwgMSB8fCBjaG9pY2UgPiBlbmlfY291bnQgKSk7IHRoZW4K
ICAgIGVyciAiSW52YWxpZCBFTkkgY2hvaWNlLiIKICAgIHJldHVybiAxCiAgZmkKCiAgbG9jYWwg
ZW5pX2pzb24gbW9kZV9jaG9pY2UgbW9kZSBwcml2YXRlX2Nob2ljZSBzZWNvbmRhcnlfY291bnQg
YWxsX2NvdW50IHNlbGVjdGVkX3ByaXZhdGUgaXNfcHJpbWFyeSByZWxlYXNlX3VubWFuYWdlZAog
IGVuaV9qc29uPSIkKGVjaG8gIiRlbmlzX2pzb24iIHwganEgIi5OZXR3b3JrSW50ZXJmYWNlc1sk
KChjaG9pY2UtMSkpXSIpIgogIGVuaV9pZD0iJChlY2hvICIkZW5pX2pzb24iIHwganEgLXIgJy5O
ZXR3b3JrSW50ZXJmYWNlSWQnKSIKICBtYWM9IiQoZWNobyAiJGVuaV9qc29uIiB8IGpxIC1yICcu
TWFjQWRkcmVzcycpIgogIHN1Ym5ldD0iJChlY2hvICIkZW5pX2pzb24iIHwganEgLXIgJy5TdWJu
ZXRJZCcpIgogIHZwYz0iJChlY2hvICIkZW5pX2pzb24iIHwganEgLXIgJy5WcGNJZCcpIgogIHBy
aW1hcnlfcHJpdmF0ZT0iJChlY2hvICIkZW5pX2pzb24iIHwganEgLXIgJy5Qcml2YXRlSXBBZGRy
ZXNzZXNbXSB8IHNlbGVjdCguUHJpbWFyeT09dHJ1ZSkgfCAuUHJpdmF0ZUlwQWRkcmVzcycpIgoK
ICBlY2hvCiAgZWNobyAiJHtCT0xEfVJvdGF0aW9uIHRhcmdldCBtb2RlJHtSRVNFVH0iCiAgZWNo
byAiICAxKSBTZWNvbmRhcnkgcHJpdmF0ZSBJUCBtb2RlICAocmVjb21tZW5kZWQ7IG1haW4gRUMy
IHB1YmxpYyBJUCBzdGF5cyB1bnRvdWNoZWQpIgogIGVjaG8gIiAgMikgUmVwbGFjZSBFSVAgb24g
YSBjaG9zZW4gZXhpc3RpbmcgcHJpdmF0ZSBJUCAgKGFkdmFuY2VkOyBjYW4gaW50ZXJydXB0IFNT
SCBpZiBwcmltYXJ5KSIKICBtb2RlX2Nob2ljZT0iJChhc2sgIkNob29zZSBtb2RlIiAiMSIpIgog
IGNhc2UgIiRtb2RlX2Nob2ljZSIgaW4KICAgIDEpCiAgICAgIG1vZGU9InNlY29uZGFyeSIKICAg
ICAgc2Vjb25kYXJ5X2NvdW50PSIkKGVjaG8gIiRlbmlfanNvbiIgfCBqcSAnWy5Qcml2YXRlSXBB
ZGRyZXNzZXNbXSB8IHNlbGVjdCguUHJpbWFyeSE9dHJ1ZSldIHwgbGVuZ3RoJykiCiAgICAgIGlm
IFtbICIkc2Vjb25kYXJ5X2NvdW50IiAtZ3QgMCBdXTsgdGhlbgogICAgICAgIGVjaG8KICAgICAg
ICBlY2hvICIke0JPTER9RXhpc3Rpbmcgc2Vjb25kYXJ5IHByaXZhdGUgSVBzJHtSRVNFVH0iCiAg
ICAgICAgZm9yICgoaT0wOyBpPHNlY29uZGFyeV9jb3VudDsgaSsrKSk7IGRvCiAgICAgICAgICBz
ZWxlY3RlZF9wcml2YXRlPSIkKGVjaG8gIiRlbmlfanNvbiIgfCBqcSAtciAiWy5Qcml2YXRlSXBB
ZGRyZXNzZXNbXSB8IHNlbGVjdCguUHJpbWFyeSE9dHJ1ZSldWyRpXS5Qcml2YXRlSXBBZGRyZXNz
IikiCiAgICAgICAgICBwdWI9IiQoZWNobyAiJGVuaV9qc29uIiB8IGpxIC1yICJbLlByaXZhdGVJ
cEFkZHJlc3Nlc1tdIHwgc2VsZWN0KC5QcmltYXJ5IT10cnVlKV1bJGldLkFzc29jaWF0aW9uLlB1
YmxpY0lwIC8vIFwiLVwiIikiCiAgICAgICAgICBwcmludGYgIiAgJTJkKSAlLTE2cyBwdWJsaWM9
JXNcbiIgIiQoKGkrMSkpIiAiJHNlbGVjdGVkX3ByaXZhdGUiICIkcHViIgogICAgICAgIGRvbmUK
ICAgICAgICBlY2hvICIgIEMpIENyZWF0ZSBhIG5ldyBzZWNvbmRhcnkgcHJpdmF0ZSBJUCBhdXRv
bWF0aWNhbGx5IgogICAgICAgIHByaXZhdGVfY2hvaWNlPSIkKGFzayAiQ2hvb3NlIHNlY29uZGFy
eSBwcml2YXRlIElQIG51bWJlciBvciBDIiAiQyIpIgogICAgICAgIGlmIFtbICIkcHJpdmF0ZV9j
aG9pY2UiID1+IF5bQ2NdJCBdXTsgdGhlbgogICAgICAgICAgc2VsZWN0ZWRfcHJpdmF0ZT0iQVVU
TyIKICAgICAgICBlbGlmIFtbICIkcHJpdmF0ZV9jaG9pY2UiID1+IF5bMC05XSskIF1dICYmICgo
IHByaXZhdGVfY2hvaWNlID49IDEgJiYgcHJpdmF0ZV9jaG9pY2UgPD0gc2Vjb25kYXJ5X2NvdW50
ICkpOyB0aGVuCiAgICAgICAgICBzZWxlY3RlZF9wcml2YXRlPSIkKGVjaG8gIiRlbmlfanNvbiIg
fCBqcSAtciAiWy5Qcml2YXRlSXBBZGRyZXNzZXNbXSB8IHNlbGVjdCguUHJpbWFyeSE9dHJ1ZSld
WyQoKHByaXZhdGVfY2hvaWNlLTEpKV0uUHJpdmF0ZUlwQWRkcmVzcyIpIgogICAgICAgIGVsc2UK
ICAgICAgICAgIGVyciAiSW52YWxpZCBzZWNvbmRhcnkgcHJpdmF0ZSBJUCBjaG9pY2UuIgogICAg
ICAgICAgcmV0dXJuIDEKICAgICAgICBmaQogICAgICBlbHNlCiAgICAgICAgc2VsZWN0ZWRfcHJp
dmF0ZT0iQVVUTyIKICAgICAgICBsb2cgIk5vIHNlY29uZGFyeSBwcml2YXRlIElQcyBmb3VuZC4g
U2V0dXAgd2lsbCBjcmVhdGUgb25lIGF1dG9tYXRpY2FsbHkuIgogICAgICBmaQogICAgICBzZXRf
Y29uZiBBV1NfVEFSR0VUX01PREUgIiRtb2RlIgogICAgICBzZXRfY29uZiBBV1NfUFJJVkFURV9J
UCAiJHNlbGVjdGVkX3ByaXZhdGUiCiAgICAgIHNldF9jb25mIFJFTEVBU0VfT0xEX1VOTUFOQUdF
RCAiZmFsc2UiCiAgICAgIDs7CiAgICAyKQogICAgICBtb2RlPSJyZXBsYWNlIgogICAgICBhbGxf
Y291bnQ9IiQoZWNobyAiJGVuaV9qc29uIiB8IGpxICcuUHJpdmF0ZUlwQWRkcmVzc2VzIHwgbGVu
Z3RoJykiCiAgICAgIGVjaG8KICAgICAgZWNobyAiJHtCT0xEfVByaXZhdGUgSVBzIG9uICRlbmlf
aWQke1JFU0VUfSIKICAgICAgZm9yICgoaT0wOyBpPGFsbF9jb3VudDsgaSsrKSk7IGRvCiAgICAg
ICAgc2VsZWN0ZWRfcHJpdmF0ZT0iJChlY2hvICIkZW5pX2pzb24iIHwganEgLXIgIi5Qcml2YXRl
SXBBZGRyZXNzZXNbJGldLlByaXZhdGVJcEFkZHJlc3MiKSIKICAgICAgICBpc19wcmltYXJ5PSIk
KGVjaG8gIiRlbmlfanNvbiIgfCBqcSAtciAiLlByaXZhdGVJcEFkZHJlc3Nlc1skaV0uUHJpbWFy
eSIpIgogICAgICAgIHB1Yj0iJChlY2hvICIkZW5pX2pzb24iIHwganEgLXIgIi5Qcml2YXRlSXBB
ZGRyZXNzZXNbJGldLkFzc29jaWF0aW9uLlB1YmxpY0lwIC8vIFwiLVwiIikiCiAgICAgICAgcHJp
bnRmICIgICUyZCkgJS0xNnMgcHJpbWFyeT0lLTVzIHB1YmxpYz0lc1xuIiAiJCgoaSsxKSkiICIk
c2VsZWN0ZWRfcHJpdmF0ZSIgIiRpc19wcmltYXJ5IiAiJHB1YiIKICAgICAgZG9uZQogICAgICBw
cml2YXRlX2Nob2ljZT0iJChhc2sgIkNob29zZSBwcml2YXRlIElQIG51bWJlciB0byByZXBsYWNl
L3JvdGF0ZSBpdHMgRUlQIiAiMSIpIgogICAgICBpZiAhIFtbICIkcHJpdmF0ZV9jaG9pY2UiID1+
IF5bMC05XSskIF1dIHx8ICgoIHByaXZhdGVfY2hvaWNlIDwgMSB8fCBwcml2YXRlX2Nob2ljZSA+
IGFsbF9jb3VudCApKTsgdGhlbgogICAgICAgIGVyciAiSW52YWxpZCBwcml2YXRlIElQIGNob2lj
ZS4iCiAgICAgICAgcmV0dXJuIDEKICAgICAgZmkKICAgICAgc2VsZWN0ZWRfcHJpdmF0ZT0iJChl
Y2hvICIkZW5pX2pzb24iIHwganEgLXIgIi5Qcml2YXRlSXBBZGRyZXNzZXNbJCgocHJpdmF0ZV9j
aG9pY2UtMSkpXS5Qcml2YXRlSXBBZGRyZXNzIikiCiAgICAgIGlzX3ByaW1hcnk9IiQoZWNobyAi
JGVuaV9qc29uIiB8IGpxIC1yICIuUHJpdmF0ZUlwQWRkcmVzc2VzWyQoKHByaXZhdGVfY2hvaWNl
LTEpKV0uUHJpbWFyeSIpIgogICAgICBpZiBbWyAiJGlzX3ByaW1hcnkiID09ICJ0cnVlIiBdXTsg
dGhlbgogICAgICAgIHdhcm4gIllvdSBzZWxlY3RlZCB0aGUgUFJJTUFSWSBwcml2YXRlIElQLiBS
b3RhdGluZyB0aGlzIEVJUCBjYW4gZHJvcCB5b3VyIGN1cnJlbnQgU1NIIHNlc3Npb24gaWYgeW91
IGNvbm5lY3QgdGhyb3VnaCBpdC4iCiAgICAgICAgYXNrX3llc19ubyAiSSB1bmRlcnN0YW5kOyBj
b250aW51ZSB3aXRoIHByaW1hcnkgRUlQIHJlcGxhY2VtZW50IiAibiIgfHwgcmV0dXJuIDEKICAg
ICAgZmkKICAgICAgcmVsZWFzZV91bm1hbmFnZWQ9ImZhbHNlIgogICAgICBpZiBhc2tfeWVzX25v
ICJSZWxlYXNlIHRoZSBvbGQgRUlQIGV2ZW4gaWYgdGhpcyB0b29sIGRpZCBub3QgY3JlYXRlIGl0
PyBEYW5nZXJvdXMgaWYgeW91IGNhcmUgYWJvdXQgdGhhdCBJUCIgIm4iOyB0aGVuCiAgICAgICAg
cmVsZWFzZV91bm1hbmFnZWQ9InRydWUiCiAgICAgIGZpCiAgICAgIHNldF9jb25mIEFXU19UQVJH
RVRfTU9ERSAiJG1vZGUiCiAgICAgIHNldF9jb25mIEFXU19QUklWQVRFX0lQICIkc2VsZWN0ZWRf
cHJpdmF0ZSIKICAgICAgc2V0X2NvbmYgUkVMRUFTRV9PTERfVU5NQU5BR0VEICIkcmVsZWFzZV91
bm1hbmFnZWQiCiAgICAgIDs7CiAgICAqKQogICAgICBlcnIgIkludmFsaWQgbW9kZSBjaG9pY2Uu
IgogICAgICByZXR1cm4gMQogICAgICA7OwogIGVzYWMKCiAgc2V0X2NvbmYgQVdTX0lOU1RBTkNF
X0lEICIkaW5zdGFuY2VfaWQiCiAgc2V0X2NvbmYgQVdTX0lOU1RBTkNFX05BTUUgIiRuYW1lIgog
IHNldF9jb25mIEFXU19FTklfSUQgIiRlbmlfaWQiCiAgc2V0X2NvbmYgQVdTX0VOSV9NQUMgIiRt
YWMiCiAgc2V0X2NvbmYgQVdTX1NVQk5FVF9JRCAiJHN1Ym5ldCIKICBzZXRfY29uZiBBV1NfVlBD
X0lEICIkdnBjIgogIHNldF9jb25mIEVJUF9OQU1FX1BSRUZJWCAiJEVJUF9OQU1FX1BSRUZJWCIK
ICBzZXRfY29uZiBMSU5VWF9QUkVGSVggIiRERUZBVUxUX0xJTlVYX1BSRUZJWCIKICBzZXRfY29u
ZiBSRUxFQVNFX09MRF9NQU5BR0VEICJ0cnVlIgoKICBsb2cgIkFXUyBFQzIvRU5JIGNvbmZpZyBz
YXZlZC4iCiAgZWNobwogIHNob3dfY29uZmlnX3Nob3J0Cn0KCnByaXZhdGVfaXBfZXhpc3RzX29u
X2VuaSgpIHsKICBsb2NhbCBpcD0iJDEiIG4KICBuPSIkKGF3c19jbGkgZWMyIGRlc2NyaWJlLW5l
dHdvcmstaW50ZXJmYWNlcyAtLW5ldHdvcmstaW50ZXJmYWNlLWlkcyAiJEFXU19FTklfSUQiIFwK
ICAgIC0tcXVlcnkgIk5ldHdvcmtJbnRlcmZhY2VzWzBdLlByaXZhdGVJcEFkZHJlc3Nlc1s/UHJp
dmF0ZUlwQWRkcmVzcz09JyRpcCddIHwgbGVuZ3RoKEApIiBcCiAgICAtLW91dHB1dCB0ZXh0IDI+
L2Rldi9udWxsIHx8IGVjaG8gMCkiCiAgW1sgIiRuIiAhPSAiMCIgJiYgIiRuIiAhPSAiTm9uZSIg
XV0KfQoKcHJpdmF0ZV9pcF9pc19wcmltYXJ5KCkgewogIGxvY2FsIGlwPSIkMSIgdgogIHY9IiQo
YXdzX2NsaSBlYzIgZGVzY3JpYmUtbmV0d29yay1pbnRlcmZhY2VzIC0tbmV0d29yay1pbnRlcmZh
Y2UtaWRzICIkQVdTX0VOSV9JRCIgXAogICAgLS1xdWVyeSAiTmV0d29ya0ludGVyZmFjZXNbMF0u
UHJpdmF0ZUlwQWRkcmVzc2VzWz9Qcml2YXRlSXBBZGRyZXNzPT0nJGlwJ10uUHJpbWFyeSB8IFsw
XSIgXAogICAgLS1vdXRwdXQgdGV4dCAyPi9kZXYvbnVsbCB8fCB0cnVlKSIKICBbWyAiJHYiID09
ICJUcnVlIiB8fCAiJHYiID09ICJ0cnVlIiBdXQp9Cgphc3NpZ25fbmV3X3NlY29uZGFyeV9wcml2
YXRlX2lwKCkgewogIGxvY2FsIGpzb24gaXAKICBpbmZvICJBc3NpZ25pbmcgYSBuZXcgc2Vjb25k
YXJ5IHByaXZhdGUgSVB2NCB0byAkQVdTX0VOSV9JRC4uLiIKICBqc29uPSIkKGF3c19jbGkgZWMy
IGFzc2lnbi1wcml2YXRlLWlwLWFkZHJlc3NlcyBcCiAgICAtLW5ldHdvcmstaW50ZXJmYWNlLWlk
ICIkQVdTX0VOSV9JRCIgXAogICAgLS1zZWNvbmRhcnktcHJpdmF0ZS1pcC1hZGRyZXNzLWNvdW50
IDEgXAogICAgLS1vdXRwdXQganNvbikiIHx8IHsgZXJyICJDb3VsZCBub3QgYXNzaWduIHNlY29u
ZGFyeSBwcml2YXRlIElQLiBDaGVjayBpbnN0YW5jZSB0eXBlL0lQIHF1b3RhL3N1Ym5ldCBjYXBh
Y2l0eS4iOyByZXR1cm4gMTsgfQogIGlwPSIkKGVjaG8gIiRqc29uIiB8IGpxIC1yICcuQXNzaWdu
ZWRQcml2YXRlSXBBZGRyZXNzZXNbMF0uUHJpdmF0ZUlwQWRkcmVzcyAvLyBlbXB0eScpIgogIGlm
IFtbIC16ICIkaXAiIF1dOyB0aGVuCiAgICAjIEZhbGxiYWNrIGZvciB1bnVzdWFsIENMSSBvdXRw
dXQ6IHBpY2sgdGhlIG5ld2VzdCBzZWNvbmRhcnkgd2l0aG91dCBhbiBFSVAuCiAgICBpcD0iJChh
d3NfY2xpIGVjMiBkZXNjcmliZS1uZXR3b3JrLWludGVyZmFjZXMgLS1uZXR3b3JrLWludGVyZmFj
ZS1pZHMgIiRBV1NfRU5JX0lEIiBcCiAgICAgIC0tcXVlcnkgJ05ldHdvcmtJbnRlcmZhY2VzWzBd
LlByaXZhdGVJcEFkZHJlc3Nlc1s/UHJpbWFyeT09YGZhbHNlYCAmJiAhQXNzb2NpYXRpb25dLlBy
aXZhdGVJcEFkZHJlc3MgfCBbLTFdJyBcCiAgICAgIC0tb3V0cHV0IHRleHQgMj4vZGV2L251bGwg
fHwgdHJ1ZSkiCiAgZmkKICBbWyAteiAiJGlwIiB8fCAiJGlwIiA9PSAiTm9uZSIgXV0gJiYgeyBl
cnIgIkFXUyBhc3NpZ25lZCBhIHByaXZhdGUgSVAgYnV0IEkgY291bGQgbm90IHJlYWQgaXQuIjsg
cmV0dXJuIDE7IH0KICBzZXRfY29uZiBBV1NfUFJJVkFURV9JUCAiJGlwIgogIEFXU19QUklWQVRF
X0lQPSIkaXAiCiAgbG9nICJTZWNvbmRhcnkgcHJpdmF0ZSBJUCBhc3NpZ25lZDogJGlwIgp9Cgpm
aW5kX2xpbnV4X2lmYWNlX2Zvcl9lbmkoKSB7CiAgbG9jYWwgbWFjPSIke0FXU19FTklfTUFDOi19
IiBwIGlmYWNlCiAgaWYgW1sgLW4gIiRtYWMiIF1dOyB0aGVuCiAgICBtYWM9IiQoZWNobyAiJG1h
YyIgfCB0ciAnWzp1cHBlcjpdJyAnWzpsb3dlcjpdJykiCiAgICBmb3IgcCBpbiAvc3lzL2NsYXNz
L25ldC8qL2FkZHJlc3M7IGRvCiAgICAgIFtbIC1mICIkcCIgXV0gfHwgY29udGludWUKICAgICAg
aWYgW1sgIiQodHIgJ1s6dXBwZXI6XScgJ1s6bG93ZXI6XScgPCAiJHAiKSIgPT0gIiRtYWMiIF1d
OyB0aGVuCiAgICAgICAgaWZhY2U9IiQoYmFzZW5hbWUgIiQoZGlybmFtZSAiJHAiKSIpIgogICAg
ICAgIGVjaG8gIiRpZmFjZSIKICAgICAgICByZXR1cm4gMAogICAgICBmaQogICAgZG9uZQogIGZp
CiAgaXAgcm91dGUgc2hvdyBkZWZhdWx0IDI+L2Rldi9udWxsIHwgYXdrICd7cHJpbnQgJDU7IGV4
aXR9Jwp9CgplbnN1cmVfbGludXhfcHJpdmF0ZV9pcCgpIHsKICBsb2NhbCBwcml2YXRlX2lwPSIk
MSIgbG9jYWxfaWQgaWZhY2UgcHJlZml4CiAgW1sgLXogIiRwcml2YXRlX2lwIiB8fCAiJHByaXZh
dGVfaXAiID09ICJBVVRPIiB8fCAiJHByaXZhdGVfaXAiID09ICJOb25lIiBdXSAmJiByZXR1cm4g
MAoKICBsb2NhbF9pZD0iJChkZXRlY3RfbG9jYWxfaW5zdGFuY2VfaWQpIgogIGlmIFtbIC16ICIk
bG9jYWxfaWQiIF1dOyB0aGVuCiAgICB3YXJuICJUaGlzIGRvZXMgbm90IGxvb2sgbGlrZSB0aGUg
dGFyZ2V0IEVDMiBpbnN0YW5jZSwgc28gSSBjYW5ub3QgYWRkICRwcml2YXRlX2lwIGluc2lkZSBM
aW51eC4gUnVuIHRoaXMgc2NyaXB0IG9uIHRoZSBFQzIgaW5zdGFuY2Ugb3IgYWRkIHRoZSBJUCBt
YW51YWxseS4iCiAgICByZXR1cm4gMAogIGZpCiAgaWYgW1sgLW4gIiR7QVdTX0lOU1RBTkNFX0lE
Oi19IiAmJiAiJGxvY2FsX2lkIiAhPSAiJEFXU19JTlNUQU5DRV9JRCIgXV07IHRoZW4KICAgIHdh
cm4gIlRoaXMgc2NyaXB0IGlzIHJ1bm5pbmcgb24gJGxvY2FsX2lkLCBub3QgdGFyZ2V0ICRBV1Nf
SU5TVEFOQ0VfSUQuIFNraXBwaW5nIExpbnV4IHByaXZhdGUgSVAgYWRkLiIKICAgIHJldHVybiAw
CiAgZmkKCiAgaWZhY2U9IiQoZmluZF9saW51eF9pZmFjZV9mb3JfZW5pKSIKICBpZiBbWyAteiAi
JGlmYWNlIiBdXTsgdGhlbgogICAgd2FybiAiQ291bGQgbm90IGRldGVjdCBMaW51eCBpbnRlcmZh
Y2UgZm9yICRBV1NfRU5JX0lELiBBZGQgJHByaXZhdGVfaXAgbWFudWFsbHkgaW5zaWRlIHRoZSBp
bnN0YW5jZS4iCiAgICByZXR1cm4gMAogIGZpCgogIGlmIGlwIC1vIC1mIGluZXQgYWRkciBzaG93
IGRldiAiJGlmYWNlIiB8IGdyZXAgLXFFICJbWzpzcGFjZTpdXSR7cHJpdmF0ZV9pcH0vIjsgdGhl
bgogICAgbG9nICJMaW51eCBhbHJlYWR5IGhhcyAkcHJpdmF0ZV9pcCBvbiAkaWZhY2UuIgogIGVs
c2UKICAgIHByZWZpeD0iJHtMSU5VWF9QUkVGSVg6LSRERUZBVUxUX0xJTlVYX1BSRUZJWH0iCiAg
ICBpbmZvICJBZGRpbmcgc2Vjb25kYXJ5IHByaXZhdGUgSVAgaW5zaWRlIExpbnV4OiAkcHJpdmF0
ZV9pcC8kcHJlZml4IG9uICRpZmFjZSIKICAgIGlwIGFkZHIgYWRkICIkcHJpdmF0ZV9pcC8kcHJl
Zml4IiBkZXYgIiRpZmFjZSIgfHwgeyB3YXJuICJMaW51eCBJUCBhZGQgZmFpbGVkLiBZb3UgbWF5
IG5lZWQgdG8gYWRkICRwcml2YXRlX2lwIG1hbnVhbGx5IG9yIHZpYSBuZXRwbGFuL2Nsb3VkLWlu
aXQuIjsgcmV0dXJuIDA7IH0KICAgIGxvZyAiTGludXggSVAgZW5hYmxlZC4iCiAgZmkKfQoKZ2V0
X3RhcmdldF9hZGRyZXNzX2pzb24oKSB7CiAgYXdzX2NsaSBlYzIgZGVzY3JpYmUtYWRkcmVzc2Vz
IFwKICAgIC0tZmlsdGVycyAiTmFtZT1uZXR3b3JrLWludGVyZmFjZS1pZCxWYWx1ZXM9JEFXU19F
TklfSUQiICJOYW1lPXByaXZhdGUtaXAtYWRkcmVzcyxWYWx1ZXM9JEFXU19QUklWQVRFX0lQIiBc
CiAgICAtLXF1ZXJ5ICdBZGRyZXNzZXNbMF0nIFwKICAgIC0tb3V0cHV0IGpzb24gMj4vZGV2L251
bGwgfHwgdHJ1ZQp9CgpnZXRfY3VycmVudF90YXJnZXRfcHVibGljX2lwKCkgewogIGxvY2FsIGpz
b24KICBqc29uPSIkKGdldF90YXJnZXRfYWRkcmVzc19qc29uKSIKICBlY2hvICIkanNvbiIgfCBq
cSAtciAnLlB1YmxpY0lwIC8vIGVtcHR5JyAyPi9kZXYvbnVsbCB8fCB0cnVlCn0KCmdldF9jdXJy
ZW50X3RhcmdldF9hbGxvY2F0aW9uX2lkKCkgewogIGxvY2FsIGpzb24KICBqc29uPSIkKGdldF90
YXJnZXRfYWRkcmVzc19qc29uKSIKICBlY2hvICIkanNvbiIgfCBqcSAtciAnLkFsbG9jYXRpb25J
ZCAvLyBlbXB0eScgMj4vZGV2L251bGwgfHwgdHJ1ZQp9CgpnZXRfY3VycmVudF90YXJnZXRfYXNz
b2NpYXRpb25faWQoKSB7CiAgbG9jYWwganNvbgogIGpzb249IiQoZ2V0X3RhcmdldF9hZGRyZXNz
X2pzb24pIgogIGVjaG8gIiRqc29uIiB8IGpxIC1yICcuQXNzb2NpYXRpb25JZCAvLyBlbXB0eScg
Mj4vZGV2L251bGwgfHwgdHJ1ZQp9CgphbGxvY2F0aW9uX2lzX21hbmFnZWQoKSB7CiAgbG9jYWwg
YWxsb2NhdGlvbl9pZD0iJDEiIG4KICBbWyAteiAiJGFsbG9jYXRpb25faWQiIHx8ICIkYWxsb2Nh
dGlvbl9pZCIgPT0gIk5vbmUiIF1dICYmIHJldHVybiAxCiAgbj0iJChhd3NfY2xpIGVjMiBkZXNj
cmliZS1hZGRyZXNzZXMgLS1hbGxvY2F0aW9uLWlkcyAiJGFsbG9jYXRpb25faWQiIFwKICAgIC0t
cXVlcnkgIkFkZHJlc3Nlc1swXS5UYWdzWz9LZXk9PSdyZWZyZXNoaXAnICYmIFZhbHVlPT0nbWFu
YWdlZCddIHwgbGVuZ3RoKEApIiBcCiAgICAtLW91dHB1dCB0ZXh0IDI+L2Rldi9udWxsIHx8IGVj
aG8gMCkiCiAgW1sgIiRuIiAhPSAiMCIgJiYgIiRuIiAhPSAiTm9uZSIgXV0KfQoKYWxsb2NhdGlv
bl9wdWJsaWNfaXAoKSB7CiAgbG9jYWwgYWxsb2NhdGlvbl9pZD0iJDEiCiAgYXdzX2NsaSBlYzIg
ZGVzY3JpYmUtYWRkcmVzc2VzIC0tYWxsb2NhdGlvbi1pZHMgIiRhbGxvY2F0aW9uX2lkIiAtLXF1
ZXJ5ICdBZGRyZXNzZXNbMF0uUHVibGljSXAnIC0tb3V0cHV0IHRleHQgMj4vZGV2L251bGwgfHwg
dHJ1ZQp9CgphbGxvY2F0ZV9tYW5hZ2VkX2VpcCgpIHsKICBsb2NhbCBzdGFtcCBqc29uIGFsbG9j
YXRpb25faWQgcHVibGljX2lwIG5hbWUKICBzdGFtcD0iJChkYXRlICslWSVtJWQlSCVNJVMpIgog
IG5hbWU9IiR7RUlQX05BTUVfUFJFRklYOi1hd3NyZWZyZXNoaXAtZWlwfS0kc3RhbXAiCiAgaW5m
byAiQWxsb2NhdGluZyBuZXcgRWxhc3RpYyBJUDogJG5hbWUiID4mMgogIGpzb249IiQoYXdzX2Ns
aSBlYzIgYWxsb2NhdGUtYWRkcmVzcyAtLWRvbWFpbiB2cGMgLS1vdXRwdXQganNvbikiIHx8IHsg
ZXJyICJFbGFzdGljIElQIGFsbG9jYXRpb24gZmFpbGVkLiBDaGVjayBFSVAgcXVvdGEgYW5kIEFX
UyBiaWxsaW5nL3Blcm1pc3Npb25zLiI7IHJldHVybiAxOyB9CiAgYWxsb2NhdGlvbl9pZD0iJChl
Y2hvICIkanNvbiIgfCBqcSAtciAnLkFsbG9jYXRpb25JZCAvLyBlbXB0eScpIgogIHB1YmxpY19p
cD0iJChlY2hvICIkanNvbiIgfCBqcSAtciAnLlB1YmxpY0lwIC8vIGVtcHR5JykiCiAgaWYgW1sg
LXogIiRhbGxvY2F0aW9uX2lkIiB8fCAteiAiJHB1YmxpY19pcCIgXV07IHRoZW4KICAgIGVyciAi
Q291bGQgbm90IHJlYWQgbmV3bHkgYWxsb2NhdGVkIEVJUCBkZXRhaWxzLiBBV1MgcmVzcG9uc2U6
IgogICAgZWNobyAiJGpzb24iIHwganEgLiAyPi9kZXYvbnVsbCB8fCBlY2hvICIkanNvbiIKICAg
IHJldHVybiAxCiAgZmkKICBhd3NfY2xpIGVjMiBjcmVhdGUtdGFncyAtLXJlc291cmNlcyAiJGFs
bG9jYXRpb25faWQiIC0tdGFncyBcCiAgICAiS2V5PU5hbWUsVmFsdWU9JG5hbWUiIFwKICAgICJL
ZXk9cmVmcmVzaGlwLFZhbHVlPW1hbmFnZWQiIFwKICAgICJLZXk9bWFuYWdlZC1ieSxWYWx1ZT1h
d3NyZWZyZXNoaXAiIFwKICAgID4vZGV2L251bGwgMj4mMSB8fCB3YXJuICJDb3VsZCBub3QgdGFn
ICRhbGxvY2F0aW9uX2lkLCBidXQgYWxsb2NhdGlvbiBzdWNjZWVkZWQuIiA+JjIKICBlY2hvICIk
YWxsb2NhdGlvbl9pZCAkcHVibGljX2lwIgp9Cgphc3NvY2lhdGVfZWlwX3RvX3RhcmdldCgpIHsK
ICBsb2NhbCBhbGxvY2F0aW9uX2lkPSIkMSIgYXR0ZW1wdCBvdXQgZXJyZmlsZQogIGVycmZpbGU9
IiQobWt0ZW1wKSIKICBmb3IgYXR0ZW1wdCBpbiAxIDIgMyA0IDUgNiA3IDg7IGRvCiAgICBvdXQ9
IiQoYXdzX2NsaSBlYzIgYXNzb2NpYXRlLWFkZHJlc3MgXAogICAgICAtLWFsbG9jYXRpb24taWQg
IiRhbGxvY2F0aW9uX2lkIiBcCiAgICAgIC0tbmV0d29yay1pbnRlcmZhY2UtaWQgIiRBV1NfRU5J
X0lEIiBcCiAgICAgIC0tcHJpdmF0ZS1pcC1hZGRyZXNzICIkQVdTX1BSSVZBVEVfSVAiIFwKICAg
ICAgLS1hbGxvdy1yZWFzc29jaWF0aW9uIFwKICAgICAgLS1xdWVyeSAnQXNzb2NpYXRpb25JZCcg
XAogICAgICAtLW91dHB1dCB0ZXh0IDI+IiRlcnJmaWxlIikiCiAgICBpZiBbWyAkPyAtZXEgMCAm
JiAtbiAiJG91dCIgJiYgIiRvdXQiICE9ICJOb25lIiBdXTsgdGhlbgogICAgICBybSAtZiAiJGVy
cmZpbGUiCiAgICAgIGVjaG8gIiRvdXQiCiAgICAgIHJldHVybiAwCiAgICBmaQogICAgc2xlZXAg
MgogIGRvbmUKICBlcnIgIkNvdWxkIG5vdCBhc3NvY2lhdGUgJGFsbG9jYXRpb25faWQgdG8gJEFX
U19FTklfSUQgLyAkQVdTX1BSSVZBVEVfSVA6IgogIGNhdCAiJGVycmZpbGUiID4mMiB8fCB0cnVl
CiAgcm0gLWYgIiRlcnJmaWxlIgogIHJldHVybiAxCn0KCmRpc2Fzc29jaWF0ZV9hZGRyZXNzKCkg
ewogIGxvY2FsIGFzc29jaWF0aW9uX2lkPSIkMSIKICBbWyAteiAiJGFzc29jaWF0aW9uX2lkIiB8
fCAiJGFzc29jaWF0aW9uX2lkIiA9PSAiTm9uZSIgXV0gJiYgcmV0dXJuIDAKICBpbmZvICJEaXNh
c3NvY2lhdGluZyBvbGQgRUlQIGFzc29jaWF0aW9uOiAkYXNzb2NpYXRpb25faWQiCiAgYXdzX2Ns
aSBlYzIgZGlzYXNzb2NpYXRlLWFkZHJlc3MgLS1hc3NvY2lhdGlvbi1pZCAiJGFzc29jaWF0aW9u
X2lkIiA+L2Rldi9udWxsIDI+JjEgfHwgd2FybiAiRGlzYXNzb2NpYXRlIGZhaWxlZCBvciB3YXMg
YWxyZWFkeSBkb25lOiAkYXNzb2NpYXRpb25faWQiCiAgc2xlZXAgMgp9CgpyZWxlYXNlX2VpcF9z
YWZlbHkoKSB7CiAgbG9jYWwgYWxsb2NhdGlvbl9pZD0iJDEiIGFzc29jIGF0dGVtcHQKICBbWyAt
eiAiJGFsbG9jYXRpb25faWQiIHx8ICIkYWxsb2NhdGlvbl9pZCIgPT0gIk5vbmUiIF1dICYmIHJl
dHVybiAwCiAgYXNzb2M9IiQoYXdzX2NsaSBlYzIgZGVzY3JpYmUtYWRkcmVzc2VzIC0tYWxsb2Nh
dGlvbi1pZHMgIiRhbGxvY2F0aW9uX2lkIiAtLXF1ZXJ5ICdBZGRyZXNzZXNbMF0uQXNzb2NpYXRp
b25JZCcgLS1vdXRwdXQgdGV4dCAyPi9kZXYvbnVsbCB8fCB0cnVlKSIKICBpZiBbWyAtbiAiJGFz
c29jIiAmJiAiJGFzc29jIiAhPSAiTm9uZSIgXV07IHRoZW4KICAgIGRpc2Fzc29jaWF0ZV9hZGRy
ZXNzICIkYXNzb2MiCiAgZmkKICBpbmZvICJSZWxlYXNpbmcgRWxhc3RpYyBJUCBhbGxvY2F0aW9u
OiAkYWxsb2NhdGlvbl9pZCIKICBmb3IgYXR0ZW1wdCBpbiAxIDIgMyA0IDU7IGRvCiAgICBpZiBh
d3NfY2xpIGVjMiByZWxlYXNlLWFkZHJlc3MgLS1hbGxvY2F0aW9uLWlkICIkYWxsb2NhdGlvbl9p
ZCIgPi9kZXYvbnVsbCAyPiYxOyB0aGVuCiAgICAgIGxvZyAiUmVsZWFzZWQgJGFsbG9jYXRpb25f
aWQuIgogICAgICByZXR1cm4gMAogICAgZmkKICAgIHNsZWVwIDIKICBkb25lCiAgd2FybiAiQ291
bGQgbm90IHJlbGVhc2UgJGFsbG9jYXRpb25faWQuIENoZWNrIGl0IG1hbnVhbGx5IHRvIGF2b2lk
IGlkbGUgRUlQIGNoYXJnZXMuIgp9CgplbnN1cmVfdGFyZ2V0X3JlYWR5KCkgewogIGxvYWRfY29u
ZmlnCiAgbWlzc2luZ19jb25maWcgQVdTX1JFR0lPTiBBV1NfRU5JX0lEIEFXU19UQVJHRVRfTU9E
RSBBV1NfUFJJVkFURV9JUCB8fCByZXR1cm4gMQoKICBpZiBbWyAiJHtBV1NfUFJJVkFURV9JUDot
fSIgPT0gIkFVVE8iIF1dOyB0aGVuCiAgICBpZiBbWyAiJHtBV1NfVEFSR0VUX01PREU6LX0iICE9
ICJzZWNvbmRhcnkiIF1dOyB0aGVuCiAgICAgIGVyciAiQVdTX1BSSVZBVEVfSVAgaXMgQVVUTyBi
dXQgdGFyZ2V0IG1vZGUgaXMgbm90IHNlY29uZGFyeS4gUnVuIGRpc2NvdmVyeSBhZ2Fpbi4iCiAg
ICAgIHJldHVybiAxCiAgICBmaQogICAgYXNzaWduX25ld19zZWNvbmRhcnlfcHJpdmF0ZV9pcCB8
fCByZXR1cm4gMQogIGZpCgogIGlmICEgcHJpdmF0ZV9pcF9leGlzdHNfb25fZW5pICIkQVdTX1BS
SVZBVEVfSVAiOyB0aGVuCiAgICBpZiBbWyAiJHtBV1NfVEFSR0VUX01PREU6LX0iID09ICJzZWNv
bmRhcnkiIF1dOyB0aGVuCiAgICAgIGluZm8gIkNvbmZpZ3VyZWQgc2Vjb25kYXJ5IHByaXZhdGUg
SVAgJEFXU19QUklWQVRFX0lQIGlzIG5vdCBvbiAkQVdTX0VOSV9JRC4gQXNzaWduaW5nIGl0IG5v
dy4iCiAgICAgIGF3c19jbGkgZWMyIGFzc2lnbi1wcml2YXRlLWlwLWFkZHJlc3NlcyAtLW5ldHdv
cmstaW50ZXJmYWNlLWlkICIkQVdTX0VOSV9JRCIgLS1wcml2YXRlLWlwLWFkZHJlc3NlcyAiJEFX
U19QUklWQVRFX0lQIiA+L2Rldi9udWxsIHx8IHJldHVybiAxCiAgICBlbHNlCiAgICAgIGVyciAi
Q29uZmlndXJlZCBwcml2YXRlIElQICRBV1NfUFJJVkFURV9JUCBpcyBub3QgYXNzaWduZWQgdG8g
JEFXU19FTklfSUQuIFJ1biBkaXNjb3ZlcnkgYWdhaW4uIgogICAgICByZXR1cm4gMQogICAgZmkK
ICBmaQoKICBpZiBbWyAiJHtBV1NfVEFSR0VUX01PREU6LX0iID09ICJzZWNvbmRhcnkiIF1dOyB0
aGVuCiAgICBpZiBwcml2YXRlX2lwX2lzX3ByaW1hcnkgIiRBV1NfUFJJVkFURV9JUCI7IHRoZW4K
ICAgICAgZXJyICIkQVdTX1BSSVZBVEVfSVAgaXMgcHJpbWFyeSwgYnV0IHRhcmdldCBtb2RlIGlz
IHNlY29uZGFyeS4gUmVmdXNpbmcuIFJ1biBkaXNjb3ZlcnkgYWdhaW4uIgogICAgICByZXR1cm4g
MQogICAgZmkKICAgIGVuc3VyZV9saW51eF9wcml2YXRlX2lwICIkQVdTX1BSSVZBVEVfSVAiIHx8
IHRydWUKICBmaQp9CgpjcmVhdGVfb3JfdmVyaWZ5X3RhcmdldCgpIHsKICBsb2FkX2NvbmZpZwog
IG1pc3NpbmdfY29uZmlnIEFXU19SRUdJT04gQVdTX0VOSV9JRCBBV1NfVEFSR0VUX01PREUgQVdT
X1BSSVZBVEVfSVAgfHwgcmV0dXJuIDEKICBhd3NfY2xpIHN0cyBnZXQtY2FsbGVyLWlkZW50aXR5
ID4vZGV2L251bGwgMj4mMSB8fCB7IGVyciAiQVdTIENMSSBpcyBub3QgYXV0aGVudGljYXRlZC4g
UnVuIEFXUyBhdXRoL2Rpc2NvdmVyeSBmaXJzdC4iOyByZXR1cm4gMTsgfQogIGVuc3VyZV90YXJn
ZXRfcmVhZHkgfHwgcmV0dXJuIDEKCiAgbG9jYWwgY3VycmVudF9qc29uIGFsbG9jYXRpb25faWQg
YXNzb2NpYXRpb25faWQgcHVibGljX2lwIG5ld19pbmZvIG5ld19hbGxvY2F0aW9uIG5ld19wdWJs
aWMgbmV3X2Fzc29jCiAgY3VycmVudF9qc29uPSIkKGdldF90YXJnZXRfYWRkcmVzc19qc29uKSIK
ICBhbGxvY2F0aW9uX2lkPSIkKGVjaG8gIiRjdXJyZW50X2pzb24iIHwganEgLXIgJy5BbGxvY2F0
aW9uSWQgLy8gZW1wdHknIDI+L2Rldi9udWxsIHx8IHRydWUpIgogIGFzc29jaWF0aW9uX2lkPSIk
KGVjaG8gIiRjdXJyZW50X2pzb24iIHwganEgLXIgJy5Bc3NvY2lhdGlvbklkIC8vIGVtcHR5JyAy
Pi9kZXYvbnVsbCB8fCB0cnVlKSIKICBwdWJsaWNfaXA9IiQoZWNobyAiJGN1cnJlbnRfanNvbiIg
fCBqcSAtciAnLlB1YmxpY0lwIC8vIGVtcHR5JyAyPi9kZXYvbnVsbCB8fCB0cnVlKSIKCiAgaWYg
W1sgLW4gIiRhbGxvY2F0aW9uX2lkIiAmJiAtbiAiJGFzc29jaWF0aW9uX2lkIiAmJiAtbiAiJHB1
YmxpY19pcCIgXV07IHRoZW4KICAgIGxvZyAiVGFyZ2V0IGFscmVhZHkgaGFzIEVsYXN0aWMgSVA6
ICRwdWJsaWNfaXAgKCRhbGxvY2F0aW9uX2lkKSIKICBlbHNlCiAgICB3YXJuICJUYXJnZXQgaGFz
IG5vIEVsYXN0aWMgSVAuIENyZWF0aW5nIGFuZCBhdHRhY2hpbmcgb25lIG5vdy4iCiAgICBuZXdf
aW5mbz0iJChhbGxvY2F0ZV9tYW5hZ2VkX2VpcCkiIHx8IHJldHVybiAxCiAgICBuZXdfYWxsb2Nh
dGlvbj0iJChlY2hvICIkbmV3X2luZm8iIHwgYXdrICd7cHJpbnQgJDF9JykiCiAgICBuZXdfcHVi
bGljPSIkKGVjaG8gIiRuZXdfaW5mbyIgfCBhd2sgJ3twcmludCAkMn0nKSIKICAgIG5ld19hc3Nv
Yz0iJChhc3NvY2lhdGVfZWlwX3RvX3RhcmdldCAiJG5ld19hbGxvY2F0aW9uIikiIHx8IHsgcmVs
ZWFzZV9laXBfc2FmZWx5ICIkbmV3X2FsbG9jYXRpb24iOyByZXR1cm4gMTsgfQogICAgYWxsb2Nh
dGlvbl9pZD0iJG5ld19hbGxvY2F0aW9uIgogICAgYXNzb2NpYXRpb25faWQ9IiRuZXdfYXNzb2Mi
CiAgICBwdWJsaWNfaXA9IiRuZXdfcHVibGljIgogICAgbG9nICJFbGFzdGljIElQIGF0dGFjaGVk
OiAkcHVibGljX2lwICgkYWxsb2NhdGlvbl9pZCAvICRhc3NvY2lhdGlvbl9pZCkiCiAgZmkKCiAg
ZWNobwogIGVjaG8gIiR7Qk9MRH1BV1MgdGFyZ2V0IHJlYWR5JHtSRVNFVH0iCiAgZWNobyAiICBN
b2RlOiAgICAgICAgICAgICAke0FXU19UQVJHRVRfTU9ERTotfSIKICBlY2hvICIgIFJlZ2lvbjog
ICAgICAgICAgICR7QVdTX1JFR0lPTjotfSIKICBlY2hvICIgIEluc3RhbmNlOiAgICAgICAgICR7
QVdTX0lOU1RBTkNFX0lEOi19ICR7QVdTX0lOU1RBTkNFX05BTUU6LX0iCiAgZWNobyAiICBFTkk6
ICAgICAgICAgICAgICAke0FXU19FTklfSUQ6LX0iCiAgZWNobyAiICBQcml2YXRlIElQOiAgICAg
ICAke0FXU19QUklWQVRFX0lQOi19IgogIGVjaG8gIiAgRWxhc3RpYyBJUDogICAgICAgJHtwdWJs
aWNfaXA6LW5vdCBmb3VuZH0iCiAgZWNobyAiICBBbGxvY2F0aW9uIElEOiAgICAke2FsbG9jYXRp
b25faWQ6LW5vdCBmb3VuZH0iCiAgZWNobyAiICBBc3NvY2lhdGlvbiBJRDogICAke2Fzc29jaWF0
aW9uX2lkOi1ub3QgZm91bmR9IgoKICBpZiBbWyAtbiAiJHtDRl9SRUNPUkRfSUQ6LX0iICYmIC1u
ICIke0NGX1pPTkVfSUQ6LX0iICYmIC1uICIke0NGX0FQSV9UT0tFTjotfSIgJiYgLW4gIiR7U1VC
RE9NQUlOOi19IiAmJiAtbiAiJHB1YmxpY19pcCIgXV07IHRoZW4KICAgIGlmIGFza195ZXNfbm8g
IlVwZGF0ZSBDbG91ZGZsYXJlICRTVUJET01BSU4gdG8gY3VycmVudCBFbGFzdGljIElQICRwdWJs
aWNfaXAgbm93IiAieSI7IHRoZW4KICAgICAgY2xvdWRmbGFyZV91cGRhdGVfcmVjb3JkICIkcHVi
bGljX2lwIiB8fCByZXR1cm4gMQogICAgZmkKICBmaQp9CgpjZl9yZXF1ZXN0KCkgewogIGxvY2Fs
IG1ldGhvZD0iJDEiIGVuZHBvaW50PSIkMiIgZGF0YT0iJHszOi19IgogIGlmIFtbIC1uICIkZGF0
YSIgXV07IHRoZW4KICAgIGN1cmwgLXNTIC1YICIkbWV0aG9kIiAiaHR0cHM6Ly9hcGkuY2xvdWRm
bGFyZS5jb20vY2xpZW50L3Y0JGVuZHBvaW50IiBcCiAgICAgIC1IICJBdXRob3JpemF0aW9uOiBC
ZWFyZXIgJENGX0FQSV9UT0tFTiIgXAogICAgICAtSCAiQ29udGVudC1UeXBlOiBhcHBsaWNhdGlv
bi9qc29uIiBcCiAgICAgIC0tZGF0YSAiJGRhdGEiCiAgZWxzZQogICAgY3VybCAtc1MgLVggIiRt
ZXRob2QiICJodHRwczovL2FwaS5jbG91ZGZsYXJlLmNvbS9jbGllbnQvdjQkZW5kcG9pbnQiIFwK
ICAgICAgLUggIkF1dGhvcml6YXRpb246IEJlYXJlciAkQ0ZfQVBJX1RPS0VOIiBcCiAgICAgIC1I
ICJDb250ZW50LVR5cGU6IGFwcGxpY2F0aW9uL2pzb24iCiAgZmkKfQoKY2xvdWRmbGFyZV91cGRh
dGVfcmVjb3JkKCkgewogIGxvY2FsIG5ld19pcD0iJDEiIHJlc3BvbnNlIHN1Y2Nlc3MgZGF0YSB0
dGwgcHJveGllZAogIGxvYWRfY29uZmlnCiAgbWlzc2luZ19jb25maWcgQ0ZfQVBJX1RPS0VOIENG
X1pPTkVfSUQgQ0ZfUkVDT1JEX0lEIFNVQkRPTUFJTiB8fCByZXR1cm4gMQogIHR0bD0iJHtDRl9U
VEw6LTYwfSIKICBwcm94aWVkPSIke0NGX1BST1hJRUQ6LWZhbHNlfSIKICBkYXRhPSIkKGpxIC1u
IFwKICAgIC0tYXJnIHR5cGUgIkEiIFwKICAgIC0tYXJnIG5hbWUgIiRTVUJET01BSU4iIFwKICAg
IC0tYXJnIGNvbnRlbnQgIiRuZXdfaXAiIFwKICAgIC0tYXJnanNvbiB0dGwgIiR0dGwiIFwKICAg
IC0tYXJnanNvbiBwcm94aWVkICIkcHJveGllZCIgXAogICAgJ3t0eXBlOiR0eXBlLG5hbWU6JG5h
bWUsY29udGVudDokY29udGVudCx0dGw6JHR0bCxwcm94aWVkOiRwcm94aWVkfScpIgoKICByZXNw
b25zZT0iJChjZl9yZXF1ZXN0IFBBVENIICIvem9uZXMvJENGX1pPTkVfSUQvZG5zX3JlY29yZHMv
JENGX1JFQ09SRF9JRCIgIiRkYXRhIikiCiAgc3VjY2Vzcz0iJChlY2hvICIkcmVzcG9uc2UiIHwg
anEgLXIgJy5zdWNjZXNzIC8vIGZhbHNlJyAyPi9kZXYvbnVsbCkiCiAgaWYgW1sgIiRzdWNjZXNz
IiAhPSAidHJ1ZSIgXV07IHRoZW4KICAgIGVyciAiQ2xvdWRmbGFyZSB1cGRhdGUgZmFpbGVkOiIK
ICAgIGVjaG8gIiRyZXNwb25zZSIgfCBqcSAuIDI+L2Rldi9udWxsIHx8IGVjaG8gIiRyZXNwb25z
ZSIKICAgIHJldHVybiAxCiAgZmkKICBsb2cgIkNsb3VkZmxhcmUgdXBkYXRlZDogJFNVQkRPTUFJ
TiAtPiAkbmV3X2lwIgp9CgpjbG91ZGZsYXJlX3NldHVwKCkgewogIGxvYWRfY29uZmlnCiAgbG9j
YWwgdG9rZW4gZG9tYWluIHN1YmRvbWFpbiB6b25lX2pzb24gem9uZV9pZCByZWNvcmRfanNvbiBy
ZWNvcmRfaWQgcmVjb3JkX2NvdW50IGN1cnJlbnRfaXAgZGF0YSByZXNwb25zZSB0dGwKCiAgZWNo
bwogIGVjaG8gIiR7Qk9MRH1DbG91ZGZsYXJlIHNldHVwJHtSRVNFVH0iCiAgZWNobyAiVG9rZW4g
cGVybWlzc2lvbiBuZWVkZWQ6IFpvbmU6RE5TOkVkaXQgYW5kIFpvbmU6Wm9uZTpSZWFkIGZvciB5
b3VyIGRvbWFpbi4iCgogIGlmIFtbIC1uICIke0NGX0FQSV9UT0tFTjotfSIgXV07IHRoZW4KICAg
IGlmIGFza195ZXNfbm8gIktlZXAgZXhpc3RpbmcgQ2xvdWRmbGFyZSB0b2tlbiAkKG1hc2sgIiRD
Rl9BUElfVE9LRU4iKSIgInkiOyB0aGVuCiAgICAgIHRva2VuPSIkQ0ZfQVBJX1RPS0VOIgogICAg
ZWxzZQogICAgICB0b2tlbj0iJChhc2tfc2VjcmV0ICJQYXN0ZSBDbG91ZGZsYXJlIEFQSSB0b2tl
biIpIgogICAgZmkKICBlbHNlCiAgICB0b2tlbj0iJChhc2tfc2VjcmV0ICJQYXN0ZSBDbG91ZGZs
YXJlIEFQSSB0b2tlbiIpIgogIGZpCiAgW1sgLXogIiR0b2tlbiIgXV0gJiYgeyBlcnIgIkNsb3Vk
ZmxhcmUgdG9rZW4gY2Fubm90IGJlIGVtcHR5LiI7IHJldHVybiAxOyB9CiAgc2V0X2NvbmYgQ0Zf
QVBJX1RPS0VOICIkdG9rZW4iCiAgQ0ZfQVBJX1RPS0VOPSIkdG9rZW4iCgogIGRvbWFpbj0iJChh
c2sgIlJvb3QgZG9tYWluIC8gem9uZSBuYW1lIiAiJHtET01BSU46LWV4YW1wbGUuY29tfSIpIgog
IFtbICIkZG9tYWluIiA9PSAiZXhhbXBsZS5jb20iIHx8IC16ICIkZG9tYWluIiBdXSAmJiB7IGVy
ciAiUGxlYXNlIGVudGVyIHlvdXIgcmVhbCByb290IGRvbWFpbiwgbGlrZSB5b3VyZG9tYWluLmNv
bSI7IHJldHVybiAxOyB9CiAgc2V0X2NvbmYgRE9NQUlOICIkZG9tYWluIgogIERPTUFJTj0iJGRv
bWFpbiIKCiAgem9uZV9qc29uPSIkKGNmX3JlcXVlc3QgR0VUICIvem9uZXM/bmFtZT0kRE9NQUlO
IikiCiAgem9uZV9pZD0iJChlY2hvICIkem9uZV9qc29uIiB8IGpxIC1yICcucmVzdWx0WzBdLmlk
IC8vIGVtcHR5JyAyPi9kZXYvbnVsbCkiCiAgaWYgW1sgLXogIiR6b25lX2lkIiBdXTsgdGhlbgog
ICAgZXJyICJDb3VsZCBub3QgZmluZCBDbG91ZGZsYXJlIHpvbmUgZm9yICRET01BSU4uIEFQSSBy
ZXNwb25zZToiCiAgICBlY2hvICIkem9uZV9qc29uIiB8IGpxIC4gMj4vZGV2L251bGwgfHwgZWNo
byAiJHpvbmVfanNvbiIKICAgIHJldHVybiAxCiAgZmkKICBzZXRfY29uZiBDRl9aT05FX0lEICIk
em9uZV9pZCIKICBDRl9aT05FX0lEPSIkem9uZV9pZCIKCiAgc3ViZG9tYWluPSIkKGFzayAiRnVs
bCBzdWJkb21haW4gZm9yIFZMRVNTL3NlcnZpY2UiICIke1NVQkRPTUFJTjotdmxlc3MuJERPTUFJ
Tn0iKSIKICBbWyAteiAiJHN1YmRvbWFpbiIgXV0gJiYgeyBlcnIgIlN1YmRvbWFpbiBjYW5ub3Qg
YmUgZW1wdHkuIjsgcmV0dXJuIDE7IH0KICBzZXRfY29uZiBTVUJET01BSU4gIiRzdWJkb21haW4i
CiAgU1VCRE9NQUlOPSIkc3ViZG9tYWluIgoKICB0dGw9IiQoYXNrICJDbG91ZGZsYXJlIFRUTCBz
ZWNvbmRzOyB1c2UgNjAgZm9yIGZhc3QgRE5TLW9ubHkgcm90YXRpb24iICIke0NGX1RUTDotNjB9
IikiCiAgW1sgIiR0dGwiID1+IF5bMC05XSskIF1dIHx8IHR0bD0iNjAiCiAgc2V0X2NvbmYgQ0Zf
VFRMICIkdHRsIgogIENGX1RUTD0iJHR0bCIKCiAgc2V0X2NvbmYgQ0ZfUFJPWElFRCAiZmFsc2Ui
CiAgQ0ZfUFJPWElFRD0iZmFsc2UiCgogIHJlY29yZF9qc29uPSIkKGNmX3JlcXVlc3QgR0VUICIv
em9uZXMvJENGX1pPTkVfSUQvZG5zX3JlY29yZHM/dHlwZT1BJm5hbWU9JFNVQkRPTUFJTiIpIgog
IHJlY29yZF9jb3VudD0iJChlY2hvICIkcmVjb3JkX2pzb24iIHwganEgJy5yZXN1bHQgfCBsZW5n
dGgnIDI+L2Rldi9udWxsIHx8IGVjaG8gMCkiCgogIGlmIFtbICIkcmVjb3JkX2NvdW50IiAtZ3Qg
MCBdXTsgdGhlbgogICAgcmVjb3JkX2lkPSIkKGVjaG8gIiRyZWNvcmRfanNvbiIgfCBqcSAtciAn
LnJlc3VsdFswXS5pZCcpIgogICAgc2V0X2NvbmYgQ0ZfUkVDT1JEX0lEICIkcmVjb3JkX2lkIgog
ICAgbG9nICJGb3VuZCBleGlzdGluZyBETlMtb25seS9DbG91ZGZsYXJlIEEgcmVjb3JkIGZvciAk
U1VCRE9NQUlOLiIKICBlbHNlCiAgICB3YXJuICJObyBBIHJlY29yZCBmb3VuZCBmb3IgJFNVQkRP
TUFJTi4iCiAgICBjdXJyZW50X2lwPSIkKGdldF9jdXJyZW50X3RhcmdldF9wdWJsaWNfaXAgMj4v
ZGV2L251bGwgfHwgdHJ1ZSkiCiAgICBjdXJyZW50X2lwPSIkKGFzayAiSW5pdGlhbCBJUCBmb3Ig
bmV3IEEgcmVjb3JkIiAiJHtjdXJyZW50X2lwOi19IikiCiAgICBbWyAteiAiJGN1cnJlbnRfaXAi
IF1dICYmIHsgZXJyICJJbml0aWFsIElQIGNhbm5vdCBiZSBlbXB0eS4iOyByZXR1cm4gMTsgfQoK
ICAgIGlmIGFza195ZXNfbm8gIkNyZWF0ZSBETlMtb25seSBBIHJlY29yZCAkU1VCRE9NQUlOIC0+
ICRjdXJyZW50X2lwIiAieSI7IHRoZW4KICAgICAgZGF0YT0iJChqcSAtbiBcCiAgICAgICAgLS1h
cmcgdHlwZSAiQSIgXAogICAgICAgIC0tYXJnIG5hbWUgIiRTVUJET01BSU4iIFwKICAgICAgICAt
LWFyZyBjb250ZW50ICIkY3VycmVudF9pcCIgXAogICAgICAgIC0tYXJnanNvbiB0dGwgIiR0dGwi
IFwKICAgICAgICAtLWFyZ2pzb24gcHJveGllZCBmYWxzZSBcCiAgICAgICAgJ3t0eXBlOiR0eXBl
LG5hbWU6JG5hbWUsY29udGVudDokY29udGVudCx0dGw6JHR0bCxwcm94aWVkOiRwcm94aWVkfScp
IgogICAgICByZXNwb25zZT0iJChjZl9yZXF1ZXN0IFBPU1QgIi96b25lcy8kQ0ZfWk9ORV9JRC9k
bnNfcmVjb3JkcyIgIiRkYXRhIikiCiAgICAgIGlmIFtbICIkKGVjaG8gIiRyZXNwb25zZSIgfCBq
cSAtciAnLnN1Y2Nlc3MgLy8gZmFsc2UnKSIgIT0gInRydWUiIF1dOyB0aGVuCiAgICAgICAgZXJy
ICJDb3VsZCBub3QgY3JlYXRlIEROUyByZWNvcmQ6IgogICAgICAgIGVjaG8gIiRyZXNwb25zZSIg
fCBqcSAuIDI+L2Rldi9udWxsIHx8IGVjaG8gIiRyZXNwb25zZSIKICAgICAgICByZXR1cm4gMQog
ICAgICBmaQogICAgICByZWNvcmRfaWQ9IiQoZWNobyAiJHJlc3BvbnNlIiB8IGpxIC1yICcucmVz
dWx0LmlkJykiCiAgICAgIHNldF9jb25mIENGX1JFQ09SRF9JRCAiJHJlY29yZF9pZCIKICAgICAg
bG9nICJDcmVhdGVkIEEgcmVjb3JkLiIKICAgIGVsc2UKICAgICAgZXJyICJDbG91ZGZsYXJlIHNl
dHVwIGNhbmNlbGxlZC4iCiAgICAgIHJldHVybiAxCiAgICBmaQogIGZpCgogIGxvZyAiQ2xvdWRm
bGFyZSBjb25maWcgc2F2ZWQuIgp9CgpyZWZyZXNoX2lwKCkgewogIFFVSUVUPSIke1FVSUVUOi0w
fSIKICBsb2FkX2NvbmZpZwogIG1pc3NpbmdfY29uZmlnIEFXU19SRUdJT04gQVdTX0VOSV9JRCBB
V1NfVEFSR0VUX01PREUgQVdTX1BSSVZBVEVfSVAgQ0ZfQVBJX1RPS0VOIENGX1pPTkVfSUQgQ0Zf
UkVDT1JEX0lEIFNVQkRPTUFJTiB8fCByZXR1cm4gMQoKICBpZiAhIGF3c19jbGkgc3RzIGdldC1j
YWxsZXItaWRlbnRpdHkgPi9kZXYvbnVsbCAyPiYxOyB0aGVuCiAgICBlcnIgIkFXUyBDTEkgaXMg
bm90IGF1dGhlbnRpY2F0ZWQgZm9yIHJvb3Qvc3lzdGVtZC4gUnVuIHNldHVwIGFuZCBjaG9vc2Ug
QVdTIGF1dGgvZGlzY292ZXJ5LiIKICAgIHJldHVybiAxCiAgZmkKICBlbnN1cmVfdGFyZ2V0X3Jl
YWR5IHx8IHJldHVybiAxCgogIGxvY2FsIG9sZF9qc29uIG9sZF9hbGxvY2F0aW9uIG9sZF9hc3Nv
Y2lhdGlvbiBvbGRfcHVibGljIG9sZF9tYW5hZ2VkIG5ld19pbmZvIG5ld19hbGxvY2F0aW9uIG5l
d19wdWJsaWMgbmV3X2Fzc29jaWF0aW9uIGNmX29rIHNob3VsZF9yZWxlYXNlCiAgb2xkX2pzb249
IiQoZ2V0X3RhcmdldF9hZGRyZXNzX2pzb24pIgogIG9sZF9hbGxvY2F0aW9uPSIkKGVjaG8gIiRv
bGRfanNvbiIgfCBqcSAtciAnLkFsbG9jYXRpb25JZCAvLyBlbXB0eScgMj4vZGV2L251bGwgfHwg
dHJ1ZSkiCiAgb2xkX2Fzc29jaWF0aW9uPSIkKGVjaG8gIiRvbGRfanNvbiIgfCBqcSAtciAnLkFz
c29jaWF0aW9uSWQgLy8gZW1wdHknIDI+L2Rldi9udWxsIHx8IHRydWUpIgogIG9sZF9wdWJsaWM9
IiQoZWNobyAiJG9sZF9qc29uIiB8IGpxIC1yICcuUHVibGljSXAgLy8gZW1wdHknIDI+L2Rldi9u
dWxsIHx8IHRydWUpIgogIG9sZF9tYW5hZ2VkPTAKICBhbGxvY2F0aW9uX2lzX21hbmFnZWQgIiRv
bGRfYWxsb2NhdGlvbiIgJiYgb2xkX21hbmFnZWQ9MQoKICBuZXdfaW5mbz0iJChhbGxvY2F0ZV9t
YW5hZ2VkX2VpcCkiIHx8IHJldHVybiAxCiAgbmV3X2FsbG9jYXRpb249IiQoZWNobyAiJG5ld19p
bmZvIiB8IGF3ayAne3ByaW50ICQxfScpIgogIG5ld19wdWJsaWM9IiQoZWNobyAiJG5ld19pbmZv
IiB8IGF3ayAne3ByaW50ICQyfScpIgogIGxvZyAiTmV3IEVsYXN0aWMgSVA6ICRuZXdfcHVibGlj
ICgkbmV3X2FsbG9jYXRpb24pIgoKICBpZiBbWyAtbiAiJG9sZF9hc3NvY2lhdGlvbiIgJiYgIiRv
bGRfYXNzb2NpYXRpb24iICE9ICJOb25lIiBdXTsgdGhlbgogICAgZGlzYXNzb2NpYXRlX2FkZHJl
c3MgIiRvbGRfYXNzb2NpYXRpb24iCiAgZmkKCiAgaW5mbyAiQXNzb2NpYXRpbmcgbmV3IEVsYXN0
aWMgSVAgdG8gJEFXU19FTklfSUQgLyAkQVdTX1BSSVZBVEVfSVAuLi4iCiAgbmV3X2Fzc29jaWF0
aW9uPSIkKGFzc29jaWF0ZV9laXBfdG9fdGFyZ2V0ICIkbmV3X2FsbG9jYXRpb24iKSIKICBpZiBb
WyAteiAiJG5ld19hc3NvY2lhdGlvbiIgXV07IHRoZW4KICAgIHdhcm4gIlJvbGxpbmcgYmFjayBi
ZWNhdXNlIG5ldyBFSVAgYXNzb2NpYXRpb24gZmFpbGVkLiIKICAgIGlmIFtbIC1uICIkb2xkX2Fs
bG9jYXRpb24iICYmICIkb2xkX2FsbG9jYXRpb24iICE9ICJOb25lIiBdXTsgdGhlbgogICAgICBh
c3NvY2lhdGVfZWlwX3RvX3RhcmdldCAiJG9sZF9hbGxvY2F0aW9uIiA+L2Rldi9udWxsIHx8IHRy
dWUKICAgIGZpCiAgICByZWxlYXNlX2VpcF9zYWZlbHkgIiRuZXdfYWxsb2NhdGlvbiIKICAgIHJl
dHVybiAxCiAgZmkKICBsb2cgIk5ldyBFSVAgYXNzb2NpYXRlZDogJG5ld19hc3NvY2lhdGlvbiIK
CiAgaW5mbyAiVXBkYXRpbmcgQ2xvdWRmbGFyZTogJFNVQkRPTUFJTiAtPiAkbmV3X3B1YmxpYyIK
ICBpZiBjbG91ZGZsYXJlX3VwZGF0ZV9yZWNvcmQgIiRuZXdfcHVibGljIjsgdGhlbgogICAgY2Zf
b2s9MQogIGVsc2UKICAgIGNmX29rPTAKICBmaQoKICBpZiBbWyAiJGNmX29rIiAhPSAiMSIgXV07
IHRoZW4KICAgIHdhcm4gIlJvbGxpbmcgYmFjayBBV1MgYmVjYXVzZSBDbG91ZGZsYXJlIGZhaWxl
ZC4iCiAgICBkaXNhc3NvY2lhdGVfYWRkcmVzcyAiJG5ld19hc3NvY2lhdGlvbiIKICAgIGlmIFtb
IC1uICIkb2xkX2FsbG9jYXRpb24iICYmICIkb2xkX2FsbG9jYXRpb24iICE9ICJOb25lIiBdXTsg
dGhlbgogICAgICBhc3NvY2lhdGVfZWlwX3RvX3RhcmdldCAiJG9sZF9hbGxvY2F0aW9uIiA+L2Rl
di9udWxsIHx8IHRydWUKICAgIGZpCiAgICByZWxlYXNlX2VpcF9zYWZlbHkgIiRuZXdfYWxsb2Nh
dGlvbiIKICAgIHJldHVybiAxCiAgZmkKCiAgaWYgW1sgLW4gIiRvbGRfYWxsb2NhdGlvbiIgJiYg
IiRvbGRfYWxsb2NhdGlvbiIgIT0gIk5vbmUiICYmICIkb2xkX2FsbG9jYXRpb24iICE9ICIkbmV3
X2FsbG9jYXRpb24iIF1dOyB0aGVuCiAgICBzaG91bGRfcmVsZWFzZT0wCiAgICBpZiBbWyAiJG9s
ZF9tYW5hZ2VkIiA9PSAiMSIgJiYgIiR7UkVMRUFTRV9PTERfTUFOQUdFRDotdHJ1ZX0iID09ICJ0
cnVlIiBdXTsgdGhlbgogICAgICBzaG91bGRfcmVsZWFzZT0xCiAgICBlbGlmIFtbICIkb2xkX21h
bmFnZWQiICE9ICIxIiAmJiAiJHtSRUxFQVNFX09MRF9VTk1BTkFHRUQ6LWZhbHNlfSIgPT0gInRy
dWUiIF1dOyB0aGVuCiAgICAgIHNob3VsZF9yZWxlYXNlPTEKICAgIGZpCgogICAgaWYgW1sgIiRz
aG91bGRfcmVsZWFzZSIgPT0gIjEiIF1dOyB0aGVuCiAgICAgIHJlbGVhc2VfZWlwX3NhZmVseSAi
JG9sZF9hbGxvY2F0aW9uIgogICAgZWxzZQogICAgICB3YXJuICJPbGQgRUlQICRvbGRfcHVibGlj
ICgkb2xkX2FsbG9jYXRpb24pIHdhcyBub3QgcmVsZWFzZWQgYmVjYXVzZSBpdCB3YXMgbm90IGNy
ZWF0ZWQgYnkgdGhpcyB0b29sLiBJdCBtYXkgbm93IGJlIGlkbGUgYW5kIGJpbGxhYmxlLiIKICAg
IGZpCiAgZmkKCiAgbG9nICJEb25lOiAkU1VCRE9NQUlOIG5vdyBwb2ludHMgdG8gJG5ld19wdWJs
aWMiCn0KCm5vcm1hbGl6ZV9pbnRlcnZhbCgpIHsKICBsb2NhbCB4PSIkMSIgbgogIHg9IiQoZWNo
byAiJHgiIHwgdHIgJ1s6dXBwZXI6XScgJ1s6bG93ZXI6XScgfCB0ciAtZCAnICcpIgogIGNhc2Ug
IiR4IiBpbgogICAgKm1pbnV0ZXMpIG49IiR7eCVtaW51dGVzfSI7IGVjaG8gIiR7bn1taW4iIDs7
CiAgICAqbWludXRlKSAgbj0iJHt4JW1pbnV0ZX0iOyAgZWNobyAiJHtufW1pbiIgOzsKICAgICpt
aW5zKSAgICBuPSIke3glbWluc30iOyAgICBlY2hvICIke259bWluIiA7OwogICAgKm1pbikgICAg
IG49IiR7eCVtaW59IjsgICAgIGVjaG8gIiR7bn1taW4iIDs7CiAgICAqbSkgICAgICAgbj0iJHt4
JW19IjsgICAgICAgZWNobyAiJHtufW1pbiIgOzsKICAgICpob3VycykgICBuPSIke3glaG91cnN9
IjsgICBlY2hvICIke259aCIgOzsKICAgICpob3VyKSAgICBuPSIke3glaG91cn0iOyAgICBlY2hv
ICIke259aCIgOzsKICAgICpocnMpICAgICBuPSIke3glaHJzfSI7ICAgICBlY2hvICIke259aCIg
OzsKICAgICpocikgICAgICBuPSIke3glaHJ9IjsgICAgICBlY2hvICIke259aCIgOzsKICAgICpo
KSAgICAgICBuPSIke3glaH0iOyAgICAgICBlY2hvICIke259aCIgOzsKICAgICpzZWNvbmRzKSBu
PSIke3glc2Vjb25kc30iOyBlY2hvICIke259cyIgOzsKICAgICpzZWNvbmQpICBuPSIke3glc2Vj
b25kfSI7ICBlY2hvICIke259cyIgOzsKICAgICpzZWMpICAgICBuPSIke3glc2VjfSI7ICAgICBl
Y2hvICIke259cyIgOzsKICAgICpzKSAgICAgICBuPSIke3glc30iOyAgICAgICBlY2hvICIke259
cyIgOzsKICAgICopCiAgICAgIGlmIFtbICIkeCIgPX4gXlswLTldKyQgXV07IHRoZW4gZWNobyAi
JHt4fW1pbiI7IGVsc2UgZWNobyAiIjsgZmkKICAgICAgOzsKICBlc2FjCn0KCnNldHVwX3RpbWVy
KCkgewogIGluc3RhbGxfc2VsZl9hbmRfd3JhcHBlciB8fCByZXR1cm4gMQogIGxvY2FsIHJhdyBp
bnRlcnZhbAogIHJhdz0iJChhc2sgIlJlZnJlc2ggaW50ZXJ2YWwsIGV4YW1wbGVzOiAzMG0sIDFo
LCA5MG0sIDZoIiAiMWgiKSIKICBpbnRlcnZhbD0iJChub3JtYWxpemVfaW50ZXJ2YWwgIiRyYXci
KSIKICBpZiBbWyAteiAiJGludGVydmFsIiB8fCAhICIkaW50ZXJ2YWwiID1+IF5bMC05XSsoc3xt
aW58aCkkIF1dOyB0aGVuCiAgICBlcnIgIkludmFsaWQgaW50ZXJ2YWwuIFVzZSBleGFtcGxlcyBs
aWtlIDMwbSwgMWgsIDkwbS4iCiAgICByZXR1cm4gMQogIGZpCgogIGNhdCA+ICIvZXRjL3N5c3Rl
bWQvc3lzdGVtLyRTRVJWSUNFX05BTUUiIDw8RU9GMgpbVW5pdF0KRGVzY3JpcHRpb249UmVmcmVz
aCBBV1MgRWxhc3RpYyBJUCBhbmQgQ2xvdWRmbGFyZSBETlMKV2FudHM9bmV0d29yay1vbmxpbmUu
dGFyZ2V0CkFmdGVyPW5ldHdvcmstb25saW5lLnRhcmdldAoKW1NlcnZpY2VdClR5cGU9b25lc2hv
dApFeGVjU3RhcnQ9JE1BTkFHRVIgLS1yZWZyZXNoIC0tcXVpZXQKRU9GMgoKICBjYXQgPiAiL2V0
Yy9zeXN0ZW1kL3N5c3RlbS8kVElNRVJfTkFNRSIgPDxFT0YyCltVbml0XQpEZXNjcmlwdGlvbj1S
dW4gYXdzcmVmcmVzaGlwIGF1dG9tYXRpY2FsbHkKCltUaW1lcl0KT25Cb290U2VjPTJtaW4KT25V
bml0QWN0aXZlU2VjPSRpbnRlcnZhbApBY2N1cmFjeVNlYz0zMHMKUGVyc2lzdGVudD10cnVlClVu
aXQ9JFNFUlZJQ0VfTkFNRQoKW0luc3RhbGxdCldhbnRlZEJ5PXRpbWVycy50YXJnZXQKRU9GMgoK
ICBzeXN0ZW1jdGwgZGFlbW9uLXJlbG9hZAogIHN5c3RlbWN0bCBlbmFibGUgLS1ub3cgIiRUSU1F
Ul9OQU1FIgogIGxvZyAiQXV0byByZWZyZXNoIGVuYWJsZWQgZXZlcnkgJGludGVydmFsLiIKICBz
eXN0ZW1jdGwgbGlzdC10aW1lcnMgIiRUSU1FUl9OQU1FIiAtLW5vLXBhZ2VyIHx8IHRydWUKfQoK
ZGlzYWJsZV90aW1lcigpIHsKICBzeXN0ZW1jdGwgZGlzYWJsZSAtLW5vdyAiJFRJTUVSX05BTUUi
ID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgcm0gLWYgIi9ldGMvc3lzdGVtZC9zeXN0ZW0vJFRJ
TUVSX05BTUUiICIvZXRjL3N5c3RlbWQvc3lzdGVtLyRTRVJWSUNFX05BTUUiCiAgc3lzdGVtY3Rs
IGRhZW1vbi1yZWxvYWQKICBsb2cgIkF1dG8gcmVmcmVzaCBkaXNhYmxlZC4iCn0KCnNob3dfY29u
ZmlnX3Nob3J0KCkgewogIGxvYWRfY29uZmlnCiAgZWNobyAiJHtCT0xEfVNhdmVkIGNvbmZpZyR7
UkVTRVR9IgogIGVjaG8gIiAgQVdTIHByb2ZpbGU6ICAgICAgICR7QVdTX1BST0ZJTEU6LWRlZmF1
bHR9IgogIGVjaG8gIiAgQVdTIHJlZ2lvbjogICAgICAgICR7QVdTX1JFR0lPTjotfSIKICBlY2hv
ICIgIEluc3RhbmNlOiAgICAgICAgICAke0FXU19JTlNUQU5DRV9JRDotfSAke0FXU19JTlNUQU5D
RV9OQU1FOi19IgogIGVjaG8gIiAgVlBDL1N1Ym5ldDogICAgICAgICR7QVdTX1ZQQ19JRDotfSAv
ICR7QVdTX1NVQk5FVF9JRDotfSIKICBlY2hvICIgIEVOSTogICAgICAgICAgICAgICAke0FXU19F
TklfSUQ6LX0iCiAgZWNobyAiICBFTkkgTUFDOiAgICAgICAgICAgJHtBV1NfRU5JX01BQzotfSIK
ICBlY2hvICIgIFRhcmdldCBtb2RlOiAgICAgICAke0FXU19UQVJHRVRfTU9ERTotfSIKICBlY2hv
ICIgIFRhcmdldCBwcml2YXRlIElQOiAke0FXU19QUklWQVRFX0lQOi19IgogIGVjaG8gIiAgUmVs
ZWFzZSBtYW5hZ2VkOiAgICR7UkVMRUFTRV9PTERfTUFOQUdFRDotdHJ1ZX0iCiAgZWNobyAiICBS
ZWxlYXNlIHVubWFuYWdlZDogJHtSRUxFQVNFX09MRF9VTk1BTkFHRUQ6LWZhbHNlfSIKICBlY2hv
ICIgIERvbWFpbjogICAgICAgICAgICAke0RPTUFJTjotfSIKICBlY2hvICIgIFN1YmRvbWFpbjog
ICAgICAgICAke1NVQkRPTUFJTjotfSIKICBlY2hvICIgIENGIFpvbmUgSUQ6ICAgICAgICAke0NG
X1pPTkVfSUQ6LX0iCiAgZWNobyAiICBDRiBSZWNvcmQgSUQ6ICAgICAgJHtDRl9SRUNPUkRfSUQ6
LX0iCiAgaWYgW1sgLW4gIiR7Q0ZfQVBJX1RPS0VOOi19IiBdXTsgdGhlbgogICAgZWNobyAiICBD
RiBUb2tlbjogICAgICAgICAgJChtYXNrICIkQ0ZfQVBJX1RPS0VOIikiCiAgZmkKfQoKc3RhdHVz
KCkgewogIGxvYWRfY29uZmlnCiAgc2hvd19jb25maWdfc2hvcnQKICBlY2hvCgogIGlmIHJlcXVp
cmVfY21kIGF3cyAmJiBbWyAtbiAiJHtBV1NfUkVHSU9OOi19IiAmJiAtbiAiJHtBV1NfRU5JX0lE
Oi19IiAmJiAtbiAiJHtBV1NfUFJJVkFURV9JUDotfSIgJiYgIiR7QVdTX1BSSVZBVEVfSVA6LX0i
ICE9ICJBVVRPIiBdXTsgdGhlbgogICAgZWNobyAiJHtCT0xEfUFXUyBFbGFzdGljIElQIHRhcmdl
dCBzdGF0dXMke1JFU0VUfSIKICAgIGlmIGF3c19jbGkgc3RzIGdldC1jYWxsZXItaWRlbnRpdHkg
Pi9kZXYvbnVsbCAyPiYxOyB0aGVuCiAgICAgIGxvY2FsIGpzb24gcHVibGljIGFsbG9jYXRpb24g
YXNzb2NpYXRpb24gbWFuYWdlZAogICAgICBqc29uPSIkKGdldF90YXJnZXRfYWRkcmVzc19qc29u
KSIKICAgICAgcHVibGljPSIkKGVjaG8gIiRqc29uIiB8IGpxIC1yICcuUHVibGljSXAgLy8gZW1w
dHknIDI+L2Rldi9udWxsIHx8IHRydWUpIgogICAgICBhbGxvY2F0aW9uPSIkKGVjaG8gIiRqc29u
IiB8IGpxIC1yICcuQWxsb2NhdGlvbklkIC8vIGVtcHR5JyAyPi9kZXYvbnVsbCB8fCB0cnVlKSIK
ICAgICAgYXNzb2NpYXRpb249IiQoZWNobyAiJGpzb24iIHwganEgLXIgJy5Bc3NvY2lhdGlvbklk
IC8vIGVtcHR5JyAyPi9kZXYvbnVsbCB8fCB0cnVlKSIKICAgICAgbWFuYWdlZD0ibm8iCiAgICAg
IGFsbG9jYXRpb25faXNfbWFuYWdlZCAiJGFsbG9jYXRpb24iICYmIG1hbmFnZWQ9InllcyIKICAg
ICAgZWNobyAiICBQcml2YXRlIElQOiAgICAgICAke0FXU19QUklWQVRFX0lQOi1ub3QgZm91bmR9
IgogICAgICBlY2hvICIgIEVsYXN0aWMgSVA6ICAgICAgICR7cHVibGljOi1ub3QgZm91bmR9Igog
ICAgICBlY2hvICIgIEFsbG9jYXRpb24gSUQ6ICAgICR7YWxsb2NhdGlvbjotbm90IGZvdW5kfSIK
ICAgICAgZWNobyAiICBBc3NvY2lhdGlvbiBJRDogICAke2Fzc29jaWF0aW9uOi1ub3QgZm91bmR9
IgogICAgICBlY2hvICIgIE1hbmFnZWQgYnkgdG9vbDogICRtYW5hZ2VkIgogICAgZWxzZQogICAg
ICB3YXJuICJBV1Mgc3RhdHVzIHVuYXZhaWxhYmxlLiBBdXRoZW50aWNhdGlvbi9wcm9maWxlIG1h
eSBiZSBtaXNzaW5nLiIKICAgIGZpCiAgZWxzZQogICAgd2FybiAiQVdTIHN0YXR1cyB1bmF2YWls
YWJsZS4gQ29uZmlnIG1heSBiZSBtaXNzaW5nIG9yIHByaXZhdGUgSVAgaXMgc3RpbGwgQVVUTy4i
CiAgZmkKCiAgZWNobwogIGlmIFtbIC1uICIke1NVQkRPTUFJTjotfSIgXV07IHRoZW4KICAgIGVj
aG8gIiR7Qk9MRH1ETlMgY2hlY2ske1JFU0VUfSIKICAgIGVjaG8gIiAgZGlnICtzaG9ydCAkU1VC
RE9NQUlOOiAkKGRpZyArc2hvcnQgIiRTVUJET01BSU4iIEEgMj4vZGV2L251bGwgfCBwYXN0ZSAt
c2QgJywnIC0gfHwgdHJ1ZSkiCiAgZmkKCiAgZWNobwogIGVjaG8gIiR7Qk9MRH1UaW1lciBzdGF0
dXMke1JFU0VUfSIKICBzeXN0ZW1jdGwgaXMtZW5hYmxlZCAiJFRJTUVSX05BTUUiID4vZGV2L251
bGwgMj4mMSAmJiBlY2hvICIgIEVuYWJsZWQ6IHllcyIgfHwgZWNobyAiICBFbmFibGVkOiBubyIK
ICBzeXN0ZW1jdGwgaXMtYWN0aXZlICIkVElNRVJfTkFNRSIgPi9kZXYvbnVsbCAyPiYxICYmIGVj
aG8gIiAgQWN0aXZlOiAgeWVzIiB8fCBlY2hvICIgIEFjdGl2ZTogIG5vIgogIHN5c3RlbWN0bCBs
aXN0LXRpbWVycyAiJFRJTUVSX05BTUUiIC0tbm8tcGFnZXIgMj4vZGV2L251bGwgfHwgdHJ1ZQp9
CgpmdWxsX3NldHVwKCkgewogIGluc3RhbGxfcmVxdWlyZW1lbnRzIHx8IHJldHVybiAxCiAgaW5z
dGFsbF9zZWxmX2FuZF93cmFwcGVyIHx8IHJldHVybiAxCiAgZGlzY292ZXJfYXdzX3Jlc291cmNl
cyB8fCByZXR1cm4gMQogIGNyZWF0ZV9vcl92ZXJpZnlfdGFyZ2V0IHx8IHJldHVybiAxCiAgY2xv
dWRmbGFyZV9zZXR1cCB8fCByZXR1cm4gMQoKICBsb2NhbCBwdWJsaWNfaXAKICBwdWJsaWNfaXA9
IiQoZ2V0X2N1cnJlbnRfdGFyZ2V0X3B1YmxpY19pcCkiCiAgaWYgW1sgLW4gIiRwdWJsaWNfaXAi
IF1dOyB0aGVuCiAgICBjbG91ZGZsYXJlX3VwZGF0ZV9yZWNvcmQgIiRwdWJsaWNfaXAiIHx8IHRy
dWUKICBmaQoKICBpZiBhc2tfeWVzX25vICJTZXQgdXAgYXV0b21hdGljIHJlZnJlc2ggbm93IiAi
eSI7IHRoZW4KICAgIHNldHVwX3RpbWVyIHx8IHJldHVybiAxCiAgZmkKCiAgZWNobwogIGxvZyAi
RnVsbCBzZXR1cCBmaW5pc2hlZC4gTWFudWFsIHJlZnJlc2ggY29tbWFuZDogYXdzcmVmcmVzaGlw
IgogIHdhcm4gIlVzZSB0aGUgQ2xvdWRmbGFyZSBzdWJkb21haW4gaW4geW91ciBWTEVTUy9zZXJ2
aWNlIGNsaWVudCwgbm90IHRoZSByYXcgQVdTIElQLiIKfQoKbWVudSgpIHsKICB3aGlsZSB0cnVl
OyBkbwogICAgY2xlYXIgMj4vZGV2L251bGwgfHwgdHJ1ZQogICAgZWNobyAiJHtCT0xEfUFXUyBF
bGFzdGljIElQICsgQ2xvdWRmbGFyZSBETlMgUm90YXRvciR7UkVTRVR9IgogICAgZWNobyAiJHtE
SU19UmVjb21tZW5kZWQgbW9kZTogc2Vjb25kYXJ5IHByaXZhdGUgSVAuIE1haW4gRUMyIHB1Ymxp
YyBJUCBzdGF5cyB1bnRvdWNoZWQ7IHRoZSBzZXJ2aWNlIEVJUCByb3RhdGVzIGFuZCBDbG91ZGZs
YXJlIHVwZGF0ZXMuJHtSRVNFVH0iCiAgICBlY2hvCiAgICBlY2hvICIgIDEpIEZ1bGwgc2V0dXAg
d2l6YXJkIgogICAgZWNobyAiICAyKSBJbnN0YWxsL3VwZGF0ZSByZXF1aXJlZCB0b29scyIKICAg
IGVjaG8gIiAgMykgQVdTIGF1dGggKyBkaXNjb3ZlciBFQzIvRU5JIgogICAgZWNobyAiICA0KSBD
cmVhdGUvdmVyaWZ5IHRhcmdldCBwcml2YXRlIElQICsgRWxhc3RpYyBJUCIKICAgIGVjaG8gIiAg
NSkgQ2xvdWRmbGFyZSBzZXR1cCIKICAgIGVjaG8gIiAgNikgUmVmcmVzaCBFbGFzdGljIElQIG5v
dyIKICAgIGVjaG8gIiAgNykgU2V0L2NoYW5nZSBhdXRvbWF0aWMgcmVmcmVzaCBpbnRlcnZhbCIK
ICAgIGVjaG8gIiAgOCkgU2hvdyBzdGF0dXMiCiAgICBlY2hvICIgIDkpIERpc2FibGUgYXV0b21h
dGljIHJlZnJlc2giCiAgICBlY2hvICIgIDApIEV4aXQiCiAgICBlY2hvCiAgICBsb2NhbCBjaG9p
Y2UKICAgIHJlYWQgLXIgLXAgIkNob29zZTogIiBjaG9pY2UgfHwgdHJ1ZQogICAgZWNobwogICAg
Y2FzZSAiJGNob2ljZSIgaW4KICAgICAgMSkgZnVsbF9zZXR1cDsgcGF1c2UgOzsKICAgICAgMikg
aW5zdGFsbF9yZXF1aXJlbWVudHM7IGluc3RhbGxfc2VsZl9hbmRfd3JhcHBlcjsgcGF1c2UgOzsK
ICAgICAgMykgZGlzY292ZXJfYXdzX3Jlc291cmNlczsgcGF1c2UgOzsKICAgICAgNCkgY3JlYXRl
X29yX3ZlcmlmeV90YXJnZXQ7IHBhdXNlIDs7CiAgICAgIDUpIGNsb3VkZmxhcmVfc2V0dXA7IHBh
dXNlIDs7CiAgICAgIDYpIHJlZnJlc2hfaXA7IHBhdXNlIDs7CiAgICAgIDcpIHNldHVwX3RpbWVy
OyBwYXVzZSA7OwogICAgICA4KSBzdGF0dXM7IHBhdXNlIDs7CiAgICAgIDkpIGRpc2FibGVfdGlt
ZXI7IHBhdXNlIDs7CiAgICAgIDApIGV4aXQgMCA7OwogICAgICAqKSB3YXJuICJJbnZhbGlkIGNo
b2ljZSI7IHBhdXNlIDs7CiAgICBlc2FjCiAgZG9uZQp9CgpjYXNlICIkezE6LX0iIGluCiAgLS1y
ZWZyZXNoKQogICAgc2hpZnQgfHwgdHJ1ZQogICAgaWYgW1sgIiR7MTotfSIgPT0gIi0tcXVpZXQi
IF1dOyB0aGVuIFFVSUVUPTE7IGZpCiAgICByZWZyZXNoX2lwCiAgICA7OwogIC0tc3RhdHVzKQog
ICAgc3RhdHVzCiAgICA7OwogICopCiAgICBtZW51CiAgICA7Owplc2FjCg==
__END_AWS_EIP__
__BEGIN_AWS_GA__
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIEFXUyBHbG9iYWwgQWNjZWxlcmF0b3IgKyBDbG91ZGZsYXJl
IGR1YWwtQS1yZWNvcmQgcm90YXRvcgojIENyZWF0ZXMgYSByZXBsYWNlbWVudCBHbG9iYWwgQWNj
ZWxlcmF0b3IgdG8gZ2V0IDIgbmV3IElQdjQgYW55Y2FzdCBJUHMsCiMgY2xvbmVzIGxpc3RlbmVy
cyArIGVuZHBvaW50IGdyb3VwcyBmcm9tIHRoZSBjdXJyZW50IGFjY2VsZXJhdG9yLAojIHVwZGF0
ZXMgMiBDbG91ZGZsYXJlIEEgcmVjb3JkcyBmb3Igb25lIHN1YmRvbWFpbiwgdGhlbiBvcHRpb25h
bGx5IGRlbGV0ZXMgdGhlIG9sZCBhY2NlbGVyYXRvci4KIyBSdW46IGJhc2ggYXdzLWdhLWNmLXJv
dGF0b3Iuc2gKIyBJbnN0YWxsZWQgY29tbWFuZCBhZnRlciBzZXR1cDogYXdzZ2FpcAoKc2V0IC11
byBwaXBlZmFpbApleHBvcnQgQVdTX1BBR0VSPSIiCgpBUFBfRElSPSIvb3B0L2F3c2dhaXAiCkNP
TkZJR19GSUxFPSIkQVBQX0RJUi9hd3NnYWlwLmNvbmYiCk1BTkFHRVI9IiRBUFBfRElSL21hbmFn
ZXIuc2giCldSQVBQRVI9Ii91c3IvbG9jYWwvYmluL2F3c2dhaXAiClRJTUVSX05BTUU9ImF3c2dh
aXAudGltZXIiClNFUlZJQ0VfTkFNRT0iYXdzZ2FpcC5zZXJ2aWNlIgpERUZBVUxUX0dBX1JFR0lP
Tj0idXMtd2VzdC0yIiAgICMgQVdTIEdsb2JhbCBBY2NlbGVyYXRvciBjb250cm9sIHBsYW5lIHJl
cXVpcmVtZW50CkRFRkFVTFRfQUNDRUxFUkFUT1JfUFJFRklYPSJnYS1yZWZyZXNoIgoKaWYgW1sg
JHtFVUlEOi0kKGlkIC11KX0gLW5lIDAgXV07IHRoZW4KICBlY2hvICJUaGlzIHNldHVwIG5lZWRz
IHJvb3QgZm9yIGluc3RhbGxpbmcgdG9vbHMgYW5kIHN5c3RlbWQgdGltZXIuIEFza2luZyBzdWRv
Li4uIgogIGV4ZWMgc3VkbyAtRSBiYXNoICIkMCIgIiRAIgpmaQoKUkVBTF9VU0VSPSIke1NVRE9f
VVNFUjotcm9vdH0iCgppZiBbWyAtdCAxIF1dOyB0aGVuCiAgQk9MRD0iJCh0cHV0IGJvbGQgMj4v
ZGV2L251bGwgfHwgdHJ1ZSkiCiAgRElNPSIkKHRwdXQgZGltIDI+L2Rldi9udWxsIHx8IHRydWUp
IgogIFJFRD0iJCh0cHV0IHNldGFmIDEgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgR1JFRU49IiQo
dHB1dCBzZXRhZiAyIDI+L2Rldi9udWxsIHx8IHRydWUpIgogIFlFTExPVz0iJCh0cHV0IHNldGFm
IDMgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgQkxVRT0iJCh0cHV0IHNldGFmIDQgMj4vZGV2L251
bGwgfHwgdHJ1ZSkiCiAgUkVTRVQ9IiQodHB1dCBzZ3IwIDI+L2Rldi9udWxsIHx8IHRydWUpIgpl
bHNlCiAgQk9MRD0iIjsgRElNPSIiOyBSRUQ9IiI7IEdSRUVOPSIiOyBZRUxMT1c9IiI7IEJMVUU9
IiI7IFJFU0VUPSIiCmZpCgpsb2coKSAgeyBbWyAiJHtRVUlFVDotMH0iICE9ICIxIiBdXSAmJiBl
Y2hvIC1lICIke0dSRUVOfeKclCR7UkVTRVR9ICQqIiA+JjI7IH0KaW5mbygpIHsgW1sgIiR7UVVJ
RVQ6LTB9IiAhPSAiMSIgXV0gJiYgZWNobyAtZSAiJHtCTFVFfeKenCR7UkVTRVR9ICQqIiA+JjI7
IH0Kd2FybigpIHsgZWNobyAtZSAiJHtZRUxMT1d9ISR7UkVTRVR9ICQqIiA+JjI7IH0KZXJyKCkg
IHsgZWNobyAtZSAiJHtSRUR94pyWJHtSRVNFVH0gJCoiID4mMjsgfQoKcGF1c2UoKSB7CiAgW1sg
IiR7UVVJRVQ6LTB9IiA9PSAiMSIgXV0gJiYgcmV0dXJuIDAKICByZWFkIC1yIC1wICJQcmVzcyBF
bnRlciB0byBjb250aW51ZS4uLiIgXyB8fCB0cnVlCn0KCmFzaygpIHsKICBsb2NhbCBwcm9tcHQ9
IiQxIiBkZWZhdWx0PSIkezI6LX0iIHZhbHVlCiAgaWYgW1sgLW4gIiRkZWZhdWx0IiBdXTsgdGhl
bgogICAgcmVhZCAtciAtcCAiJHByb21wdCBbJGRlZmF1bHRdOiAiIHZhbHVlIHx8IHRydWUKICAg
IGVjaG8gIiR7dmFsdWU6LSRkZWZhdWx0fSIKICBlbHNlCiAgICByZWFkIC1yIC1wICIkcHJvbXB0
OiAiIHZhbHVlIHx8IHRydWUKICAgIGVjaG8gIiR2YWx1ZSIKICBmaQp9Cgphc2tfc2VjcmV0KCkg
ewogIGxvY2FsIHByb21wdD0iJDEiIHZhbHVlCiAgcmVhZCAtciAtcyAtcCAiJHByb21wdDogIiB2
YWx1ZSB8fCB0cnVlCiAgZWNobyA+JjIKICBlY2hvICIkdmFsdWUiCn0KCmFza195ZXNfbm8oKSB7
CiAgbG9jYWwgcHJvbXB0PSIkMSIgZGVmYXVsdD0iJHsyOi1ufSIgYW5zd2VyIHN1ZmZpeAogIGlm
IFtbICIkZGVmYXVsdCIgPX4gXltZeV0kIF1dOyB0aGVuIHN1ZmZpeD0iWS9uIjsgZWxzZSBzdWZm
aXg9InkvTiI7IGZpCiAgcmVhZCAtciAtcCAiJHByb21wdCBbJHN1ZmZpeF06ICIgYW5zd2VyIHx8
IHRydWUKICBhbnN3ZXI9IiR7YW5zd2VyOi0kZGVmYXVsdH0iCiAgW1sgIiRhbnN3ZXIiID1+IF5b
WXldJCBdXQp9CgpyZXF1aXJlX2NtZCgpIHsgY29tbWFuZCAtdiAiJDEiID4vZGV2L251bGwgMj4m
MTsgfQoKZW5zdXJlX2FwcF9kaXIoKSB7CiAgbWtkaXIgLXAgIiRBUFBfRElSIgogIGNobW9kIDcw
MCAiJEFQUF9ESVIiCiAgdG91Y2ggIiRDT05GSUdfRklMRSIKICBjaG1vZCA2MDAgIiRDT05GSUdf
RklMRSIKfQoKbG9hZF9jb25maWcoKSB7CiAgZW5zdXJlX2FwcF9kaXIKICAjIHNoZWxsY2hlY2sg
ZGlzYWJsZT1TQzEwOTAKICBzb3VyY2UgIiRDT05GSUdfRklMRSIgfHwgdHJ1ZQp9CgpzZXRfY29u
ZigpIHsKICBsb2NhbCBrZXk9IiQxIiB2YWw9IiQyIiB0bXAKICBlbnN1cmVfYXBwX2RpcgogIHRt
cD0iJChta3RlbXApIgogIGdyZXAgLXYgLUUgIl4ke2tleX09IiAiJENPTkZJR19GSUxFIiA+ICIk
dG1wIiAyPi9kZXYvbnVsbCB8fCB0cnVlCiAgcHJpbnRmICclcz0lcVxuJyAiJGtleSIgIiR2YWwi
ID4+ICIkdG1wIgogIGluc3RhbGwgLW0gNjAwICIkdG1wIiAiJENPTkZJR19GSUxFIgogIHJtIC1m
ICIkdG1wIgp9CgptYXNrKCkgewogIGxvY2FsIHM9IiR7MTotfSIKICBpZiBbWyAkeyNzfSAtbGUg
OCBdXTsgdGhlbiBlY2hvICIqKioqIjsgZWxzZSBlY2hvICIke3M6MDo0fS4uLiR7czogLTR9Ijsg
ZmkKfQoKbWlzc2luZ19jb25maWcoKSB7CiAgbG9jYWwgbWlzc2luZz0wIGtleQogIGZvciBrZXkg
aW4gIiRAIjsgZG8KICAgIGlmIFtbIC16ICIkeyFrZXk6LX0iIF1dOyB0aGVuCiAgICAgIGVyciAi
TWlzc2luZyBjb25maWc6ICRrZXkiCiAgICAgIG1pc3Npbmc9MQogICAgZmkKICBkb25lCiAgcmV0
dXJuICIkbWlzc2luZyIKfQoKYXdzX2NsaSgpIHsKICBsb2NhbCBvcHRzPSgtLW5vLWNsaS1wYWdl
ciAtLXJlZ2lvbiAiJHtHQV9BV1NfUkVHSU9OOi0kREVGQVVMVF9HQV9SRUdJT059IikKICBbWyAt
biAiJHtBV1NfUFJPRklMRTotfSIgJiYgIiR7QVdTX1BST0ZJTEU6LX0iICE9ICJkZWZhdWx0IiBd
XSAmJiBvcHRzKz0oLS1wcm9maWxlICIkQVdTX1BST0ZJTEUiKQogIEFXU19QQUdFUj0iIiBhd3Mg
IiR7b3B0c1tAXX0iICIkQCIKfQoKc2FuaXRpemVfbmFtZSgpIHsKICBsb2NhbCBzPSIkMSIKICBz
PSIkKGVjaG8gIiRzIiB8IHRyIC1jICdBLVphLXowLTkuLScgJy0nIHwgc2VkIC1FICdzL14tKy8v
OyBzLy0rJC8vOyBzL1wuKyQvLzsgcy9eXC4rLy8nKSIKICBbWyAteiAiJHMiIF1dICYmIHM9IiRE
RUZBVUxUX0FDQ0VMRVJBVE9SX1BSRUZJWCIKICBlY2hvICIke3M6MDo2M30iCn0KCmluc3RhbGxf
cmVxdWlyZW1lbnRzKCkgewogIGluZm8gIkluc3RhbGxpbmcgcmVxdWlyZWQgcGFja2FnZXMuLi4i
CiAgaWYgISByZXF1aXJlX2NtZCBhcHQtZ2V0OyB0aGVuCiAgICBlcnIgIlRoaXMgaW5zdGFsbGVy
IHN1cHBvcnRzIERlYmlhbi9VYnVudHUgc3lzdGVtcyB3aXRoIGFwdC1nZXQuIEluc3RhbGwgYXdz
Y2xpIHYyLCBqcSwgY3VybCwgZGlnLCB1bnppcCwgYW5kIHN5c3RlbWQgbWFudWFsbHkgaWYgeW91
ciBPUyBpcyBkaWZmZXJlbnQuIgogICAgcmV0dXJuIDEKICBmaQoKICBleHBvcnQgREVCSUFOX0ZS
T05URU5EPW5vbmludGVyYWN0aXZlCiAgYXB0LWdldCB1cGRhdGUKICBhcHQtZ2V0IGluc3RhbGwg
LXkgY3VybCBqcSBjYS1jZXJ0aWZpY2F0ZXMgdW56aXAgZG5zdXRpbHMgc3lzdGVtZC1zeXN2Cgog
IGxvY2FsIGF3c192ZXIgYXJjaCBhd3NfYXJjaCB0bXBkaXIKICBhd3NfdmVyPSIkKGF3cyAtLXZl
cnNpb24gMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgaWYgW1sgIiRhd3NfdmVyIiAhPSBhd3MtY2xp
LzIqIF1dOyB0aGVuCiAgICBpbmZvICJJbnN0YWxsaW5nL3VwZGF0aW5nIEFXUyBDTEkgdjIgZnJv
bSBBV1MncyBvZmZpY2lhbCBidW5kbGUuLi4iCiAgICBhcmNoPSIkKHVuYW1lIC1tKSIKICAgIGNh
c2UgIiRhcmNoIiBpbgogICAgICB4ODZfNjR8YW1kNjQpIGF3c19hcmNoPSJ4ODZfNjQiIDs7CiAg
ICAgIGFhcmNoNjR8YXJtNjQpIGF3c19hcmNoPSJhYXJjaDY0IiA7OwogICAgICAqKSBlcnIgIlVu
c3VwcG9ydGVkIENQVSBhcmNoaXRlY3R1cmUgZm9yIEFXUyBDTEkgaW5zdGFsbGVyOiAkYXJjaCI7
IHJldHVybiAxIDs7CiAgICBlc2FjCiAgICB0bXBkaXI9IiQobWt0ZW1wIC1kKSIKICAgIGN1cmwg
LWZzU0wgImh0dHBzOi8vYXdzY2xpLmFtYXpvbmF3cy5jb20vYXdzY2xpLWV4ZS1saW51eC0ke2F3
c19hcmNofS56aXAiIC1vICIkdG1wZGlyL2F3c2NsaXYyLnppcCIgfHwgeyBybSAtcmYgIiR0bXBk
aXIiOyBlcnIgIkFXUyBDTEkgZG93bmxvYWQgZmFpbGVkLiI7IHJldHVybiAxOyB9CiAgICB1bnpp
cCAtcSAiJHRtcGRpci9hd3NjbGl2Mi56aXAiIC1kICIkdG1wZGlyIiB8fCB7IHJtIC1yZiAiJHRt
cGRpciI7IGVyciAiQVdTIENMSSB1bnppcCBmYWlsZWQuIjsgcmV0dXJuIDE7IH0KICAgICIkdG1w
ZGlyL2F3cy9pbnN0YWxsIiAtLXVwZGF0ZSA+L2Rldi9udWxsIHx8IHsgcm0gLXJmICIkdG1wZGly
IjsgZXJyICJBV1MgQ0xJIGluc3RhbGwgZmFpbGVkLiI7IHJldHVybiAxOyB9CiAgICBybSAtcmYg
IiR0bXBkaXIiCiAgZWxzZQogICAgbG9nICJBV1MgQ0xJIGFscmVhZHkgaW5zdGFsbGVkOiAkYXdz
X3ZlciIKICBmaQoKICByZXF1aXJlX2NtZCBhd3MgfHwgeyBlcnIgIkFXUyBDTEkgaW5zdGFsbCBm
YWlsZWQuIjsgcmV0dXJuIDE7IH0KICByZXF1aXJlX2NtZCBqcSB8fCB7IGVyciAianEgaW5zdGFs
bCBmYWlsZWQuIjsgcmV0dXJuIDE7IH0KICByZXF1aXJlX2NtZCBjdXJsIHx8IHsgZXJyICJjdXJs
IGluc3RhbGwgZmFpbGVkLiI7IHJldHVybiAxOyB9CiAgcmVxdWlyZV9jbWQgZGlnIHx8IHsgZXJy
ICJkaWcgaW5zdGFsbCBmYWlsZWQuIjsgcmV0dXJuIDE7IH0KICBsb2cgIlJlcXVpcmVtZW50cyBh
cmUgcmVhZHkuICQoYXdzIC0tdmVyc2lvbiAyPi9kZXYvbnVsbCkiCn0KCmluc3RhbGxfc2VsZl9h
bmRfd3JhcHBlcigpIHsKICBlbnN1cmVfYXBwX2RpcgogIGxvY2FsIHNyYwogIHNyYz0iJChyZWFk
bGluayAtZiAiJDAiIDI+L2Rldi9udWxsIHx8IGVjaG8gIiQwIikiCiAgaWYgW1sgISAtZiAiJHNy
YyIgXV07IHRoZW4KICAgIHdhcm4gIkNhbm5vdCBhdXRvLWNvcHkgdGhpcyBzY3JpcHQgYmVjYXVz
ZSBpdCB3YXMgbm90IHJ1biBmcm9tIGEgbm9ybWFsIGZpbGUuIgogICAgd2FybiAiU2F2ZSBpdCBh
cyBhIC5zaCBmaWxlLCB0aGVuIHJ1biBpdCBhZ2Fpbi4iCiAgICByZXR1cm4gMQogIGZpCiAgY3Ag
IiRzcmMiICIkTUFOQUdFUiIKICBjaG1vZCA3MDAgIiRNQU5BR0VSIgoKICBjYXQgPiAiJFdSQVBQ
RVIiIDw8RU9GMgojIS91c3IvYmluL2VudiBiYXNoCmNhc2UgIlwkezE6LX0iIGluCiAgbWVudXxz
ZXR1cCkKICAgIGV4ZWMgc3VkbyAiJE1BTkFHRVIiCiAgICA7OwogIHN0YXR1c3wtLXN0YXR1cykK
ICAgIGV4ZWMgc3VkbyAiJE1BTkFHRVIiIC0tc3RhdHVzCiAgICA7OwogIHJlZnJlc2h8LS1yZWZy
ZXNofCIiKQogICAgW1sgIlwkezE6LX0iID09ICJyZWZyZXNoIiB8fCAiXCR7MTotfSIgPT0gIi0t
cmVmcmVzaCIgXV0gJiYgc2hpZnQgfHwgdHJ1ZQogICAgZXhlYyBzdWRvICIkTUFOQUdFUiIgLS1y
ZWZyZXNoICJcJEAiCiAgICA7OwogICopCiAgICBleGVjIHN1ZG8gIiRNQU5BR0VSIiAiXCRAIgog
ICAgOzsKZXNhYwpFT0YyCiAgY2htb2QgK3ggIiRXUkFQUEVSIgogIGxvZyAiSW5zdGFsbGVkIGNv
bW1hbmQ6ICRXUkFQUEVSIgoKICBpZiBbWyAiJFJFQUxfVVNFUiIgIT0gInJvb3QiIF1dOyB0aGVu
CiAgICBpZiBhc2tfeWVzX25vICJBbGxvdyB1c2VyICckUkVBTF9VU0VSJyB0byB0eXBlICdhd3Nn
YWlwJyB3aXRob3V0IHN1ZG8gcGFzc3dvcmQiICJ5IjsgdGhlbgogICAgICBjYXQgPiAvZXRjL3N1
ZG9lcnMuZC9hd3NnYWlwIDw8RU9GMgokUkVBTF9VU0VSIEFMTD0ocm9vdCkgTk9QQVNTV0Q6ICRN
QU5BR0VSIC0tcmVmcmVzaCwgJE1BTkFHRVIgLS1yZWZyZXNoICosICRNQU5BR0VSIC0tc3RhdHVz
LCAkTUFOQUdFUgpFT0YyCiAgICAgIGNobW9kIDQ0MCAvZXRjL3N1ZG9lcnMuZC9hd3NnYWlwCiAg
ICAgIGlmIHZpc3VkbyAtY2YgL2V0Yy9zdWRvZXJzLmQvYXdzZ2FpcCA+L2Rldi9udWxsOyB0aGVu
CiAgICAgICAgbG9nICJQYXNzd29yZGxlc3MgYXdzZ2FpcCBjb21tYW5kIGVuYWJsZWQgZm9yICRS
RUFMX1VTRVIuIgogICAgICBlbHNlCiAgICAgICAgcm0gLWYgL2V0Yy9zdWRvZXJzLmQvYXdzZ2Fp
cAogICAgICAgIHdhcm4gIlN1ZG9lcnMgdmFsaWRhdGlvbiBmYWlsZWQuIFBhc3N3b3JkbGVzcyBt
b2RlIHdhcyBub3QgZW5hYmxlZC4iCiAgICAgIGZpCiAgICBmaQogIGZpCn0KCmF3c19hdXRoX3Nl
dHVwKCkgewogIGluc3RhbGxfcmVxdWlyZW1lbnRzIHx8IHJldHVybiAxCiAgbG9hZF9jb25maWcK
CiAgbG9jYWwgcHJvZmlsZSBhY2NvdW50IGFybiBjaG9pY2UKICBwcm9maWxlPSIkKGFzayAiQVdT
IENMSSBwcm9maWxlIG5hbWUiICIke0FXU19QUk9GSUxFOi1kZWZhdWx0fSIpIgogIFtbIC16ICIk
cHJvZmlsZSIgXV0gJiYgcHJvZmlsZT0iZGVmYXVsdCIKICBzZXRfY29uZiBBV1NfUFJPRklMRSAi
JHByb2ZpbGUiCiAgQVdTX1BST0ZJTEU9IiRwcm9maWxlIgoKICAjIEdsb2JhbCBBY2NlbGVyYXRv
ciBBUEkgbXVzdCBiZSBjYWxsZWQgd2l0aCB1cy13ZXN0LTIgaW4gQVdTIENMSS4KICBzZXRfY29u
ZiBHQV9BV1NfUkVHSU9OICIkREVGQVVMVF9HQV9SRUdJT04iCiAgR0FfQVdTX1JFR0lPTj0iJERF
RkFVTFRfR0FfUkVHSU9OIgoKICBpZiBhY2NvdW50PSIkKGF3c19jbGkgc3RzIGdldC1jYWxsZXIt
aWRlbnRpdHkgLS1xdWVyeSBBY2NvdW50IC0tb3V0cHV0IHRleHQgMj4vZGV2L251bGwpIjsgdGhl
bgogICAgYXJuPSIkKGF3c19jbGkgc3RzIGdldC1jYWxsZXItaWRlbnRpdHkgLS1xdWVyeSBBcm4g
LS1vdXRwdXQgdGV4dCAyPi9kZXYvbnVsbCB8fCB0cnVlKSIKICAgIGxvZyAiQVdTIGF1dGhlbnRp
Y2F0aW9uIHdvcmtzLiBBY2NvdW50OiAkYWNjb3VudCIKICAgIGVjaG8gIiAgQVJOOiAke2Fybjot
dW5rbm93bn0iCiAgICBlY2hvICIgIEdsb2JhbCBBY2NlbGVyYXRvciBjb250cm9sIHJlZ2lvbjog
JEdBX0FXU19SRUdJT04iCiAgICByZXR1cm4gMAogIGZpCgogIHdhcm4gIkFXUyBDTEkgaXMgbm90
IGF1dGhlbnRpY2F0ZWQgZm9yIHByb2ZpbGUgJyRwcm9maWxlJy4iCiAgZWNobwogIGVjaG8gIkNo
b29zZSBob3cgdG8gY29uZmlndXJlIEFXUyBDTEkgZm9yIHJvb3Qvc3lzdGVtZDoiCiAgZWNobyAi
ICAxKSBhd3MgY29uZmlndXJlICAgICAgICAoYWNjZXNzIGtleSArIHNlY3JldCkiCiAgZWNobyAi
ICAyKSBhd3MgY29uZmlndXJlIHNzbyAgICAoYnJvd3Nlci9TU08gbG9naW4pIgogIGVjaG8gIiAg
MykgVXNlIGV4aXN0aW5nIElBTSByb2xlIC8gYWxyZWFkeSBjb25maWd1cmVkLCBqdXN0IHRlc3Qg
YWdhaW4iCiAgZWNobyAiICAwKSBDYW5jZWwiCiAgY2hvaWNlPSIkKGFzayAiQ2hvb3NlIiAiMSIp
IgogIGNhc2UgIiRjaG9pY2UiIGluCiAgICAxKSBhd3MgY29uZmlndXJlIC0tcHJvZmlsZSAiJHBy
b2ZpbGUiIHx8IHJldHVybiAxIDs7CiAgICAyKSBhd3MgY29uZmlndXJlIHNzbyAtLXByb2ZpbGUg
IiRwcm9maWxlIiB8fCByZXR1cm4gMTsgYXdzIHNzbyBsb2dpbiAtLXByb2ZpbGUgIiRwcm9maWxl
IiB8fCByZXR1cm4gMSA7OwogICAgMykgOzsKICAgIDApIHJldHVybiAxIDs7CiAgICAqKSBlcnIg
IkludmFsaWQgY2hvaWNlLiI7IHJldHVybiAxIDs7CiAgZXNhYwoKICBpZiBhY2NvdW50PSIkKGF3
c19jbGkgc3RzIGdldC1jYWxsZXItaWRlbnRpdHkgLS1xdWVyeSBBY2NvdW50IC0tb3V0cHV0IHRl
eHQgMj4vZGV2L251bGwpIjsgdGhlbgogICAgYXJuPSIkKGF3c19jbGkgc3RzIGdldC1jYWxsZXIt
aWRlbnRpdHkgLS1xdWVyeSBBcm4gLS1vdXRwdXQgdGV4dCAyPi9kZXYvbnVsbCB8fCB0cnVlKSIK
ICAgIGxvZyAiQVdTIGF1dGhlbnRpY2F0aW9uIHdvcmtzLiBBY2NvdW50OiAkYWNjb3VudCIKICAg
IGVjaG8gIiAgQVJOOiAke2FybjotdW5rbm93bn0iCiAgICBlY2hvICIgIEdsb2JhbCBBY2NlbGVy
YXRvciBjb250cm9sIHJlZ2lvbjogJEdBX0FXU19SRUdJT04iCiAgZWxzZQogICAgZXJyICJBV1Mg
YXV0aGVudGljYXRpb24gc3RpbGwgZmFpbGVkLiBDaGVjayBJQU0gcGVybWlzc2lvbnMvcHJvZmls
ZS4iCiAgICByZXR1cm4gMQogIGZpCn0KCmdldF9hY2NlbGVyYXRvcl9qc29uKCkgewogIGxvY2Fs
IGFybj0iJDEiCiAgYXdzX2NsaSBnbG9iYWxhY2NlbGVyYXRvciBkZXNjcmliZS1hY2NlbGVyYXRv
ciAtLWFjY2VsZXJhdG9yLWFybiAiJGFybiIgLS1vdXRwdXQganNvbiAyPi9kZXYvbnVsbCB8fCB0
cnVlCn0KCmdldF9hY2NlbGVyYXRvcl9pcHMoKSB7CiAgbG9jYWwgYXJuPSIkMSIganNvbgogIGpz
b249IiQoZ2V0X2FjY2VsZXJhdG9yX2pzb24gIiRhcm4iKSIKICBlY2hvICIkanNvbiIgfCBqcSAt
ciAnLkFjY2VsZXJhdG9yLklwU2V0c1tdPy5JcEFkZHJlc3Nlc1tdPyB8IHNlbGVjdCh0ZXN0KCJe
WzAtOV0rXFwuWzAtOV0rXFwuWzAtOV0rXFwuWzAtOV0rJCIpKScgMj4vZGV2L251bGwgfCBoZWFk
IC1uIDIKfQoKZ2V0X2FjY2VsZXJhdG9yX25hbWUoKSB7CiAgbG9jYWwgYXJuPSIkMSIKICBnZXRf
YWNjZWxlcmF0b3JfanNvbiAiJGFybiIgfCBqcSAtciAnLkFjY2VsZXJhdG9yLk5hbWUgLy8gZW1w
dHknIDI+L2Rldi9udWxsIHx8IHRydWUKfQoKd2FpdF9hY2NlbGVyYXRvcl9kZXBsb3llZCgpIHsK
ICBsb2NhbCBhcm49IiQxIiBsYWJlbD0iJHsyOi1hY2NlbGVyYXRvcn0iIGkgc3RhdHVzCiAgZm9y
IGkgaW4gezEuLjkwfTsgZG8KICAgIHN0YXR1cz0iJChnZXRfYWNjZWxlcmF0b3JfanNvbiAiJGFy
biIgfCBqcSAtciAnLkFjY2VsZXJhdG9yLlN0YXR1cyAvLyBlbXB0eScgMj4vZGV2L251bGwgfHwg
dHJ1ZSkiCiAgICBbWyAiJHN0YXR1cyIgPT0gIkRFUExPWUVEIiBdXSAmJiB7IGxvZyAiJGxhYmVs
IGlzIERFUExPWUVELiI7IHJldHVybiAwOyB9CiAgICBbWyAteiAiJHN0YXR1cyIgXV0gJiYgeyB3
YXJuICIkbGFiZWwgbm90IGZvdW5kIHdoaWxlIHdhaXRpbmcuIjsgcmV0dXJuIDE7IH0KICAgIGlu
Zm8gIldhaXRpbmcgZm9yICRsYWJlbC4uLiBzdGF0dXM9JHN0YXR1cyIKICAgIHNsZWVwIDUKICBk
b25lCiAgZXJyICIkbGFiZWwgZGlkIG5vdCByZWFjaCBERVBMT1lFRCBpbiB0aW1lLiIKICByZXR1
cm4gMQp9CgpkaXNjb3Zlcl9hY2NlbGVyYXRvcigpIHsKICBhd3NfYXV0aF9zZXR1cCB8fCByZXR1
cm4gMQogIGxvYWRfY29uZmlnCgogIGxvY2FsIGxpc3RfanNvbiBjb3VudCBpIGFybiBuYW1lIGVu
YWJsZWQgc3RhdHVzIGlwcyBkbnMgY2hvaWNlIHByZWZpeCBkZWxldGVfb2xkIGRlbGF5CiAgaW5m
byAiRGlzY292ZXJpbmcgQVdTIEdsb2JhbCBBY2NlbGVyYXRvcnMuLi4iCiAgbGlzdF9qc29uPSIk
KGF3c19jbGkgZ2xvYmFsYWNjZWxlcmF0b3IgbGlzdC1hY2NlbGVyYXRvcnMgLS1vdXRwdXQganNv
bikiIHx8IHsgZXJyICJDb3VsZCBub3QgbGlzdCBHbG9iYWwgQWNjZWxlcmF0b3JzLiBDaGVjayBJ
QU0gcGVybWlzc2lvbnMuIjsgcmV0dXJuIDE7IH0KICBjb3VudD0iJChlY2hvICIkbGlzdF9qc29u
IiB8IGpxICcuQWNjZWxlcmF0b3JzIHwgbGVuZ3RoJykiCiAgaWYgW1sgIiRjb3VudCIgLWVxIDAg
XV07IHRoZW4KICAgIGVyciAiTm8gc3RhbmRhcmQgR2xvYmFsIEFjY2VsZXJhdG9ycyBmb3VuZC4g
Q3JlYXRlIG9uZSBmaXJzdCBpbiBBV1MsIHRoZW4gcnVuIHNldHVwIGFnYWluLiIKICAgIHJldHVy
biAxCiAgZmkKCiAgZWNobwogIGVjaG8gIiR7Qk9MRH1HbG9iYWwgQWNjZWxlcmF0b3JzJHtSRVNF
VH0iCiAgcHJpbnRmICIgICUycykgJS0zNHMgJS04cyAlLTEycyAlLTMxcyAlc1xuIiAiIyIgIk5h
bWUiICJFbmFibGVkIiAiU3RhdHVzIiAiSVB2NCBhZGRyZXNzZXMiICJETlMgbmFtZSIKICBmb3Ig
KChpPTA7IGk8Y291bnQ7IGkrKykpOyBkbwogICAgbmFtZT0iJChlY2hvICIkbGlzdF9qc29uIiB8
IGpxIC1yICIuQWNjZWxlcmF0b3JzWyRpXS5OYW1lIikiCiAgICBhcm49IiQoZWNobyAiJGxpc3Rf
anNvbiIgfCBqcSAtciAiLkFjY2VsZXJhdG9yc1skaV0uQWNjZWxlcmF0b3JBcm4iKSIKICAgIGVu
YWJsZWQ9IiQoZWNobyAiJGxpc3RfanNvbiIgfCBqcSAtciAiLkFjY2VsZXJhdG9yc1skaV0uRW5h
YmxlZCIpIgogICAgc3RhdHVzPSIkKGVjaG8gIiRsaXN0X2pzb24iIHwganEgLXIgIi5BY2NlbGVy
YXRvcnNbJGldLlN0YXR1cyIpIgogICAgaXBzPSIkKGVjaG8gIiRsaXN0X2pzb24iIHwganEgLXIg
Ii5BY2NlbGVyYXRvcnNbJGldLklwU2V0c1tdPy5JcEFkZHJlc3Nlc1tdPyB8IHNlbGVjdCh0ZXN0
KFwiXlswLTldK1xcXFwuXCIpKSIgfCBwYXN0ZSAtc2QgJywnIC0pIgogICAgZG5zPSIkKGVjaG8g
IiRsaXN0X2pzb24iIHwganEgLXIgIi5BY2NlbGVyYXRvcnNbJGldLkRuc05hbWUgLy8gXCItXCIi
KSIKICAgIHByaW50ZiAiICAlMmQpICUtMzRzICUtOHMgJS0xMnMgJS0zMXMgJXNcbiIgIiQoKGkr
MSkpIiAiJHtuYW1lOjA6MzR9IiAiJGVuYWJsZWQiICIkc3RhdHVzIiAiJHtpcHM6LW5vbmV9IiAi
JGRucyIKICBkb25lCgogIGNob2ljZT0iJChhc2sgIkNob29zZSBjdXJyZW50L3NvdXJjZSBhY2Nl
bGVyYXRvciBudW1iZXIiICIxIikiCiAgaWYgISBbWyAiJGNob2ljZSIgPX4gXlswLTldKyQgXV0g
fHwgKCggY2hvaWNlIDwgMSB8fCBjaG9pY2UgPiBjb3VudCApKTsgdGhlbgogICAgZXJyICJJbnZh
bGlkIGFjY2VsZXJhdG9yIGNob2ljZS4iCiAgICByZXR1cm4gMQogIGZpCgogIGFybj0iJChlY2hv
ICIkbGlzdF9qc29uIiB8IGpxIC1yICIuQWNjZWxlcmF0b3JzWyQoKGNob2ljZS0xKSldLkFjY2Vs
ZXJhdG9yQXJuIikiCiAgbmFtZT0iJChlY2hvICIkbGlzdF9qc29uIiB8IGpxIC1yICIuQWNjZWxl
cmF0b3JzWyQoKGNob2ljZS0xKSldLk5hbWUiKSIKICBpcHM9IiQoZ2V0X2FjY2VsZXJhdG9yX2lw
cyAiJGFybiIgfCBwYXN0ZSAtc2QgJywnIC0pIgoKICBwcmVmaXg9IiQoYXNrICJOYW1lIHByZWZp
eCBmb3IgcmVwbGFjZW1lbnQgYWNjZWxlcmF0b3JzIiAiJHtBQ0NFTEVSQVRPUl9OQU1FX1BSRUZJ
WDotJChzYW5pdGl6ZV9uYW1lICIkbmFtZS1yb3QiKX0iKSIKICBwcmVmaXg9IiQoc2FuaXRpemVf
bmFtZSAiJHByZWZpeCIpIgoKICBkZWxldGVfb2xkPSIke0RFTEVURV9PTERfQUNDRUxFUkFUT1I6
LXRydWV9IgogIGlmIGFza195ZXNfbm8gIkFmdGVyIENsb3VkZmxhcmUgdXBkYXRlcyBzdWNjZXNz
ZnVsbHksIGRlbGV0ZSB0aGUgb2xkIGFjY2VsZXJhdG9yIHRvIGF2b2lkIGV4dHJhIGNoYXJnZXMi
ICJ5IjsgdGhlbgogICAgZGVsZXRlX29sZD0idHJ1ZSIKICBlbHNlCiAgICBkZWxldGVfb2xkPSJm
YWxzZSIKICAgIHdhcm4gIk9sZCBhY2NlbGVyYXRvcnMgd2lsbCBzdGF5IGluIEFXUyBhbmQgY2Fu
IGtlZXAgY2hhcmdpbmcgdW50aWwgZGVsZXRlZCBtYW51YWxseS4iCiAgZmkKCiAgZGVsYXk9IiQo
YXNrICJTZWNvbmRzIHRvIHdhaXQgYWZ0ZXIgRE5TIHVwZGF0ZSBiZWZvcmUgZGVsZXRpbmcgb2xk
IGFjY2VsZXJhdG9yIiAiJHtPTERfREVMRVRFX0RFTEFZX1NFQ09ORFM6LTkwfSIpIgogIFtbICIk
ZGVsYXkiID1+IF5bMC05XSskIF1dIHx8IGRlbGF5PSI5MCIKCiAgc2V0X2NvbmYgQ1VSUkVOVF9B
Q0NFTEVSQVRPUl9BUk4gIiRhcm4iCiAgc2V0X2NvbmYgQ1VSUkVOVF9BQ0NFTEVSQVRPUl9OQU1F
ICIkbmFtZSIKICBzZXRfY29uZiBBQ0NFTEVSQVRPUl9OQU1FX1BSRUZJWCAiJHByZWZpeCIKICBz
ZXRfY29uZiBERUxFVEVfT0xEX0FDQ0VMRVJBVE9SICIkZGVsZXRlX29sZCIKICBzZXRfY29uZiBP
TERfREVMRVRFX0RFTEFZX1NFQ09ORFMgIiRkZWxheSIKICBzZXRfY29uZiBHQV9BV1NfUkVHSU9O
ICIkREVGQVVMVF9HQV9SRUdJT04iCgogIGVjaG8KICBsb2cgIkdsb2JhbCBBY2NlbGVyYXRvciBj
b25maWcgc2F2ZWQuIgogIGVjaG8gIiAgQ3VycmVudCBhY2NlbGVyYXRvcjogJG5hbWUiCiAgZWNo
byAiICBDdXJyZW50IElQdjRzOiAgICAgICAke2lwczotbm90IGZvdW5kfSIKICBlY2hvICIgIFJl
cGxhY2VtZW50IHByZWZpeDogICRwcmVmaXgiCiAgZWNobyAiICBEZWxldGUgb2xkOiAgICAgICAg
ICAkZGVsZXRlX29sZCIKICBlY2hvICIgIERlbGV0ZSBkZWxheTogICAgICAgICR7ZGVsYXl9cyIK
fQoKY2xvbmVfZW5kcG9pbnRfZ3JvdXBzX2Zvcl9saXN0ZW5lcigpIHsKICBsb2NhbCBvbGRfbGlz
dGVuZXJfYXJuPSIkMSIgbmV3X2xpc3RlbmVyX2Fybj0iJDIiCiAgbG9jYWwgZ3JvdXBzX2pzb24g
Y291bnQgaSBncm91cF9hcm4gZ3JvdXBfanNvbiByZWdpb24gY29uZmlncyB0cmFmZmljIGhjX3Bv
cnQgaGNfcHJvdG8gaGNfcGF0aCBoY19pbnRlcnZhbCB0aHJlc2hvbGQgcG9ydHMgYXJncwogIGdy
b3Vwc19qc29uPSIkKGF3c19jbGkgZ2xvYmFsYWNjZWxlcmF0b3IgbGlzdC1lbmRwb2ludC1ncm91
cHMgLS1saXN0ZW5lci1hcm4gIiRvbGRfbGlzdGVuZXJfYXJuIiAtLW91dHB1dCBqc29uKSIgfHwg
cmV0dXJuIDEKICBjb3VudD0iJChlY2hvICIkZ3JvdXBzX2pzb24iIHwganEgJy5FbmRwb2ludEdy
b3VwcyB8IGxlbmd0aCcpIgoKICBmb3IgKChpPTA7IGk8Y291bnQ7IGkrKykpOyBkbwogICAgZ3Jv
dXBfYXJuPSIkKGVjaG8gIiRncm91cHNfanNvbiIgfCBqcSAtciAiLkVuZHBvaW50R3JvdXBzWyRp
XS5FbmRwb2ludEdyb3VwQXJuIikiCiAgICBncm91cF9qc29uPSIkKGF3c19jbGkgZ2xvYmFsYWNj
ZWxlcmF0b3IgZGVzY3JpYmUtZW5kcG9pbnQtZ3JvdXAgLS1lbmRwb2ludC1ncm91cC1hcm4gIiRn
cm91cF9hcm4iIC0tb3V0cHV0IGpzb24pIiB8fCByZXR1cm4gMQogICAgcmVnaW9uPSIkKGVjaG8g
IiRncm91cF9qc29uIiB8IGpxIC1yICcuRW5kcG9pbnRHcm91cC5FbmRwb2ludEdyb3VwUmVnaW9u
JykiCiAgICBjb25maWdzPSIkKGVjaG8gIiRncm91cF9qc29uIiB8IGpxIC1jICdbLkVuZHBvaW50
R3JvdXAuRW5kcG9pbnREZXNjcmlwdGlvbnNbXT8gfCB7RW5kcG9pbnRJZCxXZWlnaHQsQ2xpZW50
SVBQcmVzZXJ2YXRpb25FbmFibGVkLEF0dGFjaG1lbnRBcm59IHwgd2l0aF9lbnRyaWVzKHNlbGVj
dCgudmFsdWUgIT0gbnVsbCkpXScpIgogICAgdHJhZmZpYz0iJChlY2hvICIkZ3JvdXBfanNvbiIg
fCBqcSAtciAnLkVuZHBvaW50R3JvdXAuVHJhZmZpY0RpYWxQZXJjZW50YWdlIC8vIGVtcHR5Jyki
CiAgICBoY19wb3J0PSIkKGVjaG8gIiRncm91cF9qc29uIiB8IGpxIC1yICcuRW5kcG9pbnRHcm91
cC5IZWFsdGhDaGVja1BvcnQgLy8gZW1wdHknKSIKICAgIGhjX3Byb3RvPSIkKGVjaG8gIiRncm91
cF9qc29uIiB8IGpxIC1yICcuRW5kcG9pbnRHcm91cC5IZWFsdGhDaGVja1Byb3RvY29sIC8vIGVt
cHR5JykiCiAgICBoY19wYXRoPSIkKGVjaG8gIiRncm91cF9qc29uIiB8IGpxIC1yICcuRW5kcG9p
bnRHcm91cC5IZWFsdGhDaGVja1BhdGggLy8gZW1wdHknKSIKICAgIGhjX2ludGVydmFsPSIkKGVj
aG8gIiRncm91cF9qc29uIiB8IGpxIC1yICcuRW5kcG9pbnRHcm91cC5IZWFsdGhDaGVja0ludGVy
dmFsU2Vjb25kcyAvLyBlbXB0eScpIgogICAgdGhyZXNob2xkPSIkKGVjaG8gIiRncm91cF9qc29u
IiB8IGpxIC1yICcuRW5kcG9pbnRHcm91cC5UaHJlc2hvbGRDb3VudCAvLyBlbXB0eScpIgogICAg
cG9ydHM9IiQoZWNobyAiJGdyb3VwX2pzb24iIHwganEgLWMgJy5FbmRwb2ludEdyb3VwLlBvcnRP
dmVycmlkZXMgLy8gW10nKSIKCiAgICBpbmZvICJDbG9uaW5nIGVuZHBvaW50IGdyb3VwOiAkcmVn
aW9uIgogICAgYXJncz0oZ2xvYmFsYWNjZWxlcmF0b3IgY3JlYXRlLWVuZHBvaW50LWdyb3VwIC0t
bGlzdGVuZXItYXJuICIkbmV3X2xpc3RlbmVyX2FybiIgLS1lbmRwb2ludC1ncm91cC1yZWdpb24g
IiRyZWdpb24iKQogICAgW1sgIiRjb25maWdzIiAhPSAiW10iIF1dICYmIGFyZ3MrPSgtLWVuZHBv
aW50LWNvbmZpZ3VyYXRpb25zICIkY29uZmlncyIpCiAgICBbWyAtbiAiJHRyYWZmaWMiICYmICIk
dHJhZmZpYyIgIT0gIm51bGwiICYmICIkdHJhZmZpYyIgIT0gIk5vbmUiIF1dICYmIGFyZ3MrPSgt
LXRyYWZmaWMtZGlhbC1wZXJjZW50YWdlICIkdHJhZmZpYyIpCiAgICBbWyAtbiAiJGhjX3BvcnQi
ICYmICIkaGNfcG9ydCIgIT0gIm51bGwiICYmICIkaGNfcG9ydCIgIT0gIk5vbmUiIF1dICYmIGFy
Z3MrPSgtLWhlYWx0aC1jaGVjay1wb3J0ICIkaGNfcG9ydCIpCiAgICBbWyAtbiAiJGhjX3Byb3Rv
IiAmJiAiJGhjX3Byb3RvIiAhPSAibnVsbCIgJiYgIiRoY19wcm90byIgIT0gIk5vbmUiIF1dICYm
IGFyZ3MrPSgtLWhlYWx0aC1jaGVjay1wcm90b2NvbCAiJGhjX3Byb3RvIikKICAgIFtbIC1uICIk
aGNfcGF0aCIgJiYgIiRoY19wYXRoIiAhPSAibnVsbCIgJiYgIiRoY19wYXRoIiAhPSAiTm9uZSIg
XV0gJiYgYXJncys9KC0taGVhbHRoLWNoZWNrLXBhdGggIiRoY19wYXRoIikKICAgIFtbIC1uICIk
aGNfaW50ZXJ2YWwiICYmICIkaGNfaW50ZXJ2YWwiICE9ICJudWxsIiAmJiAiJGhjX2ludGVydmFs
IiAhPSAiTm9uZSIgXV0gJiYgYXJncys9KC0taGVhbHRoLWNoZWNrLWludGVydmFsLXNlY29uZHMg
IiRoY19pbnRlcnZhbCIpCiAgICBbWyAtbiAiJHRocmVzaG9sZCIgJiYgIiR0aHJlc2hvbGQiICE9
ICJudWxsIiAmJiAiJHRocmVzaG9sZCIgIT0gIk5vbmUiIF1dICYmIGFyZ3MrPSgtLXRocmVzaG9s
ZC1jb3VudCAiJHRocmVzaG9sZCIpCiAgICBbWyAiJHBvcnRzIiAhPSAiW10iIF1dICYmIGFyZ3Mr
PSgtLXBvcnQtb3ZlcnJpZGVzICIkcG9ydHMiKQoKICAgIGF3c19jbGkgIiR7YXJnc1tAXX0iID4v
ZGV2L251bGwgfHwgeyBlcnIgIkNvdWxkIG5vdCBjbG9uZSBlbmRwb2ludCBncm91cCAkcmVnaW9u
IjsgcmV0dXJuIDE7IH0KICBkb25lCn0KCmNsb25lX3N0YW5kYXJkX2FjY2VsZXJhdG9yX2NvbmZp
ZygpIHsKICBsb2NhbCBvbGRfYXJuPSIkMSIgbmV3X2Fybj0iJDIiCiAgbG9jYWwgbGlzdGVuZXJz
X2pzb24gY291bnQgaSBvbGRfbGlzdGVuZXJfYXJuIHByb3RvY29sIGFmZmluaXR5IHBvcnRfcmFu
Z2VzIG5ld19saXN0ZW5lcl9hcm4KICBsaXN0ZW5lcnNfanNvbj0iJChhd3NfY2xpIGdsb2JhbGFj
Y2VsZXJhdG9yIGxpc3QtbGlzdGVuZXJzIC0tYWNjZWxlcmF0b3ItYXJuICIkb2xkX2FybiIgLS1v
dXRwdXQganNvbikiIHx8IHJldHVybiAxCiAgY291bnQ9IiQoZWNobyAiJGxpc3RlbmVyc19qc29u
IiB8IGpxICcuTGlzdGVuZXJzIHwgbGVuZ3RoJykiCiAgaWYgW1sgIiRjb3VudCIgLWVxIDAgXV07
IHRoZW4KICAgIGVyciAiU291cmNlIGFjY2VsZXJhdG9yIGhhcyBubyBsaXN0ZW5lcnMuIEkgd29u
J3QgY3JlYXRlIGFuIGVtcHR5IHJlcGxhY2VtZW50LiIKICAgIHJldHVybiAxCiAgZmkKCiAgZm9y
ICgoaT0wOyBpPGNvdW50OyBpKyspKTsgZG8KICAgIG9sZF9saXN0ZW5lcl9hcm49IiQoZWNobyAi
JGxpc3RlbmVyc19qc29uIiB8IGpxIC1yICIuTGlzdGVuZXJzWyRpXS5MaXN0ZW5lckFybiIpIgog
ICAgcHJvdG9jb2w9IiQoZWNobyAiJGxpc3RlbmVyc19qc29uIiB8IGpxIC1yICIuTGlzdGVuZXJz
WyRpXS5Qcm90b2NvbCIpIgogICAgYWZmaW5pdHk9IiQoZWNobyAiJGxpc3RlbmVyc19qc29uIiB8
IGpxIC1yICIuTGlzdGVuZXJzWyRpXS5DbGllbnRBZmZpbml0eSAvLyBlbXB0eSIpIgogICAgcG9y
dF9yYW5nZXM9IiQoZWNobyAiJGxpc3RlbmVyc19qc29uIiB8IGpxIC1jICIuTGlzdGVuZXJzWyRp
XS5Qb3J0UmFuZ2VzIikiCgogICAgaW5mbyAiQ2xvbmluZyBsaXN0ZW5lcjogJHByb3RvY29sICRw
b3J0X3JhbmdlcyIKICAgIGxvY2FsIGFyZ3M9KGdsb2JhbGFjY2VsZXJhdG9yIGNyZWF0ZS1saXN0
ZW5lciAtLWFjY2VsZXJhdG9yLWFybiAiJG5ld19hcm4iIC0tcG9ydC1yYW5nZXMgIiRwb3J0X3Jh
bmdlcyIgLS1wcm90b2NvbCAiJHByb3RvY29sIikKICAgIFtbIC1uICIkYWZmaW5pdHkiICYmICIk
YWZmaW5pdHkiICE9ICJudWxsIiAmJiAiJGFmZmluaXR5IiAhPSAiTm9uZSIgXV0gJiYgYXJncys9
KC0tY2xpZW50LWFmZmluaXR5ICIkYWZmaW5pdHkiKQogICAgbmV3X2xpc3RlbmVyX2Fybj0iJChh
d3NfY2xpICIke2FyZ3NbQF19IiAtLXF1ZXJ5ICdMaXN0ZW5lci5MaXN0ZW5lckFybicgLS1vdXRw
dXQgdGV4dCkiIHx8IHsgZXJyICJDb3VsZCBub3QgY2xvbmUgbGlzdGVuZXIuIjsgcmV0dXJuIDE7
IH0KICAgIFtbIC16ICIkbmV3X2xpc3RlbmVyX2FybiIgfHwgIiRuZXdfbGlzdGVuZXJfYXJuIiA9
PSAiTm9uZSIgXV0gJiYgeyBlcnIgIkNvdWxkIG5vdCByZWFkIG5ldyBsaXN0ZW5lciBBUk4uIjsg
cmV0dXJuIDE7IH0KCiAgICBjbG9uZV9lbmRwb2ludF9ncm91cHNfZm9yX2xpc3RlbmVyICIkb2xk
X2xpc3RlbmVyX2FybiIgIiRuZXdfbGlzdGVuZXJfYXJuIiB8fCByZXR1cm4gMQogIGRvbmUKfQoK
Y3JlYXRlX3JlcGxhY2VtZW50X2FjY2VsZXJhdG9yKCkgewogIGxvY2FsIG9sZF9hcm49IiQxIiBv
bGRfbmFtZSBwcmVmaXggc3RhbXAgbmV3X25hbWUganNvbiBuZXdfYXJuIGlwcwogIGxvYWRfY29u
ZmlnCiAgb2xkX25hbWU9IiQoZ2V0X2FjY2VsZXJhdG9yX25hbWUgIiRvbGRfYXJuIikiCiAgcHJl
Zml4PSIke0FDQ0VMRVJBVE9SX05BTUVfUFJFRklYOi0kKHNhbml0aXplX25hbWUgIiR7b2xkX25h
bWU6LSRERUZBVUxUX0FDQ0VMRVJBVE9SX1BSRUZJWH0tcm90Iil9IgogIHN0YW1wPSIkKGRhdGUg
KyVZJW0lZCVIJU0lUykiCiAgbmV3X25hbWU9IiQoc2FuaXRpemVfbmFtZSAiJHByZWZpeC0kc3Rh
bXAiKSIKCiAgaW5mbyAiQ3JlYXRpbmcgcmVwbGFjZW1lbnQgR2xvYmFsIEFjY2VsZXJhdG9yOiAk
bmV3X25hbWUiCiAganNvbj0iJChhd3NfY2xpIGdsb2JhbGFjY2VsZXJhdG9yIGNyZWF0ZS1hY2Nl
bGVyYXRvciAtLW5hbWUgIiRuZXdfbmFtZSIgLS1pcC1hZGRyZXNzLXR5cGUgSVBWNCAtLWVuYWJs
ZWQgLS1vdXRwdXQganNvbikiIHx8IHsgZXJyICJDb3VsZCBub3QgY3JlYXRlIHJlcGxhY2VtZW50
IGFjY2VsZXJhdG9yLiBDaGVjayBxdW90YSwgYmlsbGluZywgYW5kIHBlcm1pc3Npb25zLiI7IHJl
dHVybiAxOyB9CiAgbmV3X2Fybj0iJChlY2hvICIkanNvbiIgfCBqcSAtciAnLkFjY2VsZXJhdG9y
LkFjY2VsZXJhdG9yQXJuIC8vIGVtcHR5JykiCiAgW1sgLXogIiRuZXdfYXJuIiBdXSAmJiB7IGVy
ciAiQ291bGQgbm90IHJlYWQgbmV3IGFjY2VsZXJhdG9yIEFSTi4iOyBlY2hvICIkanNvbiIgfCBq
cSAuIDI+L2Rldi9udWxsIHx8IGVjaG8gIiRqc29uIjsgcmV0dXJuIDE7IH0KCiAgaWYgISB3YWl0
X2FjY2VsZXJhdG9yX2RlcGxveWVkICIkbmV3X2FybiIgIm5ldyBhY2NlbGVyYXRvciBzaGVsbCI7
IHRoZW4KICAgIGRlbGV0ZV9hY2NlbGVyYXRvcl9zYWZlbHkgIiRuZXdfYXJuIiAwCiAgICByZXR1
cm4gMQogIGZpCiAgaWYgISBjbG9uZV9zdGFuZGFyZF9hY2NlbGVyYXRvcl9jb25maWcgIiRvbGRf
YXJuIiAiJG5ld19hcm4iOyB0aGVuCiAgICBkZWxldGVfYWNjZWxlcmF0b3Jfc2FmZWx5ICIkbmV3
X2FybiIgMAogICAgcmV0dXJuIDEKICBmaQogIGlmICEgd2FpdF9hY2NlbGVyYXRvcl9kZXBsb3ll
ZCAiJG5ld19hcm4iICJuZXcgYWNjZWxlcmF0b3IiOyB0aGVuCiAgICBkZWxldGVfYWNjZWxlcmF0
b3Jfc2FmZWx5ICIkbmV3X2FybiIgMAogICAgcmV0dXJuIDEKICBmaQoKICBpcHM9IiQoZ2V0X2Fj
Y2VsZXJhdG9yX2lwcyAiJG5ld19hcm4iIHwgcGFzdGUgLXNkICcsJyAtKSIKICBpZiBbWyAiJChl
Y2hvICIkaXBzIiB8IHRyICcsJyAnXG4nIHwgZ3JlcCAtYyAnXlswLTldJykiIC1sdCAyIF1dOyB0
aGVuCiAgICBlcnIgIk5ldyBhY2NlbGVyYXRvciBkaWQgbm90IHJldHVybiB0d28gSVB2NCBhZGRy
ZXNzZXMuIEdvdDogJHtpcHM6LW5vbmV9IgogICAgZGVsZXRlX2FjY2VsZXJhdG9yX3NhZmVseSAi
JG5ld19hcm4iIDAKICAgIHJldHVybiAxCiAgZmkKCiAgZWNobyAiJG5ld19hcm4iCn0KCmRlbGV0
ZV9hbGxfbGlzdGVuZXJfdHJlZSgpIHsKICBsb2NhbCBhcm49IiQxIiBsaXN0ZW5lcnNfanNvbiBs
Y291bnQgaSBsaXN0ZW5lcl9hcm4gZ3JvdXBzX2pzb24gZ2NvdW50IGogZ3JvdXBfYXJuCiAgbGlz
dGVuZXJzX2pzb249IiQoYXdzX2NsaSBnbG9iYWxhY2NlbGVyYXRvciBsaXN0LWxpc3RlbmVycyAt
LWFjY2VsZXJhdG9yLWFybiAiJGFybiIgLS1vdXRwdXQganNvbiAyPi9kZXYvbnVsbCB8fCBlY2hv
ICd7Ikxpc3RlbmVycyI6W10gfScpIgogIGxjb3VudD0iJChlY2hvICIkbGlzdGVuZXJzX2pzb24i
IHwganEgJy5MaXN0ZW5lcnMgfCBsZW5ndGgnIDI+L2Rldi9udWxsIHx8IGVjaG8gMCkiCgogIGZv
ciAoKGk9MDsgaTxsY291bnQ7IGkrKykpOyBkbwogICAgbGlzdGVuZXJfYXJuPSIkKGVjaG8gIiRs
aXN0ZW5lcnNfanNvbiIgfCBqcSAtciAiLkxpc3RlbmVyc1skaV0uTGlzdGVuZXJBcm4iKSIKICAg
IGdyb3Vwc19qc29uPSIkKGF3c19jbGkgZ2xvYmFsYWNjZWxlcmF0b3IgbGlzdC1lbmRwb2ludC1n
cm91cHMgLS1saXN0ZW5lci1hcm4gIiRsaXN0ZW5lcl9hcm4iIC0tb3V0cHV0IGpzb24gMj4vZGV2
L251bGwgfHwgZWNobyAneyJFbmRwb2ludEdyb3VwcyI6W10gfScpIgogICAgZ2NvdW50PSIkKGVj
aG8gIiRncm91cHNfanNvbiIgfCBqcSAnLkVuZHBvaW50R3JvdXBzIHwgbGVuZ3RoJyAyPi9kZXYv
bnVsbCB8fCBlY2hvIDApIgogICAgZm9yICgoaj0wOyBqPGdjb3VudDsgaisrKSk7IGRvCiAgICAg
IGdyb3VwX2Fybj0iJChlY2hvICIkZ3JvdXBzX2pzb24iIHwganEgLXIgIi5FbmRwb2ludEdyb3Vw
c1skal0uRW5kcG9pbnRHcm91cEFybiIpIgogICAgICBpbmZvICJEZWxldGluZyBlbmRwb2ludCBn
cm91cDogJGdyb3VwX2FybiIKICAgICAgYXdzX2NsaSBnbG9iYWxhY2NlbGVyYXRvciBkZWxldGUt
ZW5kcG9pbnQtZ3JvdXAgLS1lbmRwb2ludC1ncm91cC1hcm4gIiRncm91cF9hcm4iID4vZGV2L251
bGwgMj4mMSB8fCB3YXJuICJDb3VsZCBub3QgZGVsZXRlIGVuZHBvaW50IGdyb3VwOiAkZ3JvdXBf
YXJuIgogICAgZG9uZQogICAgaW5mbyAiRGVsZXRpbmcgbGlzdGVuZXI6ICRsaXN0ZW5lcl9hcm4i
CiAgICBhd3NfY2xpIGdsb2JhbGFjY2VsZXJhdG9yIGRlbGV0ZS1saXN0ZW5lciAtLWxpc3RlbmVy
LWFybiAiJGxpc3RlbmVyX2FybiIgPi9kZXYvbnVsbCAyPiYxIHx8IHdhcm4gIkNvdWxkIG5vdCBk
ZWxldGUgbGlzdGVuZXI6ICRsaXN0ZW5lcl9hcm4iCiAgZG9uZQp9CgpkZWxldGVfYWNjZWxlcmF0
b3Jfc2FmZWx5KCkgewogIGxvY2FsIGFybj0iJDEiIGRlbGF5PSIkezI6LTB9IiBuYW1lCiAgW1sg
LXogIiRhcm4iIHx8ICIkYXJuIiA9PSAiTm9uZSIgXV0gJiYgcmV0dXJuIDAKICBuYW1lPSIkKGdl
dF9hY2NlbGVyYXRvcl9uYW1lICIkYXJuIikiCiAgW1sgLXogIiRuYW1lIiBdXSAmJiB7IHdhcm4g
IkFjY2VsZXJhdG9yIGFscmVhZHkgZ29uZTogJGFybiI7IHJldHVybiAwOyB9CgogIGlmIFtbICIk
ZGVsYXkiID1+IF5bMC05XSskICYmICIkZGVsYXkiIC1ndCAwIF1dOyB0aGVuCiAgICBpbmZvICJX
YWl0aW5nICR7ZGVsYXl9cyBiZWZvcmUgZGVsZXRpbmcgb2xkIGFjY2VsZXJhdG9yLCB0byBnaXZl
IEROUyBjYWNoZXMgdGltZSB0byBtb3ZlLiIKICAgIHNsZWVwICIkZGVsYXkiCiAgZmkKCiAgd2Fy
biAiRGVsZXRpbmcgb2xkIEdsb2JhbCBBY2NlbGVyYXRvcjogJG5hbWUiCiAgZGVsZXRlX2FsbF9s
aXN0ZW5lcl90cmVlICIkYXJuIgogIHdhaXRfYWNjZWxlcmF0b3JfZGVwbG95ZWQgIiRhcm4iICJh
Y2NlbGVyYXRvciBhZnRlciBsaXN0ZW5lciBjbGVhbnVwIiB8fCB0cnVlCiAgaW5mbyAiRGlzYWJs
aW5nIGFjY2VsZXJhdG9yIGJlZm9yZSBkZWxldGlvbi4uLiIKICBhd3NfY2xpIGdsb2JhbGFjY2Vs
ZXJhdG9yIHVwZGF0ZS1hY2NlbGVyYXRvciAtLWFjY2VsZXJhdG9yLWFybiAiJGFybiIgLS1uby1l
bmFibGVkID4vZGV2L251bGwgMj4mMSB8fCB3YXJuICJDb3VsZCBub3QgZGlzYWJsZSBhY2NlbGVy
YXRvciwgbWF5YmUgYWxyZWFkeSBkaXNhYmxlZCBvciBzdGlsbCB1cGRhdGluZy4iCiAgd2FpdF9h
Y2NlbGVyYXRvcl9kZXBsb3llZCAiJGFybiIgIm9sZCBhY2NlbGVyYXRvciBhZnRlciBkaXNhYmxl
IiB8fCB0cnVlCiAgaWYgYXdzX2NsaSBnbG9iYWxhY2NlbGVyYXRvciBkZWxldGUtYWNjZWxlcmF0
b3IgLS1hY2NlbGVyYXRvci1hcm4gIiRhcm4iID4vZGV2L251bGwgMj4mMTsgdGhlbgogICAgbG9n
ICJEZWxldGVkIG9sZCBhY2NlbGVyYXRvcjogJG5hbWUiCiAgZWxzZQogICAgd2FybiAiQ291bGQg
bm90IGRlbGV0ZSBvbGQgYWNjZWxlcmF0b3IuIENoZWNrIGl0IG1hbnVhbGx5IGluIEFXUyB0byBh
dm9pZCBleHRyYSBjaGFyZ2VzLiIKICBmaQp9CgpjZl9yZXF1ZXN0KCkgewogIGxvY2FsIG1ldGhv
ZD0iJDEiIGVuZHBvaW50PSIkMiIgZGF0YT0iJHszOi19IgogIGlmIFtbIC1uICIkZGF0YSIgXV07
IHRoZW4KICAgIGN1cmwgLXNTIC1YICIkbWV0aG9kIiAiaHR0cHM6Ly9hcGkuY2xvdWRmbGFyZS5j
b20vY2xpZW50L3Y0JGVuZHBvaW50IiBcCiAgICAgIC1IICJBdXRob3JpemF0aW9uOiBCZWFyZXIg
JENGX0FQSV9UT0tFTiIgXAogICAgICAtSCAiQ29udGVudC1UeXBlOiBhcHBsaWNhdGlvbi9qc29u
IiBcCiAgICAgIC0tZGF0YSAiJGRhdGEiCiAgZWxzZQogICAgY3VybCAtc1MgLVggIiRtZXRob2Qi
ICJodHRwczovL2FwaS5jbG91ZGZsYXJlLmNvbS9jbGllbnQvdjQkZW5kcG9pbnQiIFwKICAgICAg
LUggIkF1dGhvcml6YXRpb246IEJlYXJlciAkQ0ZfQVBJX1RPS0VOIiBcCiAgICAgIC1IICJDb250
ZW50LVR5cGU6IGFwcGxpY2F0aW9uL2pzb24iCiAgZmkKfQoKY2ZfY3JlYXRlX2FfcmVjb3JkKCkg
ewogIGxvY2FsIG5hbWU9IiQxIiBpcD0iJDIiIHR0bD0iJHtDRl9UVEw6LTYwfSIgcmVzcG9uc2Ug
ZGF0YSByZWNvcmRfaWQKICBkYXRhPSIkKGpxIC1uIFwKICAgIC0tYXJnIHR5cGUgIkEiIFwKICAg
IC0tYXJnIG5hbWUgIiRuYW1lIiBcCiAgICAtLWFyZyBjb250ZW50ICIkaXAiIFwKICAgIC0tYXJn
anNvbiB0dGwgIiR0dGwiIFwKICAgIC0tYXJnanNvbiBwcm94aWVkIGZhbHNlIFwKICAgICd7dHlw
ZTokdHlwZSxuYW1lOiRuYW1lLGNvbnRlbnQ6JGNvbnRlbnQsdHRsOiR0dGwscHJveGllZDokcHJv
eGllZH0nKSIKICByZXNwb25zZT0iJChjZl9yZXF1ZXN0IFBPU1QgIi96b25lcy8kQ0ZfWk9ORV9J
RC9kbnNfcmVjb3JkcyIgIiRkYXRhIikiCiAgaWYgW1sgIiQoZWNobyAiJHJlc3BvbnNlIiB8IGpx
IC1yICcuc3VjY2VzcyAvLyBmYWxzZScpIiAhPSAidHJ1ZSIgXV07IHRoZW4KICAgIGVyciAiQ2xv
dWRmbGFyZSBjb3VsZCBub3QgY3JlYXRlIEEgcmVjb3JkOiIKICAgIGVjaG8gIiRyZXNwb25zZSIg
fCBqcSAuIDI+L2Rldi9udWxsIHx8IGVjaG8gIiRyZXNwb25zZSIKICAgIHJldHVybiAxCiAgZmkK
ICByZWNvcmRfaWQ9IiQoZWNobyAiJHJlc3BvbnNlIiB8IGpxIC1yICcucmVzdWx0LmlkJykiCiAg
ZWNobyAiJHJlY29yZF9pZCIKfQoKY2xvdWRmbGFyZV91cGRhdGVfb25lX3JlY29yZCgpIHsKICBs
b2NhbCByZWNvcmRfaWQ9IiQxIiBpcD0iJDIiIG5hbWU9IiR7U1VCRE9NQUlOOi19IiB0dGw9IiR7
Q0ZfVFRMOi02MH0iIGRhdGEgcmVzcG9uc2UKICBkYXRhPSIkKGpxIC1uIFwKICAgIC0tYXJnIHR5
cGUgIkEiIFwKICAgIC0tYXJnIG5hbWUgIiRuYW1lIiBcCiAgICAtLWFyZyBjb250ZW50ICIkaXAi
IFwKICAgIC0tYXJnanNvbiB0dGwgIiR0dGwiIFwKICAgIC0tYXJnanNvbiBwcm94aWVkIGZhbHNl
IFwKICAgICd7dHlwZTokdHlwZSxuYW1lOiRuYW1lLGNvbnRlbnQ6JGNvbnRlbnQsdHRsOiR0dGws
cHJveGllZDokcHJveGllZH0nKSIKICByZXNwb25zZT0iJChjZl9yZXF1ZXN0IFBBVENIICIvem9u
ZXMvJENGX1pPTkVfSUQvZG5zX3JlY29yZHMvJHJlY29yZF9pZCIgIiRkYXRhIikiCiAgaWYgW1sg
IiQoZWNobyAiJHJlc3BvbnNlIiB8IGpxIC1yICcuc3VjY2VzcyAvLyBmYWxzZScgMj4vZGV2L251
bGwpIiAhPSAidHJ1ZSIgXV07IHRoZW4KICAgIGVyciAiQ2xvdWRmbGFyZSB1cGRhdGUgZmFpbGVk
IGZvciByZWNvcmQgJHJlY29yZF9pZCAtPiAkaXA6IgogICAgZWNobyAiJHJlc3BvbnNlIiB8IGpx
IC4gMj4vZGV2L251bGwgfHwgZWNobyAiJHJlc3BvbnNlIgogICAgcmV0dXJuIDEKICBmaQp9Cgpj
bG91ZGZsYXJlX3VwZGF0ZV90d29fcmVjb3JkcygpIHsKICBsb2NhbCBpcDE9IiQxIiBpcDI9IiQy
IgogIGxvYWRfY29uZmlnCiAgbWlzc2luZ19jb25maWcgQ0ZfQVBJX1RPS0VOIENGX1pPTkVfSUQg
Q0ZfUkVDT1JEX0lEXzEgQ0ZfUkVDT1JEX0lEXzIgU1VCRE9NQUlOIHx8IHJldHVybiAxCiAgW1sg
LXogIiRpcDEiIHx8IC16ICIkaXAyIiBdXSAmJiB7IGVyciAiTmVlZCB0d28gSVB2NCBhZGRyZXNz
ZXMgdG8gdXBkYXRlIENsb3VkZmxhcmUuIjsgcmV0dXJuIDE7IH0KICBpbmZvICJVcGRhdGluZyBD
bG91ZGZsYXJlIEEgcmVjb3JkczogJFNVQkRPTUFJTiAtPiAkaXAxLCAkaXAyIgogIGNsb3VkZmxh
cmVfdXBkYXRlX29uZV9yZWNvcmQgIiRDRl9SRUNPUkRfSURfMSIgIiRpcDEiIHx8IHJldHVybiAx
CiAgY2xvdWRmbGFyZV91cGRhdGVfb25lX3JlY29yZCAiJENGX1JFQ09SRF9JRF8yIiAiJGlwMiIg
fHwgcmV0dXJuIDEKICBsb2cgIkNsb3VkZmxhcmUgdXBkYXRlZDogJFNVQkRPTUFJTiBoYXMgdHdv
IEEgcmVjb3JkcyAoJGlwMSwgJGlwMikiCn0KCmNsb3VkZmxhcmVfc2V0dXAoKSB7CiAgbG9hZF9j
b25maWcKICBsb2NhbCB0b2tlbiBkb21haW4gc3ViZG9tYWluIHpvbmVfanNvbiB6b25lX2lkIHR0
bCByZWNvcmRfanNvbiBjb3VudCBpZDEgaWQyIGlwMSBpcDIgY3VycmVudF9pcHMgcmVzcG9uc2UK
CiAgZWNobwogIGVjaG8gIiR7Qk9MRH1DbG91ZGZsYXJlIHNldHVwJHtSRVNFVH0iCiAgZWNobyAi
VG9rZW4gcGVybWlzc2lvbiBuZWVkZWQ6IFpvbmU6RE5TOkVkaXQgYW5kIFpvbmU6Wm9uZTpSZWFk
IGZvciB5b3VyIGRvbWFpbi4iCiAgZWNobyAiVGhpcyBjcmVhdGVzL3VwZGF0ZXMgdHdvIEROUy1v
bmx5IEEgcmVjb3JkcyB3aXRoIHRoZSBzYW1lIHN1YmRvbWFpbiBuYW1lLiIKCiAgaWYgW1sgLW4g
IiR7Q0ZfQVBJX1RPS0VOOi19IiBdXTsgdGhlbgogICAgaWYgYXNrX3llc19ubyAiS2VlcCBleGlz
dGluZyBDbG91ZGZsYXJlIHRva2VuICQobWFzayAiJENGX0FQSV9UT0tFTiIpIiAieSI7IHRoZW4K
ICAgICAgdG9rZW49IiRDRl9BUElfVE9LRU4iCiAgICBlbHNlCiAgICAgIHRva2VuPSIkKGFza19z
ZWNyZXQgIlBhc3RlIENsb3VkZmxhcmUgQVBJIHRva2VuIikiCiAgICBmaQogIGVsc2UKICAgIHRv
a2VuPSIkKGFza19zZWNyZXQgIlBhc3RlIENsb3VkZmxhcmUgQVBJIHRva2VuIikiCiAgZmkKICBb
WyAteiAiJHRva2VuIiBdXSAmJiB7IGVyciAiQ2xvdWRmbGFyZSB0b2tlbiBjYW5ub3QgYmUgZW1w
dHkuIjsgcmV0dXJuIDE7IH0KICBzZXRfY29uZiBDRl9BUElfVE9LRU4gIiR0b2tlbiIKICBDRl9B
UElfVE9LRU49IiR0b2tlbiIKCiAgZG9tYWluPSIkKGFzayAiUm9vdCBkb21haW4gLyB6b25lIG5h
bWUiICIke0RPTUFJTjotZXhhbXBsZS5jb219IikiCiAgW1sgIiRkb21haW4iID09ICJleGFtcGxl
LmNvbSIgfHwgLXogIiRkb21haW4iIF1dICYmIHsgZXJyICJQbGVhc2UgZW50ZXIgeW91ciByZWFs
IHJvb3QgZG9tYWluLCBsaWtlIHlvdXJkb21haW4uY29tIjsgcmV0dXJuIDE7IH0KICBzZXRfY29u
ZiBET01BSU4gIiRkb21haW4iCiAgRE9NQUlOPSIkZG9tYWluIgoKICB6b25lX2pzb249IiQoY2Zf
cmVxdWVzdCBHRVQgIi96b25lcz9uYW1lPSRET01BSU4iKSIKICB6b25lX2lkPSIkKGVjaG8gIiR6
b25lX2pzb24iIHwganEgLXIgJy5yZXN1bHRbMF0uaWQgLy8gZW1wdHknIDI+L2Rldi9udWxsKSIK
ICBpZiBbWyAteiAiJHpvbmVfaWQiIF1dOyB0aGVuCiAgICBlcnIgIkNvdWxkIG5vdCBmaW5kIENs
b3VkZmxhcmUgem9uZSBmb3IgJERPTUFJTi4gQVBJIHJlc3BvbnNlOiIKICAgIGVjaG8gIiR6b25l
X2pzb24iIHwganEgLiAyPi9kZXYvbnVsbCB8fCBlY2hvICIkem9uZV9qc29uIgogICAgcmV0dXJu
IDEKICBmaQogIHNldF9jb25mIENGX1pPTkVfSUQgIiR6b25lX2lkIgogIENGX1pPTkVfSUQ9IiR6
b25lX2lkIgoKICBzdWJkb21haW49IiQoYXNrICJGdWxsIHN1YmRvbWFpbiB0byBwb2ludCB0byBH
bG9iYWwgQWNjZWxlcmF0b3IiICIke1NVQkRPTUFJTjotZ2EuJERPTUFJTn0iKSIKICBbWyAteiAi
JHN1YmRvbWFpbiIgXV0gJiYgeyBlcnIgIlN1YmRvbWFpbiBjYW5ub3QgYmUgZW1wdHkuIjsgcmV0
dXJuIDE7IH0KICBzZXRfY29uZiBTVUJET01BSU4gIiRzdWJkb21haW4iCiAgU1VCRE9NQUlOPSIk
c3ViZG9tYWluIgoKICB0dGw9IiQoYXNrICJDbG91ZGZsYXJlIFRUTCBzZWNvbmRzOyB1c2UgNjAg
Zm9yIGZhc3QgRE5TLW9ubHkgcm90YXRpb24iICIke0NGX1RUTDotNjB9IikiCiAgW1sgIiR0dGwi
ID1+IF5bMC05XSskIF1dIHx8IHR0bD0iNjAiCiAgc2V0X2NvbmYgQ0ZfVFRMICIkdHRsIgogIENG
X1RUTD0iJHR0bCIKCiAgY3VycmVudF9pcHM9IiIKICBpZiBbWyAtbiAiJHtDVVJSRU5UX0FDQ0VM
RVJBVE9SX0FSTjotfSIgXV07IHRoZW4KICAgIGN1cnJlbnRfaXBzPSIkKGdldF9hY2NlbGVyYXRv
cl9pcHMgIiRDVVJSRU5UX0FDQ0VMRVJBVE9SX0FSTiIpIgogIGZpCiAgaXAxPSIkKGVjaG8gIiRj
dXJyZW50X2lwcyIgfCBzZWQgLW4gJzFwJykiCiAgaXAyPSIkKGVjaG8gIiRjdXJyZW50X2lwcyIg
fCBzZWQgLW4gJzJwJykiCgogIHJlY29yZF9qc29uPSIkKGNmX3JlcXVlc3QgR0VUICIvem9uZXMv
JENGX1pPTkVfSUQvZG5zX3JlY29yZHM/dHlwZT1BJm5hbWU9JFNVQkRPTUFJTiIpIgogIGNvdW50
PSIkKGVjaG8gIiRyZWNvcmRfanNvbiIgfCBqcSAnLnJlc3VsdCB8IGxlbmd0aCcgMj4vZGV2L251
bGwgfHwgZWNobyAwKSIKCiAgaWYgW1sgIiRjb3VudCIgLWdlIDIgXV07IHRoZW4KICAgIGlkMT0i
JChlY2hvICIkcmVjb3JkX2pzb24iIHwganEgLXIgJy5yZXN1bHRbMF0uaWQnKSIKICAgIGlkMj0i
JChlY2hvICIkcmVjb3JkX2pzb24iIHwganEgLXIgJy5yZXN1bHRbMV0uaWQnKSIKICAgIFtbICIk
Y291bnQiIC1ndCAyIF1dICYmIHdhcm4gIkZvdW5kICRjb3VudCBBIHJlY29yZHMgZm9yICRTVUJE
T01BSU4uIFRoaXMgdG9vbCB3aWxsIG1hbmFnZSB0aGUgZmlyc3QgdHdvIG9ubHkuIgogICAgc2V0
X2NvbmYgQ0ZfUkVDT1JEX0lEXzEgIiRpZDEiCiAgICBzZXRfY29uZiBDRl9SRUNPUkRfSURfMiAi
JGlkMiIKICAgIGxvZyAiRm91bmQgdHdvIGV4aXN0aW5nIENsb3VkZmxhcmUgQSByZWNvcmRzLiIK
ICBlbGlmIFtbICIkY291bnQiIC1lcSAxIF1dOyB0aGVuCiAgICBpZDE9IiQoZWNobyAiJHJlY29y
ZF9qc29uIiB8IGpxIC1yICcucmVzdWx0WzBdLmlkJykiCiAgICBbWyAteiAiJGlwMiIgXV0gJiYg
aXAyPSIkKGFzayAiU2Vjb25kIGluaXRpYWwgSVB2NCBmb3IgbmV3IHNlY29uZCBBIHJlY29yZCIg
IiIpIgogICAgW1sgLXogIiRpcDIiIF1dICYmIHsgZXJyICJOZWVkIGEgc2Vjb25kIElQdjQgdG8g
Y3JlYXRlIHRoZSBzZWNvbmQgQSByZWNvcmQuIjsgcmV0dXJuIDE7IH0KICAgIGlkMj0iJChjZl9j
cmVhdGVfYV9yZWNvcmQgIiRTVUJET01BSU4iICIkaXAyIikiIHx8IHJldHVybiAxCiAgICBzZXRf
Y29uZiBDRl9SRUNPUkRfSURfMSAiJGlkMSIKICAgIHNldF9jb25mIENGX1JFQ09SRF9JRF8yICIk
aWQyIgogICAgbG9nICJGb3VuZCBvbmUgQSByZWNvcmQgYW5kIGNyZWF0ZWQgdGhlIHNlY29uZCBv
bmUuIgogIGVsc2UKICAgIFtbIC16ICIkaXAxIiBdXSAmJiBpcDE9IiQoYXNrICJJbml0aWFsIElQ
djQgIzEgZm9yIG5ldyBBIHJlY29yZCIgIiIpIgogICAgW1sgLXogIiRpcDIiIF1dICYmIGlwMj0i
JChhc2sgIkluaXRpYWwgSVB2NCAjMiBmb3IgbmV3IEEgcmVjb3JkIiAiIikiCiAgICBbWyAteiAi
JGlwMSIgfHwgLXogIiRpcDIiIF1dICYmIHsgZXJyICJOZWVkIHR3byBpbml0aWFsIElQdjQgYWRk
cmVzc2VzLiI7IHJldHVybiAxOyB9CiAgICBpZDE9IiQoY2ZfY3JlYXRlX2FfcmVjb3JkICIkU1VC
RE9NQUlOIiAiJGlwMSIpIiB8fCByZXR1cm4gMQogICAgaWQyPSIkKGNmX2NyZWF0ZV9hX3JlY29y
ZCAiJFNVQkRPTUFJTiIgIiRpcDIiKSIgfHwgcmV0dXJuIDEKICAgIHNldF9jb25mIENGX1JFQ09S
RF9JRF8xICIkaWQxIgogICAgc2V0X2NvbmYgQ0ZfUkVDT1JEX0lEXzIgIiRpZDIiCiAgICBsb2cg
IkNyZWF0ZWQgdHdvIEEgcmVjb3Jkcy4iCiAgZmkKCiAgIyBNYWtlIHN1cmUgdGhlIHR3byBtYW5h
Z2VkIHJlY29yZHMgbWF0Y2ggdGhlIGN1cnJlbnQgYWNjZWxlcmF0b3IgcmlnaHQgbm93LgogIGlm
IFtbIC1uICIkaXAxIiAmJiAtbiAiJGlwMiIgXV07IHRoZW4KICAgIGNsb3VkZmxhcmVfdXBkYXRl
X3R3b19yZWNvcmRzICIkaXAxIiAiJGlwMiIgfHwgcmV0dXJuIDEKICBmaQoKICBsb2cgIkNsb3Vk
ZmxhcmUgY29uZmlnIHNhdmVkLiIKfQoKdmVyaWZ5X2N1cnJlbnRfdGFyZ2V0KCkgewogIGxvYWRf
Y29uZmlnCiAgbWlzc2luZ19jb25maWcgQ1VSUkVOVF9BQ0NFTEVSQVRPUl9BUk4gfHwgcmV0dXJu
IDEKICBpZiAhIGF3c19jbGkgc3RzIGdldC1jYWxsZXItaWRlbnRpdHkgPi9kZXYvbnVsbCAyPiYx
OyB0aGVuCiAgICBlcnIgIkFXUyBDTEkgaXMgbm90IGF1dGhlbnRpY2F0ZWQgZm9yIHJvb3Qvc3lz
dGVtZC4gUnVuIEFXUyBhdXRoL2Rpc2NvdmVyeSBmaXJzdC4iCiAgICByZXR1cm4gMQogIGZpCiAg
bG9jYWwganNvbiBuYW1lIHN0YXR1cyBlbmFibGVkIGlwcyBsY291bnQKICBqc29uPSIkKGdldF9h
Y2NlbGVyYXRvcl9qc29uICIkQ1VSUkVOVF9BQ0NFTEVSQVRPUl9BUk4iKSIKICBuYW1lPSIkKGVj
aG8gIiRqc29uIiB8IGpxIC1yICcuQWNjZWxlcmF0b3IuTmFtZSAvLyBlbXB0eScpIgogIFtbIC16
ICIkbmFtZSIgXV0gJiYgeyBlcnIgIkNvbmZpZ3VyZWQgYWNjZWxlcmF0b3Igd2FzIG5vdCBmb3Vu
ZC4gUnVuIGRpc2NvdmVyeSBhZ2Fpbi4iOyByZXR1cm4gMTsgfQogIHN0YXR1cz0iJChlY2hvICIk
anNvbiIgfCBqcSAtciAnLkFjY2VsZXJhdG9yLlN0YXR1cyAvLyBlbXB0eScpIgogIGVuYWJsZWQ9
IiQoZWNobyAiJGpzb24iIHwganEgLXIgJy5BY2NlbGVyYXRvci5FbmFibGVkIC8vIGVtcHR5Jyki
CiAgaXBzPSIkKGdldF9hY2NlbGVyYXRvcl9pcHMgIiRDVVJSRU5UX0FDQ0VMRVJBVE9SX0FSTiIg
fCBwYXN0ZSAtc2QgJywnIC0pIgogIGxjb3VudD0iJChhd3NfY2xpIGdsb2JhbGFjY2VsZXJhdG9y
IGxpc3QtbGlzdGVuZXJzIC0tYWNjZWxlcmF0b3ItYXJuICIkQ1VSUkVOVF9BQ0NFTEVSQVRPUl9B
Uk4iIC0tcXVlcnkgJ2xlbmd0aChMaXN0ZW5lcnMpJyAtLW91dHB1dCB0ZXh0IDI+L2Rldi9udWxs
IHx8IGVjaG8gMCkiCgogIGVjaG8KICBlY2hvICIke0JPTER9Q3VycmVudCBHbG9iYWwgQWNjZWxl
cmF0b3IgdGFyZ2V0JHtSRVNFVH0iCiAgZWNobyAiICBOYW1lOiAgICAgICRuYW1lIgogIGVjaG8g
IiAgU3RhdHVzOiAgICAkc3RhdHVzIgogIGVjaG8gIiAgRW5hYmxlZDogICAkZW5hYmxlZCIKICBl
Y2hvICIgIElQdjRzOiAgICAgJHtpcHM6LW5vdCBmb3VuZH0iCiAgZWNobyAiICBMaXN0ZW5lcnM6
ICRsY291bnQiCgogIFtbICIkbGNvdW50IiA9PSAiMCIgfHwgIiRsY291bnQiID09ICJOb25lIiBd
XSAmJiB7IGVyciAiQ3VycmVudCBhY2NlbGVyYXRvciBoYXMgbm8gbGlzdGVuZXJzOyBub3RoaW5n
IHRvIGNsb25lLiI7IHJldHVybiAxOyB9Cn0KCnJlZnJlc2hfaXAoKSB7CiAgUVVJRVQ9IiR7UVVJ
RVQ6LTB9IgogIGxvYWRfY29uZmlnCiAgbWlzc2luZ19jb25maWcgQ1VSUkVOVF9BQ0NFTEVSQVRP
Ul9BUk4gQUNDRUxFUkFUT1JfTkFNRV9QUkVGSVggQ0ZfQVBJX1RPS0VOIENGX1pPTkVfSUQgQ0Zf
UkVDT1JEX0lEXzEgQ0ZfUkVDT1JEX0lEXzIgU1VCRE9NQUlOIHx8IHJldHVybiAxCgogIGlmICEg
YXdzX2NsaSBzdHMgZ2V0LWNhbGxlci1pZGVudGl0eSA+L2Rldi9udWxsIDI+JjE7IHRoZW4KICAg
IGVyciAiQVdTIENMSSBpcyBub3QgYXV0aGVudGljYXRlZCBmb3Igcm9vdC9zeXN0ZW1kLiBSdW4g
c2V0dXAgYW5kIGNob29zZSBBV1MgYXV0aC9kaXNjb3ZlcnkuIgogICAgcmV0dXJuIDEKICBmaQoK
ICBsb2NhbCBvbGRfYXJuIG9sZF9uYW1lIG9sZF9pcHMgbmV3X2FybiBuZXdfbmFtZSBuZXdfaXBz
IGlwMSBpcDIgZGVsYXkKICBvbGRfYXJuPSIkQ1VSUkVOVF9BQ0NFTEVSQVRPUl9BUk4iCiAgb2xk
X25hbWU9IiQoZ2V0X2FjY2VsZXJhdG9yX25hbWUgIiRvbGRfYXJuIikiCiAgW1sgLXogIiRvbGRf
bmFtZSIgXV0gJiYgeyBlcnIgIkN1cnJlbnQgYWNjZWxlcmF0b3Igbm90IGZvdW5kLiBSdW4gZGlz
Y292ZXJ5IGFnYWluLiI7IHJldHVybiAxOyB9CiAgb2xkX2lwcz0iJChnZXRfYWNjZWxlcmF0b3Jf
aXBzICIkb2xkX2FybiIgfCBwYXN0ZSAtc2QgJywnIC0pIgogIGluZm8gIkN1cnJlbnQgYWNjZWxl
cmF0b3I6ICRvbGRfbmFtZSAoJG9sZF9pcHMpIgoKICBuZXdfYXJuPSIkKGNyZWF0ZV9yZXBsYWNl
bWVudF9hY2NlbGVyYXRvciAiJG9sZF9hcm4iKSIKICBpZiBbWyAteiAiJG5ld19hcm4iIF1dOyB0
aGVuCiAgICBlcnIgIlJlcGxhY2VtZW50IGFjY2VsZXJhdG9yIGNyZWF0aW9uIGZhaWxlZC4gT2xk
IGFjY2VsZXJhdG9yIHdhcyBub3QgY2hhbmdlZC4iCiAgICByZXR1cm4gMQogIGZpCgogIG5ld19u
YW1lPSIkKGdldF9hY2NlbGVyYXRvcl9uYW1lICIkbmV3X2FybiIpIgogIG5ld19pcHM9IiQoZ2V0
X2FjY2VsZXJhdG9yX2lwcyAiJG5ld19hcm4iKSIKICBpcDE9IiQoZWNobyAiJG5ld19pcHMiIHwg
c2VkIC1uICcxcCcpIgogIGlwMj0iJChlY2hvICIkbmV3X2lwcyIgfCBzZWQgLW4gJzJwJykiCgog
IGlmIFtbIC16ICIkaXAxIiB8fCAteiAiJGlwMiIgXV07IHRoZW4KICAgIHdhcm4gIk5ldyBhY2Nl
bGVyYXRvciBkaWQgbm90IHByb2R1Y2UgdHdvIElQdjRzLiBDbGVhbmluZyBpdCB1cCBhbmQga2Vl
cGluZyBvbGQgYWNjZWxlcmF0b3IuIgogICAgZGVsZXRlX2FjY2VsZXJhdG9yX3NhZmVseSAiJG5l
d19hcm4iIDAKICAgIHJldHVybiAxCiAgZmkKCiAgaWYgISBjbG91ZGZsYXJlX3VwZGF0ZV90d29f
cmVjb3JkcyAiJGlwMSIgIiRpcDIiOyB0aGVuCiAgICB3YXJuICJDbG91ZGZsYXJlIGZhaWxlZC4g
Q2xlYW5pbmcgdXAgbmV3IGFjY2VsZXJhdG9yIGFuZCBrZWVwaW5nIG9sZCBhY2NlbGVyYXRvci4i
CiAgICBkZWxldGVfYWNjZWxlcmF0b3Jfc2FmZWx5ICIkbmV3X2FybiIgMAogICAgcmV0dXJuIDEK
ICBmaQoKICBzZXRfY29uZiBDVVJSRU5UX0FDQ0VMRVJBVE9SX0FSTiAiJG5ld19hcm4iCiAgc2V0
X2NvbmYgQ1VSUkVOVF9BQ0NFTEVSQVRPUl9OQU1FICIkbmV3X25hbWUiCgogIGxvZyAiRG9uZTog
JFNVQkRPTUFJTiBub3cgcG9pbnRzIHRvICRpcDEgYW5kICRpcDIiCgogIGlmIFtbICIke0RFTEVU
RV9PTERfQUNDRUxFUkFUT1I6LXRydWV9IiA9PSAidHJ1ZSIgXV07IHRoZW4KICAgIGRlbGF5PSIk
e09MRF9ERUxFVEVfREVMQVlfU0VDT05EUzotOTB9IgogICAgZGVsZXRlX2FjY2VsZXJhdG9yX3Nh
ZmVseSAiJG9sZF9hcm4iICIkZGVsYXkiCiAgZWxzZQogICAgd2FybiAiT2xkIGFjY2VsZXJhdG9y
IHdhcyBrZXB0OiAkb2xkX25hbWUgKCRvbGRfaXBzKS4gRGVsZXRlIGl0IG1hbnVhbGx5IHdoZW4g
eW91IGFyZSBkb25lIHRvIGF2b2lkIGV4dHJhIGNoYXJnZXMuIgogIGZpCn0KCm5vcm1hbGl6ZV9p
bnRlcnZhbCgpIHsKICBsb2NhbCB4PSIkMSIgbgogIHg9IiQoZWNobyAiJHgiIHwgdHIgJ1s6dXBw
ZXI6XScgJ1s6bG93ZXI6XScgfCB0ciAtZCAnICcpIgogIGNhc2UgIiR4IiBpbgogICAgKm1pbnV0
ZXMpIG49IiR7eCVtaW51dGVzfSI7IGVjaG8gIiR7bn1taW4iIDs7CiAgICAqbWludXRlKSAgbj0i
JHt4JW1pbnV0ZX0iOyAgZWNobyAiJHtufW1pbiIgOzsKICAgICptaW5zKSAgICBuPSIke3glbWlu
c30iOyAgICBlY2hvICIke259bWluIiA7OwogICAgKm1pbikgICAgIG49IiR7eCVtaW59IjsgICAg
IGVjaG8gIiR7bn1taW4iIDs7CiAgICAqbSkgICAgICAgbj0iJHt4JW19IjsgICAgICAgZWNobyAi
JHtufW1pbiIgOzsKICAgICpob3VycykgICBuPSIke3glaG91cnN9IjsgICBlY2hvICIke259aCIg
OzsKICAgICpob3VyKSAgICBuPSIke3glaG91cn0iOyAgICBlY2hvICIke259aCIgOzsKICAgICpo
cnMpICAgICBuPSIke3glaHJzfSI7ICAgICBlY2hvICIke259aCIgOzsKICAgICpocikgICAgICBu
PSIke3glaHJ9IjsgICAgICBlY2hvICIke259aCIgOzsKICAgICpoKSAgICAgICBuPSIke3glaH0i
OyAgICAgICBlY2hvICIke259aCIgOzsKICAgICpzZWNvbmRzKSBuPSIke3glc2Vjb25kc30iOyBl
Y2hvICIke259cyIgOzsKICAgICpzZWNvbmQpICBuPSIke3glc2Vjb25kfSI7ICBlY2hvICIke259
cyIgOzsKICAgICpzZWMpICAgICBuPSIke3glc2VjfSI7ICAgICBlY2hvICIke259cyIgOzsKICAg
ICpzKSAgICAgICBuPSIke3glc30iOyAgICAgICBlY2hvICIke259cyIgOzsKICAgICopCiAgICAg
IGlmIFtbICIkeCIgPX4gXlswLTldKyQgXV07IHRoZW4gZWNobyAiJHt4fW1pbiI7IGVsc2UgZWNo
byAiIjsgZmkKICAgICAgOzsKICBlc2FjCn0KCnNldHVwX3RpbWVyKCkgewogIGluc3RhbGxfc2Vs
Zl9hbmRfd3JhcHBlciB8fCByZXR1cm4gMQogIGxvY2FsIHJhdyBpbnRlcnZhbAogIHJhdz0iJChh
c2sgIlJlZnJlc2ggaW50ZXJ2YWwsIGV4YW1wbGVzOiAzMG0sIDFoLCA5MG0sIDZoIiAiMWgiKSIK
ICBpbnRlcnZhbD0iJChub3JtYWxpemVfaW50ZXJ2YWwgIiRyYXciKSIKICBpZiBbWyAteiAiJGlu
dGVydmFsIiB8fCAhICIkaW50ZXJ2YWwiID1+IF5bMC05XSsoc3xtaW58aCkkIF1dOyB0aGVuCiAg
ICBlcnIgIkludmFsaWQgaW50ZXJ2YWwuIFVzZSBleGFtcGxlcyBsaWtlIDMwbSwgMWgsIDkwbS4i
CiAgICByZXR1cm4gMQogIGZpCgogIGNhdCA+ICIvZXRjL3N5c3RlbWQvc3lzdGVtLyRTRVJWSUNF
X05BTUUiIDw8RU9GMgpbVW5pdF0KRGVzY3JpcHRpb249UmVmcmVzaCBBV1MgR2xvYmFsIEFjY2Vs
ZXJhdG9yIGFuZCBDbG91ZGZsYXJlIGR1YWwgQSByZWNvcmRzCldhbnRzPW5ldHdvcmstb25saW5l
LnRhcmdldApBZnRlcj1uZXR3b3JrLW9ubGluZS50YXJnZXQKCltTZXJ2aWNlXQpUeXBlPW9uZXNo
b3QKRXhlY1N0YXJ0PSRNQU5BR0VSIC0tcmVmcmVzaCAtLXF1aWV0CkVPRjIKCiAgY2F0ID4gIi9l
dGMvc3lzdGVtZC9zeXN0ZW0vJFRJTUVSX05BTUUiIDw8RU9GMgpbVW5pdF0KRGVzY3JpcHRpb249
UnVuIGF3c2dhaXAgYXV0b21hdGljYWxseQoKW1RpbWVyXQpPbkJvb3RTZWM9Mm1pbgpPblVuaXRB
Y3RpdmVTZWM9JGludGVydmFsCkFjY3VyYWN5U2VjPTMwcwpQZXJzaXN0ZW50PXRydWUKVW5pdD0k
U0VSVklDRV9OQU1FCgpbSW5zdGFsbF0KV2FudGVkQnk9dGltZXJzLnRhcmdldApFT0YyCgogIHN5
c3RlbWN0bCBkYWVtb24tcmVsb2FkCiAgc3lzdGVtY3RsIGVuYWJsZSAtLW5vdyAiJFRJTUVSX05B
TUUiCiAgbG9nICJBdXRvIHJlZnJlc2ggZW5hYmxlZCBldmVyeSAkaW50ZXJ2YWwuIgogIHN5c3Rl
bWN0bCBsaXN0LXRpbWVycyAiJFRJTUVSX05BTUUiIC0tbm8tcGFnZXIgfHwgdHJ1ZQp9CgpkaXNh
YmxlX3RpbWVyKCkgewogIHN5c3RlbWN0bCBkaXNhYmxlIC0tbm93ICIkVElNRVJfTkFNRSIgPi9k
ZXYvbnVsbCAyPiYxIHx8IHRydWUKICBybSAtZiAiL2V0Yy9zeXN0ZW1kL3N5c3RlbS8kVElNRVJf
TkFNRSIgIi9ldGMvc3lzdGVtZC9zeXN0ZW0vJFNFUlZJQ0VfTkFNRSIKICBzeXN0ZW1jdGwgZGFl
bW9uLXJlbG9hZAogIGxvZyAiQXV0byByZWZyZXNoIGRpc2FibGVkLiIKfQoKc2hvd19jb25maWdf
c2hvcnQoKSB7CiAgbG9hZF9jb25maWcKICBlY2hvICIke0JPTER9U2F2ZWQgY29uZmlnJHtSRVNF
VH0iCiAgZWNobyAiICBBV1MgcHJvZmlsZTogICAgICAgICAke0FXU19QUk9GSUxFOi1kZWZhdWx0
fSIKICBlY2hvICIgIEdBIEFQSSByZWdpb246ICAgICAgICR7R0FfQVdTX1JFR0lPTjotJERFRkFV
TFRfR0FfUkVHSU9OfSIKICBlY2hvICIgIEN1cnJlbnQgYWNjZWxlcmF0b3I6ICR7Q1VSUkVOVF9B
Q0NFTEVSQVRPUl9OQU1FOi19IgogIGVjaG8gIiAgQ3VycmVudCBBUk46ICAgICAgICAgJHtDVVJS
RU5UX0FDQ0VMRVJBVE9SX0FSTjotfSIKICBlY2hvICIgIFJlcGxhY2VtZW50IHByZWZpeDogICR7
QUNDRUxFUkFUT1JfTkFNRV9QUkVGSVg6LX0iCiAgZWNobyAiICBEZWxldGUgb2xkOiAgICAgICAg
ICAke0RFTEVURV9PTERfQUNDRUxFUkFUT1I6LXRydWV9IgogIGVjaG8gIiAgRGVsZXRlIGRlbGF5
OiAgICAgICAgJHtPTERfREVMRVRFX0RFTEFZX1NFQ09ORFM6LTkwfXMiCiAgZWNobyAiICBEb21h
aW46ICAgICAgICAgICAgICAke0RPTUFJTjotfSIKICBlY2hvICIgIFN1YmRvbWFpbjogICAgICAg
ICAgICR7U1VCRE9NQUlOOi19IgogIGVjaG8gIiAgQ0YgWm9uZSBJRDogICAgICAgICAgJHtDRl9a
T05FX0lEOi19IgogIGVjaG8gIiAgQ0YgUmVjb3JkICMxOiAgICAgICAgJHtDRl9SRUNPUkRfSURf
MTotfSIKICBlY2hvICIgIENGIFJlY29yZCAjMjogICAgICAgICR7Q0ZfUkVDT1JEX0lEXzI6LX0i
CiAgaWYgW1sgLW4gIiR7Q0ZfQVBJX1RPS0VOOi19IiBdXTsgdGhlbgogICAgZWNobyAiICBDRiBU
b2tlbjogICAgICAgICAgICAkKG1hc2sgIiRDRl9BUElfVE9LRU4iKSIKICBmaQp9CgpzdGF0dXMo
KSB7CiAgbG9hZF9jb25maWcKICBzaG93X2NvbmZpZ19zaG9ydAogIGVjaG8KCiAgaWYgcmVxdWly
ZV9jbWQgYXdzICYmIFtbIC1uICIke0NVUlJFTlRfQUNDRUxFUkFUT1JfQVJOOi19IiBdXTsgdGhl
bgogICAgZWNobyAiJHtCT0xEfUdsb2JhbCBBY2NlbGVyYXRvciBzdGF0dXMke1JFU0VUfSIKICAg
IGlmIGF3c19jbGkgc3RzIGdldC1jYWxsZXItaWRlbnRpdHkgPi9kZXYvbnVsbCAyPiYxOyB0aGVu
CiAgICAgIGxvY2FsIGpzb24gbmFtZSBzdGF0dXMgZW5hYmxlZCBpcHMgZG5zIGxpc3RlbmVycwog
ICAgICBqc29uPSIkKGdldF9hY2NlbGVyYXRvcl9qc29uICIkQ1VSUkVOVF9BQ0NFTEVSQVRPUl9B
Uk4iKSIKICAgICAgbmFtZT0iJChlY2hvICIkanNvbiIgfCBqcSAtciAnLkFjY2VsZXJhdG9yLk5h
bWUgLy8gZW1wdHknIDI+L2Rldi9udWxsIHx8IHRydWUpIgogICAgICBzdGF0dXM9IiQoZWNobyAi
JGpzb24iIHwganEgLXIgJy5BY2NlbGVyYXRvci5TdGF0dXMgLy8gZW1wdHknIDI+L2Rldi9udWxs
IHx8IHRydWUpIgogICAgICBlbmFibGVkPSIkKGVjaG8gIiRqc29uIiB8IGpxIC1yICcuQWNjZWxl
cmF0b3IuRW5hYmxlZCAvLyBlbXB0eScgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgICAgIGlwcz0i
JChnZXRfYWNjZWxlcmF0b3JfaXBzICIkQ1VSUkVOVF9BQ0NFTEVSQVRPUl9BUk4iIHwgcGFzdGUg
LXNkICcsJyAtKSIKICAgICAgZG5zPSIkKGVjaG8gIiRqc29uIiB8IGpxIC1yICcuQWNjZWxlcmF0
b3IuRG5zTmFtZSAvLyBlbXB0eScgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgICAgIGxpc3RlbmVy
cz0iJChhd3NfY2xpIGdsb2JhbGFjY2VsZXJhdG9yIGxpc3QtbGlzdGVuZXJzIC0tYWNjZWxlcmF0
b3ItYXJuICIkQ1VSUkVOVF9BQ0NFTEVSQVRPUl9BUk4iIC0tcXVlcnkgJ2xlbmd0aChMaXN0ZW5l
cnMpJyAtLW91dHB1dCB0ZXh0IDI+L2Rldi9udWxsIHx8IGVjaG8gJz8nKSIKICAgICAgZWNobyAi
ICBOYW1lOiAgICAgICR7bmFtZTotbm90IGZvdW5kfSIKICAgICAgZWNobyAiICBTdGF0dXM6ICAg
ICR7c3RhdHVzOi1ub3QgZm91bmR9IgogICAgICBlY2hvICIgIEVuYWJsZWQ6ICAgJHtlbmFibGVk
Oi1ub3QgZm91bmR9IgogICAgICBlY2hvICIgIElQdjRzOiAgICAgJHtpcHM6LW5vdCBmb3VuZH0i
CiAgICAgIGVjaG8gIiAgRE5TIG5hbWU6ICAke2Ruczotbm90IGZvdW5kfSIKICAgICAgZWNobyAi
ICBMaXN0ZW5lcnM6ICR7bGlzdGVuZXJzOi11bmtub3dufSIKICAgIGVsc2UKICAgICAgd2FybiAi
QVdTIHN0YXR1cyB1bmF2YWlsYWJsZS4gQXV0aGVudGljYXRpb24vcHJvZmlsZSBtYXkgYmUgbWlz
c2luZy4iCiAgICBmaQogIGVsc2UKICAgIHdhcm4gIkdsb2JhbCBBY2NlbGVyYXRvciBzdGF0dXMg
dW5hdmFpbGFibGUuIENvbmZpZyBtYXkgYmUgbWlzc2luZy4iCiAgZmkKCiAgZWNobwogIGlmIFtb
IC1uICIke1NVQkRPTUFJTjotfSIgXV07IHRoZW4KICAgIGVjaG8gIiR7Qk9MRH1ETlMgY2hlY2sk
e1JFU0VUfSIKICAgIGVjaG8gIiAgZGlnICtzaG9ydCAkU1VCRE9NQUlOIEE6ICQoZGlnICtzaG9y
dCAiJFNVQkRPTUFJTiIgQSAyPi9kZXYvbnVsbCB8IHBhc3RlIC1zZCAnLCcgLSB8fCB0cnVlKSIK
ICBmaQoKICBlY2hvCiAgZWNobyAiJHtCT0xEfVRpbWVyIHN0YXR1cyR7UkVTRVR9IgogIHN5c3Rl
bWN0bCBpcy1lbmFibGVkICIkVElNRVJfTkFNRSIgPi9kZXYvbnVsbCAyPiYxICYmIGVjaG8gIiAg
RW5hYmxlZDogeWVzIiB8fCBlY2hvICIgIEVuYWJsZWQ6IG5vIgogIHN5c3RlbWN0bCBpcy1hY3Rp
dmUgIiRUSU1FUl9OQU1FIiA+L2Rldi9udWxsIDI+JjEgJiYgZWNobyAiICBBY3RpdmU6ICB5ZXMi
IHx8IGVjaG8gIiAgQWN0aXZlOiAgbm8iCiAgc3lzdGVtY3RsIGxpc3QtdGltZXJzICIkVElNRVJf
TkFNRSIgLS1uby1wYWdlciAyPi9kZXYvbnVsbCB8fCB0cnVlCn0KCmZ1bGxfc2V0dXAoKSB7CiAg
aW5zdGFsbF9yZXF1aXJlbWVudHMgfHwgcmV0dXJuIDEKICBpbnN0YWxsX3NlbGZfYW5kX3dyYXBw
ZXIgfHwgcmV0dXJuIDEKICBkaXNjb3Zlcl9hY2NlbGVyYXRvciB8fCByZXR1cm4gMQogIHZlcmlm
eV9jdXJyZW50X3RhcmdldCB8fCByZXR1cm4gMQogIGNsb3VkZmxhcmVfc2V0dXAgfHwgcmV0dXJu
IDEKCiAgaWYgYXNrX3llc19ubyAiU2V0IHVwIGF1dG9tYXRpYyByZWZyZXNoIG5vdyIgInkiOyB0
aGVuCiAgICBzZXR1cF90aW1lciB8fCByZXR1cm4gMQogIGZpCgogIGVjaG8KICBsb2cgIkZ1bGwg
c2V0dXAgZmluaXNoZWQuIE1hbnVhbCByZWZyZXNoIGNvbW1hbmQ6IGF3c2dhaXAiCiAgd2FybiAi
VXNlIHRoZSBDbG91ZGZsYXJlIHN1YmRvbWFpbiBpbiB5b3VyIGNsaWVudC9zZXJ2aWNlLCBub3Qg
dGhlIHJhdyBHbG9iYWwgQWNjZWxlcmF0b3IgSVBzLiIKfQoKc2hvd19pYW1faGVscCgpIHsKICBj
YXQgPDwnRU9GJwpNaW5pbXVtLWlzaCBBV1MgcGVybWlzc2lvbnMgZm9yIHRoaXMgc2NyaXB0OgoK
ewogICJWZXJzaW9uIjogIjIwMTItMTAtMTciLAogICJTdGF0ZW1lbnQiOiBbCiAgICB7IkVmZmVj
dCI6IkFsbG93IiwiQWN0aW9uIjpbInN0czpHZXRDYWxsZXJJZGVudGl0eSJdLCJSZXNvdXJjZSI6
IioifSwKICAgIHsiRWZmZWN0IjoiQWxsb3ciLCJBY3Rpb24iOlsKICAgICAgImdsb2JhbGFjY2Vs
ZXJhdG9yOkxpc3RBY2NlbGVyYXRvcnMiLAogICAgICAiZ2xvYmFsYWNjZWxlcmF0b3I6RGVzY3Jp
YmVBY2NlbGVyYXRvciIsCiAgICAgICJnbG9iYWxhY2NlbGVyYXRvcjpDcmVhdGVBY2NlbGVyYXRv
ciIsCiAgICAgICJnbG9iYWxhY2NlbGVyYXRvcjpVcGRhdGVBY2NlbGVyYXRvciIsCiAgICAgICJn
bG9iYWxhY2NlbGVyYXRvcjpEZWxldGVBY2NlbGVyYXRvciIsCiAgICAgICJnbG9iYWxhY2NlbGVy
YXRvcjpMaXN0TGlzdGVuZXJzIiwKICAgICAgImdsb2JhbGFjY2VsZXJhdG9yOkNyZWF0ZUxpc3Rl
bmVyIiwKICAgICAgImdsb2JhbGFjY2VsZXJhdG9yOkRlbGV0ZUxpc3RlbmVyIiwKICAgICAgImds
b2JhbGFjY2VsZXJhdG9yOkxpc3RFbmRwb2ludEdyb3VwcyIsCiAgICAgICJnbG9iYWxhY2NlbGVy
YXRvcjpEZXNjcmliZUVuZHBvaW50R3JvdXAiLAogICAgICAiZ2xvYmFsYWNjZWxlcmF0b3I6Q3Jl
YXRlRW5kcG9pbnRHcm91cCIsCiAgICAgICJnbG9iYWxhY2NlbGVyYXRvcjpEZWxldGVFbmRwb2lu
dEdyb3VwIgogICAgXSwiUmVzb3VyY2UiOiIqIn0KICBdCn0KCkNsb3VkZmxhcmUgdG9rZW4gbmVl
ZHM6IFpvbmU6Wm9uZTpSZWFkIGFuZCBab25lOkROUzpFZGl0IGZvciB0aGUgem9uZS4KRU9GCn0K
Cm1lbnUoKSB7CiAgd2hpbGUgdHJ1ZTsgZG8KICAgIGNsZWFyIDI+L2Rldi9udWxsIHx8IHRydWUK
ICAgIGVjaG8gIiR7Qk9MRH1BV1MgR2xvYmFsIEFjY2VsZXJhdG9yICsgQ2xvdWRmbGFyZSBEdWFs
LUEgUm90YXRvciR7UkVTRVR9IgogICAgZWNobyAiJHtESU19UmVmcmVzaCA9IGNyZWF0ZSByZXBs
YWNlbWVudCBhY2NlbGVyYXRvciAtPiBjbG9uZSBjb25maWcgLT4gdXBkYXRlIDIgQ2xvdWRmbGFy
ZSBBIHJlY29yZHMgLT4gb3B0aW9uYWxseSBkZWxldGUgb2xkIGFjY2VsZXJhdG9yLiR7UkVTRVR9
IgogICAgZWNobwogICAgZWNobyAiICAxKSBGdWxsIHNldHVwIHdpemFyZCIKICAgIGVjaG8gIiAg
MikgSW5zdGFsbC91cGRhdGUgcmVxdWlyZWQgdG9vbHMiCiAgICBlY2hvICIgIDMpIEFXUyBhdXRo
ICsgZGlzY292ZXIgR2xvYmFsIEFjY2VsZXJhdG9yIgogICAgZWNobyAiICA0KSBWZXJpZnkgc2Vs
ZWN0ZWQgYWNjZWxlcmF0b3IiCiAgICBlY2hvICIgIDUpIENsb3VkZmxhcmUgc2V0dXAgZm9yIHR3
byBBIHJlY29yZHMiCiAgICBlY2hvICIgIDYpIFJlZnJlc2ggR2xvYmFsIEFjY2VsZXJhdG9yIElQ
cyBub3ciCiAgICBlY2hvICIgIDcpIFNldC9jaGFuZ2UgYXV0b21hdGljIHJlZnJlc2ggaW50ZXJ2
YWwiCiAgICBlY2hvICIgIDgpIFNob3cgc3RhdHVzIgogICAgZWNobyAiICA5KSBEaXNhYmxlIGF1
dG9tYXRpYyByZWZyZXNoIgogICAgZWNobyAiIDEwKSBTaG93IElBTSBwZXJtaXNzaW9ucyBuZWVk
ZWQiCiAgICBlY2hvICIgIDApIEV4aXQiCiAgICBlY2hvCiAgICBsb2NhbCBjaG9pY2UKICAgIHJl
YWQgLXIgLXAgIkNob29zZTogIiBjaG9pY2UgfHwgdHJ1ZQogICAgZWNobwogICAgY2FzZSAiJGNo
b2ljZSIgaW4KICAgICAgMSkgZnVsbF9zZXR1cDsgcGF1c2UgOzsKICAgICAgMikgaW5zdGFsbF9y
ZXF1aXJlbWVudHM7IGluc3RhbGxfc2VsZl9hbmRfd3JhcHBlcjsgcGF1c2UgOzsKICAgICAgMykg
ZGlzY292ZXJfYWNjZWxlcmF0b3I7IHBhdXNlIDs7CiAgICAgIDQpIHZlcmlmeV9jdXJyZW50X3Rh
cmdldDsgcGF1c2UgOzsKICAgICAgNSkgY2xvdWRmbGFyZV9zZXR1cDsgcGF1c2UgOzsKICAgICAg
NikgcmVmcmVzaF9pcDsgcGF1c2UgOzsKICAgICAgNykgc2V0dXBfdGltZXI7IHBhdXNlIDs7CiAg
ICAgIDgpIHN0YXR1czsgcGF1c2UgOzsKICAgICAgOSkgZGlzYWJsZV90aW1lcjsgcGF1c2UgOzsK
ICAgICAgMTApIHNob3dfaWFtX2hlbHA7IHBhdXNlIDs7CiAgICAgIDApIGV4aXQgMCA7OwogICAg
ICAqKSB3YXJuICJJbnZhbGlkIGNob2ljZSI7IHBhdXNlIDs7CiAgICBlc2FjCiAgZG9uZQp9Cgpj
YXNlICIkezE6LX0iIGluCiAgLS1yZWZyZXNoKQogICAgc2hpZnQgfHwgdHJ1ZQogICAgaWYgW1sg
IiR7MTotfSIgPT0gIi0tcXVpZXQiIF1dOyB0aGVuIFFVSUVUPTE7IGZpCiAgICByZWZyZXNoX2lw
CiAgICA7OwogIC0tc3RhdHVzKQogICAgc3RhdHVzCiAgICA7OwogIC0taWFtKQogICAgc2hvd19p
YW1faGVscAogICAgOzsKICAqKQogICAgbWVudQogICAgOzsKZXNhYwo=
__END_AWS_GA__
__BEGIN_AZURE__
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIEF6dXJlIHNlY29uZGFyeSBQdWJsaWMgSVAgKyBDbG91ZGZs
YXJlIEROUyByb3RhdG9yCiMgUnVuOiBiYXNoIGF6dXJlLWNmLWlwLXJvdGF0b3Iuc2gKCnNldCAt
dW8gcGlwZWZhaWwKCkFQUF9ESVI9Ii9vcHQvcmVmcmVzaGlwIgpDT05GSUdfRklMRT0iJEFQUF9E
SVIvcmVmcmVzaGlwLmNvbmYiCk1BTkFHRVI9IiRBUFBfRElSL21hbmFnZXIuc2giCldSQVBQRVI9
Ii91c3IvbG9jYWwvYmluL3JlZnJlc2hpcCIKVElNRVJfTkFNRT0icmVmcmVzaGlwLnRpbWVyIgpT
RVJWSUNFX05BTUU9InJlZnJlc2hpcC5zZXJ2aWNlIgpERUZBVUxUX0lQQ09ORklHPSJ2bGVzcy1z
ZWNvbmRhcnkiClBJUF9QUkVGSVg9InJlZnJlc2hpcC1waXAiCgppZiBbWyAke0VVSUQ6LSQoaWQg
LXUpfSAtbmUgMCBdXTsgdGhlbgogIGVjaG8gIlRoaXMgc2V0dXAgbmVlZHMgcm9vdCBmb3IgQXp1
cmUgTklDL0xpbnV4IElQIGNoYW5nZXMuIEFza2luZyBzdWRvLi4uIgogIGV4ZWMgc3VkbyBiYXNo
ICIkMCIgIiRAIgpmaQoKUkVBTF9VU0VSPSIke1NVRE9fVVNFUjotcm9vdH0iCgppZiBbWyAtdCAx
IF1dOyB0aGVuCiAgQk9MRD0iJCh0cHV0IGJvbGQgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgRElN
PSIkKHRwdXQgZGltIDI+L2Rldi9udWxsIHx8IHRydWUpIgogIFJFRD0iJCh0cHV0IHNldGFmIDEg
Mj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgR1JFRU49IiQodHB1dCBzZXRhZiAyIDI+L2Rldi9udWxs
IHx8IHRydWUpIgogIFlFTExPVz0iJCh0cHV0IHNldGFmIDMgMj4vZGV2L251bGwgfHwgdHJ1ZSki
CiAgQkxVRT0iJCh0cHV0IHNldGFmIDQgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgUkVTRVQ9IiQo
dHB1dCBzZ3IwIDI+L2Rldi9udWxsIHx8IHRydWUpIgplbHNlCiAgQk9MRD0iIjsgRElNPSIiOyBS
RUQ9IiI7IEdSRUVOPSIiOyBZRUxMT1c9IiI7IEJMVUU9IiI7IFJFU0VUPSIiCmZpCgpsb2coKSAg
eyBbWyAiJHtRVUlFVDotMH0iICE9ICIxIiBdXSAmJiBlY2hvIC1lICIke0dSRUVOfeKclCR7UkVT
RVR9ICQqIjsgfQppbmZvKCkgeyBbWyAiJHtRVUlFVDotMH0iICE9ICIxIiBdXSAmJiBlY2hvIC1l
ICIke0JMVUV94p6cJHtSRVNFVH0gJCoiOyB9Cndhcm4oKSB7IGVjaG8gLWUgIiR7WUVMTE9XfSEk
e1JFU0VUfSAkKiI7IH0KZXJyKCkgIHsgZWNobyAtZSAiJHtSRUR94pyWJHtSRVNFVH0gJCoiID4m
MjsgfQoKcGF1c2UoKSB7CiAgW1sgIiR7UVVJRVQ6LTB9IiA9PSAiMSIgXV0gJiYgcmV0dXJuIDAK
ICByZWFkIC1yIC1wICJQcmVzcyBFbnRlciB0byBjb250aW51ZS4uLiIgXyB8fCB0cnVlCn0KCmFz
aygpIHsKICBsb2NhbCBwcm9tcHQ9IiQxIiBkZWZhdWx0PSIkezI6LX0iIHZhbHVlCiAgaWYgW1sg
LW4gIiRkZWZhdWx0IiBdXTsgdGhlbgogICAgcmVhZCAtciAtcCAiJHByb21wdCBbJGRlZmF1bHRd
OiAiIHZhbHVlIHx8IHRydWUKICAgIGVjaG8gIiR7dmFsdWU6LSRkZWZhdWx0fSIKICBlbHNlCiAg
ICByZWFkIC1yIC1wICIkcHJvbXB0OiAiIHZhbHVlIHx8IHRydWUKICAgIGVjaG8gIiR2YWx1ZSIK
ICBmaQp9Cgphc2tfc2VjcmV0KCkgewogIGxvY2FsIHByb21wdD0iJDEiIHZhbHVlCiAgcmVhZCAt
ciAtcyAtcCAiJHByb21wdDogIiB2YWx1ZSB8fCB0cnVlCiAgZWNobyA+JjIKICBlY2hvICIkdmFs
dWUiCn0KCmFza195ZXNfbm8oKSB7CiAgbG9jYWwgcHJvbXB0PSIkMSIgZGVmYXVsdD0iJHsyOi1u
fSIgYW5zd2VyIHN1ZmZpeAogIGlmIFtbICIkZGVmYXVsdCIgPX4gXltZeV0kIF1dOyB0aGVuIHN1
ZmZpeD0iWS9uIjsgZWxzZSBzdWZmaXg9InkvTiI7IGZpCiAgcmVhZCAtciAtcCAiJHByb21wdCBb
JHN1ZmZpeF06ICIgYW5zd2VyIHx8IHRydWUKICBhbnN3ZXI9IiR7YW5zd2VyOi0kZGVmYXVsdH0i
CiAgW1sgIiRhbnN3ZXIiID1+IF5bWXldJCBdXQp9CgpyZXF1aXJlX2NtZCgpIHsKICBjb21tYW5k
IC12ICIkMSIgPi9kZXYvbnVsbCAyPiYxCn0KCmVuc3VyZV9hcHBfZGlyKCkgewogIG1rZGlyIC1w
ICIkQVBQX0RJUiIKICBjaG1vZCA3MDAgIiRBUFBfRElSIgogIHRvdWNoICIkQ09ORklHX0ZJTEUi
CiAgY2htb2QgNjAwICIkQ09ORklHX0ZJTEUiCn0KCmxvYWRfY29uZmlnKCkgewogIGVuc3VyZV9h
cHBfZGlyCiAgIyBzaGVsbGNoZWNrIGRpc2FibGU9U0MxMDkwCiAgc291cmNlICIkQ09ORklHX0ZJ
TEUiIHx8IHRydWUKfQoKc2V0X2NvbmYoKSB7CiAgbG9jYWwga2V5PSIkMSIgdmFsPSIkMiIgdG1w
CiAgZW5zdXJlX2FwcF9kaXIKICB0bXA9IiQobWt0ZW1wKSIKICBncmVwIC12IC1FICJeJHtrZXl9
PSIgIiRDT05GSUdfRklMRSIgPiAiJHRtcCIgMj4vZGV2L251bGwgfHwgdHJ1ZQogIHByaW50ZiAn
JXM9JXFcbicgIiRrZXkiICIkdmFsIiA+PiAiJHRtcCIKICBpbnN0YWxsIC1tIDYwMCAiJHRtcCIg
IiRDT05GSUdfRklMRSIKICBybSAtZiAiJHRtcCIKfQoKbWFzaygpIHsKICBsb2NhbCBzPSIkezE6
LX0iCiAgaWYgW1sgJHsjc30gLWxlIDggXV07IHRoZW4gZWNobyAiKioqKiI7IGVsc2UgZWNobyAi
JHtzOjA6NH0uLi4ke3M6IC00fSI7IGZpCn0KCm1pc3NpbmdfY29uZmlnKCkgewogIGxvY2FsIG1p
c3Npbmc9MCBrZXkKICBmb3Iga2V5IGluICIkQCI7IGRvCiAgICBpZiBbWyAteiAiJHsha2V5Oi19
IiBdXTsgdGhlbgogICAgICBlcnIgIk1pc3NpbmcgY29uZmlnOiAka2V5IgogICAgICBtaXNzaW5n
PTEKICAgIGZpCiAgZG9uZQogIHJldHVybiAiJG1pc3NpbmciCn0KCmluc3RhbGxfcmVxdWlyZW1l
bnRzKCkgewogIGluZm8gIkluc3RhbGxpbmcgcmVxdWlyZWQgcGFja2FnZXMuLi4iCiAgaWYgISBy
ZXF1aXJlX2NtZCBhcHQtZ2V0OyB0aGVuCiAgICBlcnIgIlRoaXMgaW5zdGFsbGVyIHN1cHBvcnRz
IERlYmlhbi9VYnVudHUgc3lzdGVtcyB3aXRoIGFwdC1nZXQuIEluc3RhbGwgYXosIGpxLCBjdXJs
LCBkaWcgbWFudWFsbHkgaWYgeW91ciBPUyBpcyBkaWZmZXJlbnQuIgogICAgcmV0dXJuIDEKICBm
aQoKICBleHBvcnQgREVCSUFOX0ZST05URU5EPW5vbmludGVyYWN0aXZlCiAgYXB0LWdldCB1cGRh
dGUKICBhcHQtZ2V0IGluc3RhbGwgLXkgY3VybCBqcSBjYS1jZXJ0aWZpY2F0ZXMgZ251cGcgbHNi
LXJlbGVhc2UgZG5zdXRpbHMgaXByb3V0ZTIgc3lzdGVtZC1zeXN2CgogIGlmICEgcmVxdWlyZV9j
bWQgYXo7IHRoZW4KICAgIGluZm8gIkluc3RhbGxpbmcgQXp1cmUgQ0xJIGZyb20gTWljcm9zb2Z0
J3Mgb2ZmaWNpYWwgaW5zdGFsbGVyLi4uIgogICAgY3VybCAtc0wgaHR0cHM6Ly9ha2EubXMvSW5z
dGFsbEF6dXJlQ0xJRGViIHwgYmFzaAogIGVsc2UKICAgIGxvZyAiQXp1cmUgQ0xJIGFscmVhZHkg
aW5zdGFsbGVkOiAkKGF6IHZlcnNpb24gLS1xdWVyeSAnImF6dXJlLWNsaSInIC1vIHRzdiAyPi9k
ZXYvbnVsbCB8fCBlY2hvIGluc3RhbGxlZCkiCiAgZmkKCiAgcmVxdWlyZV9jbWQgYXogfHwgeyBl
cnIgIkF6dXJlIENMSSBpbnN0YWxsIGZhaWxlZC4iOyByZXR1cm4gMTsgfQogIHJlcXVpcmVfY21k
IGpxIHx8IHsgZXJyICJqcSBpbnN0YWxsIGZhaWxlZC4iOyByZXR1cm4gMTsgfQogIHJlcXVpcmVf
Y21kIGN1cmwgfHwgeyBlcnIgImN1cmwgaW5zdGFsbCBmYWlsZWQuIjsgcmV0dXJuIDE7IH0KICBs
b2cgIlJlcXVpcmVtZW50cyBhcmUgcmVhZHkuIgp9CgppbnN0YWxsX3NlbGZfYW5kX3dyYXBwZXIo
KSB7CiAgZW5zdXJlX2FwcF9kaXIKICBsb2NhbCBzcmMKICBzcmM9IiQocmVhZGxpbmsgLWYgIiQw
IiAyPi9kZXYvbnVsbCB8fCBlY2hvICIkMCIpIgogIGlmIFtbICEgLWYgIiRzcmMiIF1dOyB0aGVu
CiAgICB3YXJuICJDYW5ub3QgYXV0by1jb3B5IHRoaXMgc2NyaXB0IGJlY2F1c2UgaXQgd2FzIG5v
dCBydW4gZnJvbSBhIG5vcm1hbCBmaWxlLiIKICAgIHdhcm4gIlNhdmUgaXQgYXMgYSAuc2ggZmls
ZSwgdGhlbiBydW4gaXQgYWdhaW4uIgogICAgcmV0dXJuIDEKICBmaQogIGNwICIkc3JjIiAiJE1B
TkFHRVIiCiAgY2htb2QgNzAwICIkTUFOQUdFUiIKCiAgY2F0ID4gIiRXUkFQUEVSIiA8PEVPRjIK
IyEvdXNyL2Jpbi9lbnYgYmFzaApjYXNlICJcJHsxOi19IiBpbgogIG1lbnV8c2V0dXApCiAgICBl
eGVjIHN1ZG8gIiRNQU5BR0VSIgogICAgOzsKICBzdGF0dXMpCiAgICBleGVjIHN1ZG8gIiRNQU5B
R0VSIiAtLXN0YXR1cwogICAgOzsKICAqKQogICAgZXhlYyBzdWRvICIkTUFOQUdFUiIgLS1yZWZy
ZXNoICJcJEAiCiAgICA7Owplc2FjCkVPRjIKICBjaG1vZCAreCAiJFdSQVBQRVIiCiAgbG9nICJJ
bnN0YWxsZWQgY29tbWFuZDogJFdSQVBQRVIiCgogIGlmIFtbICIkUkVBTF9VU0VSIiAhPSAicm9v
dCIgXV07IHRoZW4KICAgIGlmIGFza195ZXNfbm8gIkFsbG93IHVzZXIgJyRSRUFMX1VTRVInIHRv
IHR5cGUgJ3JlZnJlc2hpcCcgd2l0aG91dCBzdWRvIHBhc3N3b3JkIiAieSI7IHRoZW4KICAgICAg
Y2F0ID4gL2V0Yy9zdWRvZXJzLmQvcmVmcmVzaGlwIDw8RU9GMgokUkVBTF9VU0VSIEFMTD0ocm9v
dCkgTk9QQVNTV0Q6ICRNQU5BR0VSIC0tcmVmcmVzaCwgJE1BTkFHRVIgLS1yZWZyZXNoICosICRN
QU5BR0VSIC0tc3RhdHVzLCAkTUFOQUdFUgpFT0YyCiAgICAgIGNobW9kIDQ0MCAvZXRjL3N1ZG9l
cnMuZC9yZWZyZXNoaXAKICAgICAgaWYgdmlzdWRvIC1jZiAvZXRjL3N1ZG9lcnMuZC9yZWZyZXNo
aXAgPi9kZXYvbnVsbDsgdGhlbgogICAgICAgIGxvZyAiUGFzc3dvcmRsZXNzIHJlZnJlc2hpcCBj
b21tYW5kIGVuYWJsZWQgZm9yICRSRUFMX1VTRVIuIgogICAgICBlbHNlCiAgICAgICAgcm0gLWYg
L2V0Yy9zdWRvZXJzLmQvcmVmcmVzaGlwCiAgICAgICAgd2FybiAiU3Vkb2VycyB2YWxpZGF0aW9u
IGZhaWxlZC4gUGFzc3dvcmRsZXNzIG1vZGUgd2FzIG5vdCBlbmFibGVkLiIKICAgICAgZmkKICAg
IGZpCiAgZmkKfQoKYXp1cmVfbG9naW5fYW5kX2Rpc2NvdmVyKCkgewogIGluc3RhbGxfcmVxdWly
ZW1lbnRzIHx8IHJldHVybiAxCgogIGluZm8gIk9wZW5pbmcgQXp1cmUgZGV2aWNlLWNvZGUgbG9n
aW4uIENvbXBsZXRlIHRoZSBsb2dpbiBpbiB5b3VyIGJyb3dzZXIuIgogIGF6IGxvZ2luIC0tdXNl
LWRldmljZS1jb2RlIHx8IHsgZXJyICJBenVyZSBsb2dpbiBmYWlsZWQuIjsgcmV0dXJuIDE7IH0K
CiAgbG9jYWwgc3Vic19qc29uIHN1Yl9jb3VudCBpIGNob2ljZSBzdWJfaWQgc3ViX25hbWUKICBz
dWJzX2pzb249IiQoYXogYWNjb3VudCBsaXN0IC1vIGpzb24pIgogIHN1Yl9jb3VudD0iJChlY2hv
ICIkc3Vic19qc29uIiB8IGpxICdsZW5ndGgnKSIKICBpZiBbWyAiJHN1Yl9jb3VudCIgLWVxIDAg
XV07IHRoZW4KICAgIGVyciAiTm8gQXp1cmUgc3Vic2NyaXB0aW9ucyBmb3VuZC4iCiAgICByZXR1
cm4gMQogIGZpCgogIGVjaG8KICBlY2hvICIke0JPTER9QXp1cmUgc3Vic2NyaXB0aW9ucyR7UkVT
RVR9IgogIGZvciAoKGk9MDsgaTxzdWJfY291bnQ7IGkrKykpOyBkbwogICAgc3ViX25hbWU9IiQo
ZWNobyAiJHN1YnNfanNvbiIgfCBqcSAtciAiLlskaV0ubmFtZSIpIgogICAgc3ViX2lkPSIkKGVj
aG8gIiRzdWJzX2pzb24iIHwganEgLXIgIi5bJGldLmlkIikiCiAgICBsb2NhbCBpc19kZWZhdWx0
CiAgICBpc19kZWZhdWx0PSIkKGVjaG8gIiRzdWJzX2pzb24iIHwganEgLXIgIi5bJGldLmlzRGVm
YXVsdCIpIgogICAgcHJpbnRmICIgICUyZCkgJS0zNXMgJXMiICIkKChpKzEpKSIgIiRzdWJfbmFt
ZSIgIiRzdWJfaWQiCiAgICBbWyAiJGlzX2RlZmF1bHQiID09ICJ0cnVlIiBdXSAmJiBwcmludGYg
IiAgZGVmYXVsdCIKICAgIHByaW50ZiAiXG4iCiAgZG9uZQogIGNob2ljZT0iJChhc2sgIkNob29z
ZSBzdWJzY3JpcHRpb24gbnVtYmVyIiAiMSIpIgogIGlmICEgW1sgIiRjaG9pY2UiID1+IF5bMC05
XSskIF1dIHx8ICgoIGNob2ljZSA8IDEgfHwgY2hvaWNlID4gc3ViX2NvdW50ICkpOyB0aGVuCiAg
ICBlcnIgIkludmFsaWQgc3Vic2NyaXB0aW9uIGNob2ljZS4iCiAgICByZXR1cm4gMQogIGZpCiAg
c3ViX2lkPSIkKGVjaG8gIiRzdWJzX2pzb24iIHwganEgLXIgIi5bJCgoY2hvaWNlLTEpKV0uaWQi
KSIKICBzdWJfbmFtZT0iJChlY2hvICIkc3Vic19qc29uIiB8IGpxIC1yICIuWyQoKGNob2ljZS0x
KSldLm5hbWUiKSIKICBheiBhY2NvdW50IHNldCAtLXN1YnNjcmlwdGlvbiAiJHN1Yl9pZCIKICBz
ZXRfY29uZiBBWlVSRV9TVUJTQ1JJUFRJT05fSUQgIiRzdWJfaWQiCiAgc2V0X2NvbmYgQVpVUkVf
U1VCU0NSSVBUSU9OX05BTUUgIiRzdWJfbmFtZSIKCiAgbG9jYWwgdm1zX2pzb24gdm1fY291bnQg
dm0gcmcgbG9jIHBvd2VyIHB1YmxpY19pcHMKICB2bXNfanNvbj0iJChheiB2bSBsaXN0IC1kIC1v
IGpzb24pIgogIHZtX2NvdW50PSIkKGVjaG8gIiR2bXNfanNvbiIgfCBqcSAnbGVuZ3RoJykiCiAg
aWYgW1sgIiR2bV9jb3VudCIgLWVxIDAgXV07IHRoZW4KICAgIGVyciAiTm8gVk1zIGZvdW5kIGlu
IHRoaXMgc3Vic2NyaXB0aW9uLiIKICAgIHJldHVybiAxCiAgZmkKCiAgZWNobwogIGVjaG8gIiR7
Qk9MRH1WaXJ0dWFsIG1hY2hpbmVzJHtSRVNFVH0iCiAgcHJpbnRmICIgICUycykgJS0yOHMgJS0y
NHMgJS0xNHMgJS0xOHMgJXNcbiIgIiMiICJWTSIgIlJlc291cmNlIGdyb3VwIiAiTG9jYXRpb24i
ICJQb3dlciIgIlB1YmxpYyBJUHMiCiAgZm9yICgoaT0wOyBpPHZtX2NvdW50OyBpKyspKTsgZG8K
ICAgIHZtPSIkKGVjaG8gIiR2bXNfanNvbiIgfCBqcSAtciAiLlskaV0ubmFtZSIpIgogICAgcmc9
IiQoZWNobyAiJHZtc19qc29uIiB8IGpxIC1yICIuWyRpXS5yZXNvdXJjZUdyb3VwIikiCiAgICBs
b2M9IiQoZWNobyAiJHZtc19qc29uIiB8IGpxIC1yICIuWyRpXS5sb2NhdGlvbiIpIgogICAgcG93
ZXI9IiQoZWNobyAiJHZtc19qc29uIiB8IGpxIC1yICIuWyRpXS5wb3dlclN0YXRlIikiCiAgICBw
dWJsaWNfaXBzPSIkKGVjaG8gIiR2bXNfanNvbiIgfCBqcSAtciAiLlskaV0ucHVibGljSXBzIC8v
IFwiLVwiIikiCiAgICBwcmludGYgIiAgJTJkKSAlLTI4cyAlLTI0cyAlLTE0cyAlLTE4cyAlc1xu
IiAiJCgoaSsxKSkiICIkdm0iICIkcmciICIkbG9jIiAiJHBvd2VyIiAiJHB1YmxpY19pcHMiCiAg
ZG9uZQogIGNob2ljZT0iJChhc2sgIkNob29zZSBWTSBudW1iZXIiICIxIikiCiAgaWYgISBbWyAi
JGNob2ljZSIgPX4gXlswLTldKyQgXV0gfHwgKCggY2hvaWNlIDwgMSB8fCBjaG9pY2UgPiB2bV9j
b3VudCApKTsgdGhlbgogICAgZXJyICJJbnZhbGlkIFZNIGNob2ljZS4iCiAgICByZXR1cm4gMQog
IGZpCgogIHZtPSIkKGVjaG8gIiR2bXNfanNvbiIgfCBqcSAtciAiLlskKChjaG9pY2UtMSkpXS5u
YW1lIikiCiAgcmc9IiQoZWNobyAiJHZtc19qc29uIiB8IGpxIC1yICIuWyQoKGNob2ljZS0xKSld
LnJlc291cmNlR3JvdXAiKSIKICBsb2M9IiQoZWNobyAiJHZtc19qc29uIiB8IGpxIC1yICIuWyQo
KGNob2ljZS0xKSldLmxvY2F0aW9uIikiCgogIGxvY2FsIHZtX2pzb24gbmljX2NvdW50IG5pY19p
ZCBuaWNfbmFtZSBuaWNfcmcgbmljX2xvYyBwcmltYXJ5X25pYwogIHZtX2pzb249IiQoYXogdm0g
c2hvdyAtZyAiJHJnIiAtbiAiJHZtIiAtbyBqc29uKSIKICBuaWNfY291bnQ9IiQoZWNobyAiJHZt
X2pzb24iIHwganEgJy5uZXR3b3JrUHJvZmlsZS5uZXR3b3JrSW50ZXJmYWNlcyB8IGxlbmd0aCcp
IgoKICBlY2hvCiAgZWNobyAiJHtCT0xEfU5ldHdvcmsgaW50ZXJmYWNlcyBmb3IgJHZtJHtSRVNF
VH0iCiAgZm9yICgoaT0wOyBpPG5pY19jb3VudDsgaSsrKSk7IGRvCiAgICBuaWNfaWQ9IiQoZWNo
byAiJHZtX2pzb24iIHwganEgLXIgIi5uZXR3b3JrUHJvZmlsZS5uZXR3b3JrSW50ZXJmYWNlc1sk
aV0uaWQiKSIKICAgIHByaW1hcnlfbmljPSIkKGVjaG8gIiR2bV9qc29uIiB8IGpxIC1yICIubmV0
d29ya1Byb2ZpbGUubmV0d29ya0ludGVyZmFjZXNbJGldLnByaW1hcnkgLy8gZmFsc2UiKSIKICAg
IG5pY19uYW1lPSIke25pY19pZCMjKi99IgogICAgbmljX3JnPSIkKGVjaG8gIiRuaWNfaWQiIHwg
c2VkIC1uICdzIy4qcmVzb3VyY2VHcm91cHMvXChbXi9dKlwpL3Byb3ZpZGVycy9NaWNyb3NvZnQu
TmV0d29yay9uZXR3b3JrSW50ZXJmYWNlcy8uKiNcMSNwJykiCiAgICBwcmludGYgIiAgJTJkKSAl
LTMycyByZXNvdXJjZUdyb3VwPSVzIiAiJCgoaSsxKSkiICIkbmljX25hbWUiICIkbmljX3JnIgog
ICAgW1sgIiRwcmltYXJ5X25pYyIgPT0gInRydWUiIF1dICYmIHByaW50ZiAiICBwcmltYXJ5Igog
ICAgcHJpbnRmICJcbiIKICBkb25lCiAgY2hvaWNlPSIkKGFzayAiQ2hvb3NlIE5JQyBudW1iZXIi
ICIxIikiCiAgaWYgISBbWyAiJGNob2ljZSIgPX4gXlswLTldKyQgXV0gfHwgKCggY2hvaWNlIDwg
MSB8fCBjaG9pY2UgPiBuaWNfY291bnQgKSk7IHRoZW4KICAgIGVyciAiSW52YWxpZCBOSUMgY2hv
aWNlLiIKICAgIHJldHVybiAxCiAgZmkKCiAgbmljX2lkPSIkKGVjaG8gIiR2bV9qc29uIiB8IGpx
IC1yICIubmV0d29ya1Byb2ZpbGUubmV0d29ya0ludGVyZmFjZXNbJCgoY2hvaWNlLTEpKV0uaWQi
KSIKICBuaWNfbmFtZT0iJHtuaWNfaWQjIyovfSIKICBuaWNfcmc9IiQoZWNobyAiJG5pY19pZCIg
fCBzZWQgLW4gJ3MjLipyZXNvdXJjZUdyb3Vwcy9cKFteL10qXCkvcHJvdmlkZXJzL01pY3Jvc29m
dC5OZXR3b3JrL25ldHdvcmtJbnRlcmZhY2VzLy4qI1wxI3AnKSIKICBuaWNfbG9jPSIkKGF6IG5l
dHdvcmsgbmljIHNob3cgLS1pZHMgIiRuaWNfaWQiIC0tcXVlcnkgbG9jYXRpb24gLW8gdHN2KSIK
CiAgZWNobwogIGVjaG8gIiR7Qk9MRH1FeGlzdGluZyBJUCBjb25maWd1cmF0aW9ucyBvbiAkbmlj
X25hbWUke1JFU0VUfSIKICBheiBuZXR3b3JrIG5pYyBpcC1jb25maWcgbGlzdCAtLXJlc291cmNl
LWdyb3VwICIkbmljX3JnIiAtLW5pYy1uYW1lICIkbmljX25hbWUiIFwKICAgIC0tcXVlcnkgJ1td
LntOYW1lOm5hbWUsUHJpdmF0ZUlQOnByaXZhdGVJUEFkZHJlc3MsUHJpbWFyeTpwcmltYXJ5LFB1
YmxpY0lQOnB1YmxpY0lQQWRkcmVzcy5pZH0nIC1vIHRhYmxlIHx8IHRydWUKCiAgbG9jYWwgaXBj
b25maWcKICBpcGNvbmZpZz0iJChhc2sgIlNlY29uZGFyeSBJUCBjb25maWcgbmFtZSB0byB1c2Uv
Y3JlYXRlIiAiJERFRkFVTFRfSVBDT05GSUciKSIKCiAgc2V0X2NvbmYgUkcgIiRyZyIKICBzZXRf
Y29uZiBMT0NBVElPTiAiJG5pY19sb2MiCiAgc2V0X2NvbmYgVk1fTkFNRSAiJHZtIgogIHNldF9j
b25mIE5JQ19SRyAiJG5pY19yZyIKICBzZXRfY29uZiBOSUMgIiRuaWNfbmFtZSIKICBzZXRfY29u
ZiBJUENPTkZJRyAiJGlwY29uZmlnIgogIHNldF9jb25mIFBVQkxJQ19JUF9TS1UgIlN0YW5kYXJk
IgogIHNldF9jb25mIFBVQkxJQ19JUF9BTExPQ0FUSU9OICJTdGF0aWMiCiAgc2V0X2NvbmYgUElQ
X1BSRUZJWCAiJFBJUF9QUkVGSVgiCgogIGxvZyAiQXp1cmUgY29uZmlnIHNhdmVkLiIKICBlY2hv
CiAgc2hvd19jb25maWdfc2hvcnQKfQoKZ2V0X3B1YmxpY19pcF9mb3JfcGlwX25hbWUoKSB7CiAg
bG9jYWwgcGlwX25hbWU9IiQxIgogIGF6IG5ldHdvcmsgcHVibGljLWlwIHNob3cgLS1yZXNvdXJj
ZS1ncm91cCAiJFJHIiAtLW5hbWUgIiRwaXBfbmFtZSIgLS1xdWVyeSBpcEFkZHJlc3MgLW8gdHN2
IDI+L2Rldi9udWxsIHx8IHRydWUKfQoKZ2V0X3B1YmxpY19pcF9mb3JfcGlwX2lkKCkgewogIGxv
Y2FsIHBpcF9pZD0iJDEiCiAgW1sgLXogIiRwaXBfaWQiIHx8ICIkcGlwX2lkIiA9PSAibnVsbCIg
XV0gJiYgcmV0dXJuIDAKICBheiBuZXR3b3JrIHB1YmxpYy1pcCBzaG93IC0taWRzICIkcGlwX2lk
IiAtLXF1ZXJ5IGlwQWRkcmVzcyAtbyB0c3YgMj4vZGV2L251bGwgfHwgdHJ1ZQp9CgpnZXRfYXR0
YWNoZWRfcHVibGljX2lwX2lkKCkgewogIGF6IG5ldHdvcmsgbmljIGlwLWNvbmZpZyBzaG93IC0t
cmVzb3VyY2UtZ3JvdXAgIiROSUNfUkciIC0tbmljLW5hbWUgIiROSUMiIC0tbmFtZSAiJElQQ09O
RklHIiBcCiAgICAtLXF1ZXJ5IHB1YmxpY0lQQWRkcmVzcy5pZCAtbyB0c3YgMj4vZGV2L251bGwg
fHwgdHJ1ZQp9CgpnZXRfYXR0YWNoZWRfcHVibGljX2lwX25hbWUoKSB7CiAgZ2V0X2F0dGFjaGVk
X3B1YmxpY19pcF9pZCB8IGF3ayAtRi8gJ05Ge3ByaW50ICRORn0nIHx8IHRydWUKfQoKZ2V0X3Nl
Y29uZGFyeV9wcml2YXRlX2lwKCkgewogIGF6IG5ldHdvcmsgbmljIGlwLWNvbmZpZyBzaG93IC0t
cmVzb3VyY2UtZ3JvdXAgIiROSUNfUkciIC0tbmljLW5hbWUgIiROSUMiIC0tbmFtZSAiJElQQ09O
RklHIiBcCiAgICAtLXF1ZXJ5IHByaXZhdGVJUEFkZHJlc3MgLW8gdHN2IDI+L2Rldi9udWxsIHx8
IHRydWUKfQoKZW5zdXJlX2xpbnV4X3ByaXZhdGVfaXAoKSB7CiAgbG9jYWwgcHJpdmF0ZV9pcD0i
JDEiCiAgW1sgLXogIiRwcml2YXRlX2lwIiB8fCAiJHByaXZhdGVfaXAiID09ICJudWxsIiBdXSAm
JiB7IGVyciAiTm8gc2Vjb25kYXJ5IHByaXZhdGUgSVAgZm91bmQuIjsgcmV0dXJuIDE7IH0KCiAg
bG9jYWwgaWZhY2UgcHJlZml4CiAgaWZhY2U9IiQoaXAgcm91dGUgc2hvdyBkZWZhdWx0IDI+L2Rl
di9udWxsIHwgYXdrICd7cHJpbnQgJDU7IGV4aXR9JykiCiAgaWYgW1sgLXogIiRpZmFjZSIgXV07
IHRoZW4KICAgIGVyciAiQ291bGQgbm90IGRldGVjdCBkZWZhdWx0IG5ldHdvcmsgaW50ZXJmYWNl
LiIKICAgIHJldHVybiAxCiAgZmkKCiAgcHJlZml4PSIkKGlwIC1vIC1mIGluZXQgYWRkciBzaG93
ICIkaWZhY2UiIHNjb3BlIGdsb2JhbCB8IGF3ayAnTlI9PTEge3NwbGl0KCQ0LGEsIi8iKTsgcHJp
bnQgYVsyXX0nKSIKICBwcmVmaXg9IiR7cHJlZml4Oi0yNH0iCgogIGlmIGlwIC1vIC1mIGluZXQg
YWRkciBzaG93IGRldiAiJGlmYWNlIiB8IGdyZXAgLXF3ICIkcHJpdmF0ZV9pcCI7IHRoZW4KICAg
IGxvZyAiTGludXggYWxyZWFkeSBoYXMgc2Vjb25kYXJ5IHByaXZhdGUgSVAgJHByaXZhdGVfaXAg
b24gJGlmYWNlLiIKICBlbHNlCiAgICBpbmZvICJBZGRpbmcgc2Vjb25kYXJ5IHByaXZhdGUgSVAg
aW5zaWRlIExpbnV4OiAkcHJpdmF0ZV9pcC8kcHJlZml4IG9uICRpZmFjZSIKICAgIGlwIGFkZHIg
YWRkICIkcHJpdmF0ZV9pcC8kcHJlZml4IiBkZXYgIiRpZmFjZSIKICAgIGxvZyAiTGludXggSVAg
ZW5hYmxlZC4iCiAgZmkKfQoKY3JlYXRlX29yX3ZlcmlmeV9zZWNvbmRhcnkoKSB7CiAgbG9hZF9j
b25maWcKICBtaXNzaW5nX2NvbmZpZyBBWlVSRV9TVUJTQ1JJUFRJT05fSUQgUkcgTE9DQVRJT04g
TklDX1JHIE5JQyBJUENPTkZJRyB8fCByZXR1cm4gMQogIGF6IGFjY291bnQgc2V0IC0tc3Vic2Ny
aXB0aW9uICIkQVpVUkVfU1VCU0NSSVBUSU9OX0lEIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQoK
ICBpbmZvICJDaGVja2luZyBzZWNvbmRhcnkgSVAgY29uZmlnICckSVBDT05GSUcnIG9uIE5JQyAn
JE5JQycuLi4iCiAgbG9jYWwgaXBjZmdfanNvbiBleGlzdHMgcHJpbWFyeSBwaXBfbmFtZSBwcml2
YXRlX2lwIG5ld19waXAgcHVibGljX2lwCiAgaXBjZmdfanNvbj0iJChheiBuZXR3b3JrIG5pYyBp
cC1jb25maWcgc2hvdyAtLXJlc291cmNlLWdyb3VwICIkTklDX1JHIiAtLW5pYy1uYW1lICIkTklD
IiAtLW5hbWUgIiRJUENPTkZJRyIgLW8ganNvbiAyPi9kZXYvbnVsbCB8fCB0cnVlKSIKCiAgaWYg
W1sgLXogIiRpcGNmZ19qc29uIiBdXTsgdGhlbgogICAgaW5mbyAiU2Vjb25kYXJ5IElQIGNvbmZp
ZyBkb2VzIG5vdCBleGlzdC4gQ3JlYXRpbmcgaXQgbm93LiIKICAgIG5ld19waXA9IiRQSVBfUFJF
RklYLWluaXRpYWwtJChkYXRlICslWSVtJWQlSCVNJVMpIgogICAgYXogbmV0d29yayBwdWJsaWMt
aXAgY3JlYXRlIFwKICAgICAgLS1yZXNvdXJjZS1ncm91cCAiJFJHIiBcCiAgICAgIC0tbmFtZSAi
JG5ld19waXAiIFwKICAgICAgLS1sb2NhdGlvbiAiJExPQ0FUSU9OIiBcCiAgICAgIC0tc2t1ICIk
e1BVQkxJQ19JUF9TS1U6LVN0YW5kYXJkfSIgXAogICAgICAtLWFsbG9jYXRpb24tbWV0aG9kICIk
e1BVQkxJQ19JUF9BTExPQ0FUSU9OOi1TdGF0aWN9IiBcCiAgICAgIC0tdGFncyByZWZyZXNoaXA9
bWFuYWdlZCBcCiAgICAgID4vZGV2L251bGwKCiAgICBheiBuZXR3b3JrIG5pYyBpcC1jb25maWcg
Y3JlYXRlIFwKICAgICAgLS1yZXNvdXJjZS1ncm91cCAiJE5JQ19SRyIgXAogICAgICAtLW5pYy1u
YW1lICIkTklDIiBcCiAgICAgIC0tbmFtZSAiJElQQ09ORklHIiBcCiAgICAgIC0tcHJpdmF0ZS1p
cC1hZGRyZXNzLXZlcnNpb24gSVB2NCBcCiAgICAgIC0tcHVibGljLWlwLWFkZHJlc3MgIiRuZXdf
cGlwIiBcCiAgICAgID4vZGV2L251bGwKICBlbHNlCiAgICBwcmltYXJ5PSIkKGVjaG8gIiRpcGNm
Z19qc29uIiB8IGpxIC1yICcucHJpbWFyeSAvLyBmYWxzZScpIgogICAgaWYgW1sgIiRwcmltYXJ5
IiA9PSAidHJ1ZSIgXV07IHRoZW4KICAgICAgZXJyICInJElQQ09ORklHJyBpcyB0aGUgUFJJTUFS
WSBOSUMgY29uZmlnLiBSZWZ1c2luZyB0byB0b3VjaCBpdC4gVXNlIGEgc2Vjb25kYXJ5IGNvbmZp
ZyBuYW1lLiIKICAgICAgcmV0dXJuIDEKICAgIGZpCgogICAgcGlwX25hbWU9IiQoZ2V0X2F0dGFj
aGVkX3B1YmxpY19pcF9uYW1lKSIKICAgIGlmIFtbIC16ICIkcGlwX25hbWUiIHx8ICIkcGlwX25h
bWUiID09ICJudWxsIiBdXTsgdGhlbgogICAgICBpbmZvICJTZWNvbmRhcnkgY29uZmlnIGV4aXN0
cyBidXQgaGFzIG5vIHB1YmxpYyBJUC4gQ3JlYXRpbmcgYW5kIGF0dGFjaGluZyBvbmUuIgogICAg
ICBuZXdfcGlwPSIkUElQX1BSRUZJWC1pbml0aWFsLSQoZGF0ZSArJVklbSVkJUglTSVTKSIKICAg
ICAgYXogbmV0d29yayBwdWJsaWMtaXAgY3JlYXRlIFwKICAgICAgICAtLXJlc291cmNlLWdyb3Vw
ICIkUkciIFwKICAgICAgICAtLW5hbWUgIiRuZXdfcGlwIiBcCiAgICAgICAgLS1sb2NhdGlvbiAi
JExPQ0FUSU9OIiBcCiAgICAgICAgLS1za3UgIiR7UFVCTElDX0lQX1NLVTotU3RhbmRhcmR9IiBc
CiAgICAgICAgLS1hbGxvY2F0aW9uLW1ldGhvZCAiJHtQVUJMSUNfSVBfQUxMT0NBVElPTjotU3Rh
dGljfSIgXAogICAgICAgIC0tdGFncyByZWZyZXNoaXA9bWFuYWdlZCBcCiAgICAgICAgPi9kZXYv
bnVsbAogICAgICBheiBuZXR3b3JrIG5pYyBpcC1jb25maWcgdXBkYXRlIFwKICAgICAgICAtLXJl
c291cmNlLWdyb3VwICIkTklDX1JHIiBcCiAgICAgICAgLS1uaWMtbmFtZSAiJE5JQyIgXAogICAg
ICAgIC0tbmFtZSAiJElQQ09ORklHIiBcCiAgICAgICAgLS1wdWJsaWMtaXAtYWRkcmVzcyAiJG5l
d19waXAiIFwKICAgICAgICA+L2Rldi9udWxsCiAgICBmaQogIGZpCgogIHByaXZhdGVfaXA9IiQo
Z2V0X3NlY29uZGFyeV9wcml2YXRlX2lwKSIKICBwaXBfbmFtZT0iJChnZXRfYXR0YWNoZWRfcHVi
bGljX2lwX25hbWUpIgogIHB1YmxpY19pcD0iJChnZXRfcHVibGljX2lwX2Zvcl9waXBfbmFtZSAi
JHBpcF9uYW1lIikiCgogIGVjaG8KICBlY2hvICIke0JPTER9U2Vjb25kYXJ5IGNvbmZpZyByZWFk
eSR7UkVTRVR9IgogIGVjaG8gIiAgTklDOiAgICAgICAgICAgICAgJE5JQyIKICBlY2hvICIgIElQ
IGNvbmZpZzogICAgICAgICRJUENPTkZJRyIKICBlY2hvICIgIFByaXZhdGUgSVA6ICAgICAgICRw
cml2YXRlX2lwIgogIGVjaG8gIiAgUHVibGljIElQIG9iamVjdDogJHBpcF9uYW1lIgogIGVjaG8g
IiAgUHVibGljIElQOiAgICAgICAgJHB1YmxpY19pcCIKCiAgZW5zdXJlX2xpbnV4X3ByaXZhdGVf
aXAgIiRwcml2YXRlX2lwIgoKICBpZiBbWyAtbiAiJHtDRl9SRUNPUkRfSUQ6LX0iICYmIC1uICIk
e0NGX1pPTkVfSUQ6LX0iICYmIC1uICIke0NGX0FQSV9UT0tFTjotfSIgJiYgLW4gIiR7U1VCRE9N
QUlOOi19IiAmJiAtbiAiJHB1YmxpY19pcCIgXV07IHRoZW4KICAgIGlmIGFza195ZXNfbm8gIlVw
ZGF0ZSBDbG91ZGZsYXJlICRTVUJET01BSU4gdG8gY3VycmVudCBzZWNvbmRhcnkgcHVibGljIElQ
ICRwdWJsaWNfaXAgbm93IiAieSI7IHRoZW4KICAgICAgY2xvdWRmbGFyZV91cGRhdGVfcmVjb3Jk
ICIkcHVibGljX2lwIiB8fCByZXR1cm4gMQogICAgZmkKICBmaQp9CgpjZl9yZXF1ZXN0KCkgewog
IGxvY2FsIG1ldGhvZD0iJDEiIGVuZHBvaW50PSIkMiIgZGF0YT0iJHszOi19IgogIGlmIFtbIC1u
ICIkZGF0YSIgXV07IHRoZW4KICAgIGN1cmwgLXNTIC1YICIkbWV0aG9kIiAiaHR0cHM6Ly9hcGku
Y2xvdWRmbGFyZS5jb20vY2xpZW50L3Y0JGVuZHBvaW50IiBcCiAgICAgIC1IICJBdXRob3JpemF0
aW9uOiBCZWFyZXIgJENGX0FQSV9UT0tFTiIgXAogICAgICAtSCAiQ29udGVudC1UeXBlOiBhcHBs
aWNhdGlvbi9qc29uIiBcCiAgICAgIC0tZGF0YSAiJGRhdGEiCiAgZWxzZQogICAgY3VybCAtc1Mg
LVggIiRtZXRob2QiICJodHRwczovL2FwaS5jbG91ZGZsYXJlLmNvbS9jbGllbnQvdjQkZW5kcG9p
bnQiIFwKICAgICAgLUggIkF1dGhvcml6YXRpb246IEJlYXJlciAkQ0ZfQVBJX1RPS0VOIiBcCiAg
ICAgIC1IICJDb250ZW50LVR5cGU6IGFwcGxpY2F0aW9uL2pzb24iCiAgZmkKfQoKY2xvdWRmbGFy
ZV91cGRhdGVfcmVjb3JkKCkgewogIGxvY2FsIG5ld19pcD0iJDEiIHJlc3BvbnNlIHN1Y2Nlc3Mg
ZGF0YSB0dGwgcHJveGllZAogIGxvYWRfY29uZmlnCiAgbWlzc2luZ19jb25maWcgQ0ZfQVBJX1RP
S0VOIENGX1pPTkVfSUQgQ0ZfUkVDT1JEX0lEIFNVQkRPTUFJTiB8fCByZXR1cm4gMQogIHR0bD0i
JHtDRl9UVEw6LTYwfSIKICBwcm94aWVkPSIke0NGX1BST1hJRUQ6LWZhbHNlfSIKICBkYXRhPSIk
KGpxIC1uIFwKICAgIC0tYXJnIHR5cGUgIkEiIFwKICAgIC0tYXJnIG5hbWUgIiRTVUJET01BSU4i
IFwKICAgIC0tYXJnIGNvbnRlbnQgIiRuZXdfaXAiIFwKICAgIC0tYXJnanNvbiB0dGwgIiR0dGwi
IFwKICAgIC0tYXJnanNvbiBwcm94aWVkICIkcHJveGllZCIgXAogICAgJ3t0eXBlOiR0eXBlLG5h
bWU6JG5hbWUsY29udGVudDokY29udGVudCx0dGw6JHR0bCxwcm94aWVkOiRwcm94aWVkfScpIgoK
ICByZXNwb25zZT0iJChjZl9yZXF1ZXN0IFBBVENIICIvem9uZXMvJENGX1pPTkVfSUQvZG5zX3Jl
Y29yZHMvJENGX1JFQ09SRF9JRCIgIiRkYXRhIikiCiAgc3VjY2Vzcz0iJChlY2hvICIkcmVzcG9u
c2UiIHwganEgLXIgJy5zdWNjZXNzIC8vIGZhbHNlJyAyPi9kZXYvbnVsbCkiCiAgaWYgW1sgIiRz
dWNjZXNzIiAhPSAidHJ1ZSIgXV07IHRoZW4KICAgIGVyciAiQ2xvdWRmbGFyZSB1cGRhdGUgZmFp
bGVkOiIKICAgIGVjaG8gIiRyZXNwb25zZSIgfCBqcSAuIDI+L2Rldi9udWxsIHx8IGVjaG8gIiRy
ZXNwb25zZSIKICAgIHJldHVybiAxCiAgZmkKICBsb2cgIkNsb3VkZmxhcmUgdXBkYXRlZDogJFNV
QkRPTUFJTiAtPiAkbmV3X2lwIgp9CgpjbG91ZGZsYXJlX3NldHVwKCkgewogIGxvYWRfY29uZmln
CiAgbG9jYWwgdG9rZW4gZG9tYWluIHN1YmRvbWFpbiB6b25lX2pzb24gem9uZV9pZCByZWNvcmRf
anNvbiByZWNvcmRfaWQgcmVjb3JkX2NvdW50IGNyZWF0ZV9hbnN3ZXIgY3VycmVudF9waXAgY3Vy
cmVudF9pcCBkYXRhIHJlc3BvbnNlIHR0bCBwcm94aWVkCgogIGVjaG8KICBlY2hvICIke0JPTER9
Q2xvdWRmbGFyZSBzZXR1cCR7UkVTRVR9IgogIGVjaG8gIlRva2VuIHBlcm1pc3Npb24gbmVlZGVk
OiBab25lOkROUzpFZGl0IGFuZCBab25lOlpvbmU6UmVhZCBmb3IgeW91ciBkb21haW4uIgoKICBp
ZiBbWyAtbiAiJHtDRl9BUElfVE9LRU46LX0iIF1dOyB0aGVuCiAgICBpZiBhc2tfeWVzX25vICJL
ZWVwIGV4aXN0aW5nIENsb3VkZmxhcmUgdG9rZW4gJChtYXNrICIkQ0ZfQVBJX1RPS0VOIikiICJ5
IjsgdGhlbgogICAgICB0b2tlbj0iJENGX0FQSV9UT0tFTiIKICAgIGVsc2UKICAgICAgdG9rZW49
IiQoYXNrX3NlY3JldCAiUGFzdGUgQ2xvdWRmbGFyZSBBUEkgdG9rZW4iKSIKICAgIGZpCiAgZWxz
ZQogICAgdG9rZW49IiQoYXNrX3NlY3JldCAiUGFzdGUgQ2xvdWRmbGFyZSBBUEkgdG9rZW4iKSIK
ICBmaQogIFtbIC16ICIkdG9rZW4iIF1dICYmIHsgZXJyICJDbG91ZGZsYXJlIHRva2VuIGNhbm5v
dCBiZSBlbXB0eS4iOyByZXR1cm4gMTsgfQogIHNldF9jb25mIENGX0FQSV9UT0tFTiAiJHRva2Vu
IgogIENGX0FQSV9UT0tFTj0iJHRva2VuIgoKICBkb21haW49IiQoYXNrICJSb290IGRvbWFpbiAv
IHpvbmUgbmFtZSIgIiR7RE9NQUlOOi1leGFtcGxlLmNvbX0iKSIKICBbWyAiJGRvbWFpbiIgPT0g
ImV4YW1wbGUuY29tIiB8fCAteiAiJGRvbWFpbiIgXV0gJiYgeyBlcnIgIlBsZWFzZSBlbnRlciB5
b3VyIHJlYWwgcm9vdCBkb21haW4sIGxpa2UgeW91cmRvbWFpbi5jb20iOyByZXR1cm4gMTsgfQog
IHNldF9jb25mIERPTUFJTiAiJGRvbWFpbiIKICBET01BSU49IiRkb21haW4iCgogIHpvbmVfanNv
bj0iJChjZl9yZXF1ZXN0IEdFVCAiL3pvbmVzP25hbWU9JERPTUFJTiIpIgogIHpvbmVfaWQ9IiQo
ZWNobyAiJHpvbmVfanNvbiIgfCBqcSAtciAnLnJlc3VsdFswXS5pZCAvLyBlbXB0eScgMj4vZGV2
L251bGwpIgogIGlmIFtbIC16ICIkem9uZV9pZCIgXV07IHRoZW4KICAgIGVyciAiQ291bGQgbm90
IGZpbmQgQ2xvdWRmbGFyZSB6b25lIGZvciAkRE9NQUlOLiBBUEkgcmVzcG9uc2U6IgogICAgZWNo
byAiJHpvbmVfanNvbiIgfCBqcSAuIDI+L2Rldi9udWxsIHx8IGVjaG8gIiR6b25lX2pzb24iCiAg
ICByZXR1cm4gMQogIGZpCiAgc2V0X2NvbmYgQ0ZfWk9ORV9JRCAiJHpvbmVfaWQiCiAgQ0ZfWk9O
RV9JRD0iJHpvbmVfaWQiCgogIHN1YmRvbWFpbj0iJChhc2sgIkZ1bGwgc3ViZG9tYWluIGZvciBW
TEVTUyIgIiR7U1VCRE9NQUlOOi12bGVzcy4kRE9NQUlOfSIpIgogIFtbIC16ICIkc3ViZG9tYWlu
IiBdXSAmJiB7IGVyciAiU3ViZG9tYWluIGNhbm5vdCBiZSBlbXB0eS4iOyByZXR1cm4gMTsgfQog
IHNldF9jb25mIFNVQkRPTUFJTiAiJHN1YmRvbWFpbiIKICBTVUJET01BSU49IiRzdWJkb21haW4i
CgogIHR0bD0iJChhc2sgIkNsb3VkZmxhcmUgVFRMIHNlY29uZHMiICIke0NGX1RUTDotNjB9Iiki
CiAgW1sgIiR0dGwiID1+IF5bMC05XSskIF1dIHx8IHR0bD0iNjAiCiAgc2V0X2NvbmYgQ0ZfVFRM
ICIkdHRsIgogIENGX1RUTD0iJHR0bCIKCiAgc2V0X2NvbmYgQ0ZfUFJPWElFRCAiZmFsc2UiCiAg
Q0ZfUFJPWElFRD0iZmFsc2UiCgogIHJlY29yZF9qc29uPSIkKGNmX3JlcXVlc3QgR0VUICIvem9u
ZXMvJENGX1pPTkVfSUQvZG5zX3JlY29yZHM/dHlwZT1BJm5hbWU9JFNVQkRPTUFJTiIpIgogIHJl
Y29yZF9jb3VudD0iJChlY2hvICIkcmVjb3JkX2pzb24iIHwganEgJy5yZXN1bHQgfCBsZW5ndGgn
IDI+L2Rldi9udWxsIHx8IGVjaG8gMCkiCgogIGlmIFtbICIkcmVjb3JkX2NvdW50IiAtZ3QgMCBd
XTsgdGhlbgogICAgcmVjb3JkX2lkPSIkKGVjaG8gIiRyZWNvcmRfanNvbiIgfCBqcSAtciAnLnJl
c3VsdFswXS5pZCcpIgogICAgc2V0X2NvbmYgQ0ZfUkVDT1JEX0lEICIkcmVjb3JkX2lkIgogICAg
bG9nICJGb3VuZCBleGlzdGluZyBBIHJlY29yZCBmb3IgJFNVQkRPTUFJTi4iCiAgZWxzZQogICAg
d2FybiAiTm8gQSByZWNvcmQgZm91bmQgZm9yICRTVUJET01BSU4uIgogICAgbG9hZF9jb25maWcK
ICAgIGN1cnJlbnRfcGlwPSIkKGdldF9hdHRhY2hlZF9wdWJsaWNfaXBfaWQgMj4vZGV2L251bGwg
fHwgdHJ1ZSkiCiAgICBjdXJyZW50X2lwPSIiCiAgICBpZiBbWyAtbiAiJGN1cnJlbnRfcGlwIiBd
XTsgdGhlbgogICAgICBjdXJyZW50X2lwPSIkKGdldF9wdWJsaWNfaXBfZm9yX3BpcF9pZCAiJGN1
cnJlbnRfcGlwIikiCiAgICBmaQogICAgY3VycmVudF9pcD0iJChhc2sgIkluaXRpYWwgSVAgZm9y
IG5ldyBBIHJlY29yZCIgIiR7Y3VycmVudF9pcDotfSIpIgogICAgW1sgLXogIiRjdXJyZW50X2lw
IiBdXSAmJiB7IGVyciAiSW5pdGlhbCBJUCBjYW5ub3QgYmUgZW1wdHkuIjsgcmV0dXJuIDE7IH0K
CiAgICBpZiBhc2tfeWVzX25vICJDcmVhdGUgRE5TLW9ubHkgQSByZWNvcmQgJFNVQkRPTUFJTiAt
PiAkY3VycmVudF9pcCIgInkiOyB0aGVuCiAgICAgIGRhdGE9IiQoanEgLW4gXAogICAgICAgIC0t
YXJnIHR5cGUgIkEiIFwKICAgICAgICAtLWFyZyBuYW1lICIkU1VCRE9NQUlOIiBcCiAgICAgICAg
LS1hcmcgY29udGVudCAiJGN1cnJlbnRfaXAiIFwKICAgICAgICAtLWFyZ2pzb24gdHRsICIkdHRs
IiBcCiAgICAgICAgLS1hcmdqc29uIHByb3hpZWQgZmFsc2UgXAogICAgICAgICd7dHlwZTokdHlw
ZSxuYW1lOiRuYW1lLGNvbnRlbnQ6JGNvbnRlbnQsdHRsOiR0dGwscHJveGllZDokcHJveGllZH0n
KSIKICAgICAgcmVzcG9uc2U9IiQoY2ZfcmVxdWVzdCBQT1NUICIvem9uZXMvJENGX1pPTkVfSUQv
ZG5zX3JlY29yZHMiICIkZGF0YSIpIgogICAgICBpZiBbWyAiJChlY2hvICIkcmVzcG9uc2UiIHwg
anEgLXIgJy5zdWNjZXNzIC8vIGZhbHNlJykiICE9ICJ0cnVlIiBdXTsgdGhlbgogICAgICAgIGVy
ciAiQ291bGQgbm90IGNyZWF0ZSBETlMgcmVjb3JkOiIKICAgICAgICBlY2hvICIkcmVzcG9uc2Ui
IHwganEgLiAyPi9kZXYvbnVsbCB8fCBlY2hvICIkcmVzcG9uc2UiCiAgICAgICAgcmV0dXJuIDEK
ICAgICAgZmkKICAgICAgcmVjb3JkX2lkPSIkKGVjaG8gIiRyZXNwb25zZSIgfCBqcSAtciAnLnJl
c3VsdC5pZCcpIgogICAgICBzZXRfY29uZiBDRl9SRUNPUkRfSUQgIiRyZWNvcmRfaWQiCiAgICAg
IGxvZyAiQ3JlYXRlZCBBIHJlY29yZC4iCiAgICBlbHNlCiAgICAgIGVyciAiQ2xvdWRmbGFyZSBz
ZXR1cCBjYW5jZWxsZWQuIgogICAgICByZXR1cm4gMQogICAgZmkKICBmaQoKICBsb2cgIkNsb3Vk
ZmxhcmUgY29uZmlnIHNhdmVkLiIKfQoKcmVmcmVzaF9pcCgpIHsKICBRVUlFVD0iJHtRVUlFVDot
MH0iCiAgbG9hZF9jb25maWcKICBtaXNzaW5nX2NvbmZpZyBBWlVSRV9TVUJTQ1JJUFRJT05fSUQg
UkcgTE9DQVRJT04gTklDX1JHIE5JQyBJUENPTkZJRyBDRl9BUElfVE9LRU4gQ0ZfWk9ORV9JRCBD
Rl9SRUNPUkRfSUQgU1VCRE9NQUlOIHx8IHJldHVybiAxCgogIGlmICEgYXogYWNjb3VudCBzaG93
ID4vZGV2L251bGwgMj4mMTsgdGhlbgogICAgZXJyICJBenVyZSBDTEkgaXMgbm90IGxvZ2dlZCBp
biBmb3Igcm9vdC4gUnVuIHRoZSBzZXR1cCBtZW51IGFuZCBjaG9vc2UgQXp1cmUgbG9naW4vZGlz
Y292ZXJ5LiIKICAgIHJldHVybiAxCiAgZmkKICBheiBhY2NvdW50IHNldCAtLXN1YnNjcmlwdGlv
biAiJEFaVVJFX1NVQlNDUklQVElPTl9JRCIgPi9kZXYvbnVsbAoKICBsb2NhbCBwcmltYXJ5IHBy
aXZhdGVfaXAgb2xkX3BpcCBvbGRfcGlwX2lkIG9sZF9wcml2YXRlIG5ld19waXAgbmV3X3B1Ymxp
Y19pcCBjZl9vawogIHByaW1hcnk9IiQoYXogbmV0d29yayBuaWMgaXAtY29uZmlnIHNob3cgLS1y
ZXNvdXJjZS1ncm91cCAiJE5JQ19SRyIgLS1uaWMtbmFtZSAiJE5JQyIgLS1uYW1lICIkSVBDT05G
SUciIC0tcXVlcnkgJ3ByaW1hcnknIC1vIHRzdiAyPi9kZXYvbnVsbCB8fCB0cnVlKSIKICBpZiBb
WyAteiAiJHByaW1hcnkiIF1dOyB0aGVuCiAgICBlcnIgIklQIGNvbmZpZyAnJElQQ09ORklHJyBk
b2VzIG5vdCBleGlzdC4gUnVuIHNlY29uZGFyeSBJUCBzZXR1cCBmaXJzdC4iCiAgICByZXR1cm4g
MQogIGZpCiAgaWYgW1sgIiRwcmltYXJ5IiA9PSAidHJ1ZSIgXV07IHRoZW4KICAgIGVyciAiUmVm
dXNpbmcgdG8gcm90YXRlIHByaW1hcnkgSVAgY29uZmlnICckSVBDT05GSUcnLiIKICAgIHJldHVy
biAxCiAgZmkKCiAgb2xkX3BpcF9pZD0iJChnZXRfYXR0YWNoZWRfcHVibGljX2lwX2lkKSIKICBv
bGRfcGlwPSIkKGVjaG8gIiRvbGRfcGlwX2lkIiB8IGF3ayAtRi8gJ05Ge3ByaW50ICRORn0nKSIK
ICBvbGRfcHJpdmF0ZT0iJChnZXRfc2Vjb25kYXJ5X3ByaXZhdGVfaXApIgoKICBuZXdfcGlwPSIk
UElQX1BSRUZJWC0kKGRhdGUgKyVZJW0lZCVIJU0lUykiCiAgaW5mbyAiQ3JlYXRpbmcgbmV3IEF6
dXJlIFB1YmxpYyBJUDogJG5ld19waXAiCiAgYXogbmV0d29yayBwdWJsaWMtaXAgY3JlYXRlIFwK
ICAgIC0tcmVzb3VyY2UtZ3JvdXAgIiRSRyIgXAogICAgLS1uYW1lICIkbmV3X3BpcCIgXAogICAg
LS1sb2NhdGlvbiAiJExPQ0FUSU9OIiBcCiAgICAtLXNrdSAiJHtQVUJMSUNfSVBfU0tVOi1TdGFu
ZGFyZH0iIFwKICAgIC0tYWxsb2NhdGlvbi1tZXRob2QgIiR7UFVCTElDX0lQX0FMTE9DQVRJT046
LVN0YXRpY30iIFwKICAgIC0tdGFncyByZWZyZXNoaXA9bWFuYWdlZCBcCiAgICA+L2Rldi9udWxs
CgogIG5ld19wdWJsaWNfaXA9IiQoZ2V0X3B1YmxpY19pcF9mb3JfcGlwX25hbWUgIiRuZXdfcGlw
IikiCiAgaWYgW1sgLXogIiRuZXdfcHVibGljX2lwIiB8fCAiJG5ld19wdWJsaWNfaXAiID09ICJu
dWxsIiBdXTsgdGhlbgogICAgZXJyICJGYWlsZWQgdG8gcmVhZCBuZXcgcHVibGljIElQLiBEZWxl
dGluZyAkbmV3X3BpcC4iCiAgICBheiBuZXR3b3JrIHB1YmxpYy1pcCBkZWxldGUgLS1yZXNvdXJj
ZS1ncm91cCAiJFJHIiAtLW5hbWUgIiRuZXdfcGlwIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQog
ICAgcmV0dXJuIDEKICBmaQogIGxvZyAiTmV3IHB1YmxpYyBJUDogJG5ld19wdWJsaWNfaXAiCgog
IGluZm8gIkF0dGFjaGluZyBuZXcgcHVibGljIElQIHRvIHNlY29uZGFyeSBjb25maWcgJyRJUENP
TkZJRycuLi4iCiAgYXogbmV0d29yayBuaWMgaXAtY29uZmlnIHVwZGF0ZSBcCiAgICAtLXJlc291
cmNlLWdyb3VwICIkTklDX1JHIiBcCiAgICAtLW5pYy1uYW1lICIkTklDIiBcCiAgICAtLW5hbWUg
IiRJUENPTkZJRyIgXAogICAgLS1wdWJsaWMtaXAtYWRkcmVzcyAiJG5ld19waXAiIFwKICAgID4v
ZGV2L251bGwKCiAgcHJpdmF0ZV9pcD0iJChnZXRfc2Vjb25kYXJ5X3ByaXZhdGVfaXApIgogIGVu
c3VyZV9saW51eF9wcml2YXRlX2lwICIkcHJpdmF0ZV9pcCIgfHwgdHJ1ZQoKICBpbmZvICJVcGRh
dGluZyBDbG91ZGZsYXJlOiAkU1VCRE9NQUlOIC0+ICRuZXdfcHVibGljX2lwIgogIGlmIGNsb3Vk
ZmxhcmVfdXBkYXRlX3JlY29yZCAiJG5ld19wdWJsaWNfaXAiOyB0aGVuCiAgICBjZl9vaz0xCiAg
ZWxzZQogICAgY2Zfb2s9MAogIGZpCgogIGlmIFtbICIkY2Zfb2siICE9ICIxIiBdXTsgdGhlbgog
ICAgd2FybiAiUm9sbGluZyBiYWNrIEF6dXJlIGF0dGFjaG1lbnQgYmVjYXVzZSBDbG91ZGZsYXJl
IGZhaWxlZC4iCiAgICBpZiBbWyAtbiAiJG9sZF9waXBfaWQiICYmICIkb2xkX3BpcF9pZCIgIT0g
Im51bGwiIF1dOyB0aGVuCiAgICAgIGF6IG5ldHdvcmsgbmljIGlwLWNvbmZpZyB1cGRhdGUgXAog
ICAgICAgIC0tcmVzb3VyY2UtZ3JvdXAgIiROSUNfUkciIFwKICAgICAgICAtLW5pYy1uYW1lICIk
TklDIiBcCiAgICAgICAgLS1uYW1lICIkSVBDT05GSUciIFwKICAgICAgICAtLXB1YmxpYy1pcC1h
ZGRyZXNzICIkb2xkX3BpcF9pZCIgXAogICAgICAgID4vZGV2L251bGwgfHwgdHJ1ZQogICAgZmkK
ICAgIGF6IG5ldHdvcmsgcHVibGljLWlwIGRlbGV0ZSAtLXJlc291cmNlLWdyb3VwICIkUkciIC0t
bmFtZSAiJG5ld19waXAiID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgICByZXR1cm4gMQogIGZp
CgogIGlmIFtbIC1uICIkb2xkX3BpcCIgJiYgIiRvbGRfcGlwIiAhPSAibnVsbCIgJiYgIiRvbGRf
cGlwIiAhPSAiJG5ld19waXAiIF1dOyB0aGVuCiAgICBpZiBbWyAiJG9sZF9waXAiID09ICIkUElQ
X1BSRUZJWCIqIF1dOyB0aGVuCiAgICAgIGluZm8gIkRlbGV0aW5nIG9sZCBtYW5hZ2VkIEF6dXJl
IFB1YmxpYyBJUDogJG9sZF9waXAiCiAgICAgIGF6IG5ldHdvcmsgcHVibGljLWlwIGRlbGV0ZSAt
LWlkcyAiJG9sZF9waXBfaWQiID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgICBlbHNlCiAgICAg
IHdhcm4gIk9sZCBwdWJsaWMgSVAgJyRvbGRfcGlwJyB3YXMgbm90IGNyZWF0ZWQgYnkgdGhpcyB0
b29sLCBzbyBJIGRpZCBub3QgZGVsZXRlIGl0LiBEZWxldGUgbWFudWFsbHkgaWYgeW91IHdhbnQu
IgogICAgZmkKICBmaQoKICBpZiBbWyAtbiAiJG9sZF9wcml2YXRlIiAmJiAiJG9sZF9wcml2YXRl
IiAhPSAiJHByaXZhdGVfaXAiIF1dOyB0aGVuCiAgICBsb2NhbCBpZmFjZSBwcmVmaXgKICAgIGlm
YWNlPSIkKGlwIHJvdXRlIHNob3cgZGVmYXVsdCAyPi9kZXYvbnVsbCB8IGF3ayAne3ByaW50ICQ1
OyBleGl0fScpIgogICAgcHJlZml4PSIkKGlwIC1vIC1mIGluZXQgYWRkciBzaG93ICIkaWZhY2Ui
IHNjb3BlIGdsb2JhbCB8IGF3ayAnTlI9PTEge3NwbGl0KCQ0LGEsIi8iKTsgcHJpbnQgYVsyXX0n
KSIKICAgIHByZWZpeD0iJHtwcmVmaXg6LTI0fSIKICAgIGlwIGFkZHIgZGVsICIkb2xkX3ByaXZh
dGUvJHByZWZpeCIgZGV2ICIkaWZhY2UiID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgZmkKCiAg
bG9nICJEb25lOiAkU1VCRE9NQUlOIG5vdyBwb2ludHMgdG8gJG5ld19wdWJsaWNfaXAiCn0KCm5v
cm1hbGl6ZV9pbnRlcnZhbCgpIHsKICBsb2NhbCB4PSIkMSIgbgogIHg9IiQoZWNobyAiJHgiIHwg
dHIgJ1s6dXBwZXI6XScgJ1s6bG93ZXI6XScgfCB0ciAtZCAnICcpIgogIGNhc2UgIiR4IiBpbgog
ICAgKm1pbnV0ZXMpIG49IiR7eCVtaW51dGVzfSI7IGVjaG8gIiR7bn1taW4iIDs7CiAgICAqbWlu
dXRlKSAgbj0iJHt4JW1pbnV0ZX0iOyAgZWNobyAiJHtufW1pbiIgOzsKICAgICptaW5zKSAgICBu
PSIke3glbWluc30iOyAgICBlY2hvICIke259bWluIiA7OwogICAgKm1pbikgICAgIG49IiR7eCVt
aW59IjsgICAgIGVjaG8gIiR7bn1taW4iIDs7CiAgICAqbSkgICAgICAgbj0iJHt4JW19IjsgICAg
ICAgZWNobyAiJHtufW1pbiIgOzsKICAgICpob3VycykgICBuPSIke3glaG91cnN9IjsgICBlY2hv
ICIke259aCIgOzsKICAgICpob3VyKSAgICBuPSIke3glaG91cn0iOyAgICBlY2hvICIke259aCIg
OzsKICAgICpocnMpICAgICBuPSIke3glaHJzfSI7ICAgICBlY2hvICIke259aCIgOzsKICAgICpo
cikgICAgICBuPSIke3glaHJ9IjsgICAgICBlY2hvICIke259aCIgOzsKICAgICpoKSAgICAgICBu
PSIke3glaH0iOyAgICAgICBlY2hvICIke259aCIgOzsKICAgICpzZWNvbmRzKSBuPSIke3glc2Vj
b25kc30iOyBlY2hvICIke259cyIgOzsKICAgICpzZWNvbmQpICBuPSIke3glc2Vjb25kfSI7ICBl
Y2hvICIke259cyIgOzsKICAgICpzZWMpICAgICBuPSIke3glc2VjfSI7ICAgICBlY2hvICIke259
cyIgOzsKICAgICpzKSAgICAgICBuPSIke3glc30iOyAgICAgICBlY2hvICIke259cyIgOzsKICAg
ICopCiAgICAgIGlmIFtbICIkeCIgPX4gXlswLTldKyQgXV07IHRoZW4gZWNobyAiJHt4fW1pbiI7
IGVsc2UgZWNobyAiIjsgZmkKICAgICAgOzsKICBlc2FjCn0KCnNldHVwX3RpbWVyKCkgewogIGlu
c3RhbGxfc2VsZl9hbmRfd3JhcHBlciB8fCByZXR1cm4gMQogIGxvY2FsIHJhdyBpbnRlcnZhbAog
IHJhdz0iJChhc2sgIlJlZnJlc2ggaW50ZXJ2YWwsIGV4YW1wbGVzOiAzMG0sIDFoLCA5MG0sIDZo
IiAiMWgiKSIKICBpbnRlcnZhbD0iJChub3JtYWxpemVfaW50ZXJ2YWwgIiRyYXciKSIKICBpZiBb
WyAteiAiJGludGVydmFsIiB8fCAhICIkaW50ZXJ2YWwiID1+IF5bMC05XSsoc3xtaW58aCkkIF1d
OyB0aGVuCiAgICBlcnIgIkludmFsaWQgaW50ZXJ2YWwuIFVzZSBleGFtcGxlcyBsaWtlIDMwbSwg
MWgsIDkwbS4iCiAgICByZXR1cm4gMQogIGZpCgogIGNhdCA+ICIvZXRjL3N5c3RlbWQvc3lzdGVt
LyRTRVJWSUNFX05BTUUiIDw8RU9GMgpbVW5pdF0KRGVzY3JpcHRpb249UmVmcmVzaCBBenVyZSBz
ZWNvbmRhcnkgUHVibGljIElQIGFuZCBDbG91ZGZsYXJlIEROUwpXYW50cz1uZXR3b3JrLW9ubGlu
ZS50YXJnZXQKQWZ0ZXI9bmV0d29yay1vbmxpbmUudGFyZ2V0CgpbU2VydmljZV0KVHlwZT1vbmVz
aG90CkV4ZWNTdGFydD0kTUFOQUdFUiAtLXJlZnJlc2ggLS1xdWlldApFT0YyCgogIGNhdCA+ICIv
ZXRjL3N5c3RlbWQvc3lzdGVtLyRUSU1FUl9OQU1FIiA8PEVPRjIKW1VuaXRdCkRlc2NyaXB0aW9u
PVJ1biByZWZyZXNoaXAgYXV0b21hdGljYWxseQoKW1RpbWVyXQpPbkJvb3RTZWM9Mm1pbgpPblVu
aXRBY3RpdmVTZWM9JGludGVydmFsCkFjY3VyYWN5U2VjPTMwcwpQZXJzaXN0ZW50PXRydWUKVW5p
dD0kU0VSVklDRV9OQU1FCgpbSW5zdGFsbF0KV2FudGVkQnk9dGltZXJzLnRhcmdldApFT0YyCgog
IHN5c3RlbWN0bCBkYWVtb24tcmVsb2FkCiAgc3lzdGVtY3RsIGVuYWJsZSAtLW5vdyAiJFRJTUVS
X05BTUUiCiAgbG9nICJBdXRvIHJlZnJlc2ggZW5hYmxlZCBldmVyeSAkaW50ZXJ2YWwuIgogIHN5
c3RlbWN0bCBsaXN0LXRpbWVycyAiJFRJTUVSX05BTUUiIC0tbm8tcGFnZXIgfHwgdHJ1ZQp9Cgpk
aXNhYmxlX3RpbWVyKCkgewogIHN5c3RlbWN0bCBkaXNhYmxlIC0tbm93ICIkVElNRVJfTkFNRSIg
Pi9kZXYvbnVsbCAyPiYxIHx8IHRydWUKICBybSAtZiAiL2V0Yy9zeXN0ZW1kL3N5c3RlbS8kVElN
RVJfTkFNRSIgIi9ldGMvc3lzdGVtZC9zeXN0ZW0vJFNFUlZJQ0VfTkFNRSIKICBzeXN0ZW1jdGwg
ZGFlbW9uLXJlbG9hZAogIGxvZyAiQXV0byByZWZyZXNoIGRpc2FibGVkLiIKfQoKc2hvd19jb25m
aWdfc2hvcnQoKSB7CiAgbG9hZF9jb25maWcKICBlY2hvICIke0JPTER9U2F2ZWQgY29uZmlnJHtS
RVNFVH0iCiAgZWNobyAiICBBenVyZSBzdWJzY3JpcHRpb246ICR7QVpVUkVfU1VCU0NSSVBUSU9O
X05BTUU6LX0gJHtBWlVSRV9TVUJTQ1JJUFRJT05fSUQ6LX0iCiAgZWNobyAiICBWTTogICAgICAg
ICAgICAgICAgICR7Vk1fTkFNRTotfSIKICBlY2hvICIgIFZNIHJlc291cmNlIGdyb3VwOiAgJHtS
RzotfSIKICBlY2hvICIgIExvY2F0aW9uOiAgICAgICAgICAgJHtMT0NBVElPTjotfSIKICBlY2hv
ICIgIE5JQyByZXNvdXJjZSBncm91cDogJHtOSUNfUkc6LX0iCiAgZWNobyAiICBOSUM6ICAgICAg
ICAgICAgICAgICR7TklDOi19IgogIGVjaG8gIiAgU2Vjb25kYXJ5IGNvbmZpZzogICAke0lQQ09O
RklHOi19IgogIGVjaG8gIiAgRG9tYWluOiAgICAgICAgICAgICAke0RPTUFJTjotfSIKICBlY2hv
ICIgIFN1YmRvbWFpbjogICAgICAgICAgJHtTVUJET01BSU46LX0iCiAgZWNobyAiICBDRiBab25l
IElEOiAgICAgICAgICR7Q0ZfWk9ORV9JRDotfSIKICBlY2hvICIgIENGIFJlY29yZCBJRDogICAg
ICAgJHtDRl9SRUNPUkRfSUQ6LX0iCiAgaWYgW1sgLW4gIiR7Q0ZfQVBJX1RPS0VOOi19IiBdXTsg
dGhlbgogICAgZWNobyAiICBDRiBUb2tlbjogICAgICAgICAgICQobWFzayAiJENGX0FQSV9UT0tF
TiIpIgogIGZpCn0KCnN0YXR1cygpIHsKICBsb2FkX2NvbmZpZwogIHNob3dfY29uZmlnX3Nob3J0
CiAgZWNobwoKICBpZiByZXF1aXJlX2NtZCBheiAmJiBheiBhY2NvdW50IHNob3cgPi9kZXYvbnVs
bCAyPiYxICYmIFtbIC1uICIke05JQ19SRzotfSIgJiYgLW4gIiR7TklDOi19IiAmJiAtbiAiJHtJ
UENPTkZJRzotfSIgXV07IHRoZW4KICAgIGVjaG8gIiR7Qk9MRH1BenVyZSBzZWNvbmRhcnkgSVAg
c3RhdHVzJHtSRVNFVH0iCiAgICBsb2NhbCBwaXBfaWQgcGlwIHByaXZhdGUgcHVibGljCiAgICBw
cml2YXRlPSIkKGdldF9zZWNvbmRhcnlfcHJpdmF0ZV9pcCkiCiAgICBwaXBfaWQ9IiQoZ2V0X2F0
dGFjaGVkX3B1YmxpY19pcF9pZCkiCiAgICBwaXA9IiQoZWNobyAiJHBpcF9pZCIgfCBhd2sgLUYv
ICdORntwcmludCAkTkZ9JykiCiAgICBwdWJsaWM9IiQoZ2V0X3B1YmxpY19pcF9mb3JfcGlwX2lk
ICIkcGlwX2lkIikiCiAgICBlY2hvICIgIFByaXZhdGUgSVA6ICAgICAgICR7cHJpdmF0ZTotbm90
IGZvdW5kfSIKICAgIGVjaG8gIiAgUHVibGljIElQIG9iamVjdDogJHtwaXA6LW5vdCBmb3VuZH0i
CiAgICBlY2hvICIgIFB1YmxpYyBJUDogICAgICAgICR7cHVibGljOi1ub3QgZm91bmR9IgogIGVs
c2UKICAgIHdhcm4gIkF6dXJlIHN0YXR1cyB1bmF2YWlsYWJsZS4gTG9naW4vY29uZmlnIG1heSBi
ZSBtaXNzaW5nLiIKICBmaQoKICBlY2hvCiAgaWYgW1sgLW4gIiR7U1VCRE9NQUlOOi19IiBdXTsg
dGhlbgogICAgZWNobyAiJHtCT0xEfUROUyBjaGVjayR7UkVTRVR9IgogICAgZWNobyAiICBkaWcg
K3Nob3J0ICRTVUJET01BSU46ICQoZGlnICtzaG9ydCAiJFNVQkRPTUFJTiIgQSAyPi9kZXYvbnVs
bCB8IHBhc3RlIC1zZCAnLCcgLSB8fCB0cnVlKSIKICBmaQoKICBlY2hvCiAgZWNobyAiJHtCT0xE
fVRpbWVyIHN0YXR1cyR7UkVTRVR9IgogIHN5c3RlbWN0bCBpcy1lbmFibGVkICIkVElNRVJfTkFN
RSIgPi9kZXYvbnVsbCAyPiYxICYmIGVjaG8gIiAgRW5hYmxlZDogeWVzIiB8fCBlY2hvICIgIEVu
YWJsZWQ6IG5vIgogIHN5c3RlbWN0bCBpcy1hY3RpdmUgIiRUSU1FUl9OQU1FIiA+L2Rldi9udWxs
IDI+JjEgJiYgZWNobyAiICBBY3RpdmU6ICB5ZXMiIHx8IGVjaG8gIiAgQWN0aXZlOiAgbm8iCiAg
c3lzdGVtY3RsIGxpc3QtdGltZXJzICIkVElNRVJfTkFNRSIgLS1uby1wYWdlciAyPi9kZXYvbnVs
bCB8fCB0cnVlCn0KCmZ1bGxfc2V0dXAoKSB7CiAgaW5zdGFsbF9yZXF1aXJlbWVudHMgfHwgcmV0
dXJuIDEKICBpbnN0YWxsX3NlbGZfYW5kX3dyYXBwZXIgfHwgcmV0dXJuIDEKICBhenVyZV9sb2dp
bl9hbmRfZGlzY292ZXIgfHwgcmV0dXJuIDEKICBjcmVhdGVfb3JfdmVyaWZ5X3NlY29uZGFyeSB8
fCByZXR1cm4gMQogIGNsb3VkZmxhcmVfc2V0dXAgfHwgcmV0dXJuIDEKCiAgbG9jYWwgcGlwIHB1
YmxpY19pcAogIGxvYWRfY29uZmlnCiAgcGlwPSIkKGdldF9hdHRhY2hlZF9wdWJsaWNfaXBfaWQp
IgogIHB1YmxpY19pcD0iJChnZXRfcHVibGljX2lwX2Zvcl9waXBfaWQgIiRwaXAiKSIKICBpZiBb
WyAtbiAiJHB1YmxpY19pcCIgXV07IHRoZW4KICAgIGNsb3VkZmxhcmVfdXBkYXRlX3JlY29yZCAi
JHB1YmxpY19pcCIgfHwgdHJ1ZQogIGZpCgogIGlmIGFza195ZXNfbm8gIlNldCB1cCBhdXRvbWF0
aWMgcmVmcmVzaCBub3ciICJ5IjsgdGhlbgogICAgc2V0dXBfdGltZXIgfHwgcmV0dXJuIDEKICBm
aQoKICBlY2hvCiAgbG9nICJGdWxsIHNldHVwIGZpbmlzaGVkLiBNYW51YWwgcmVmcmVzaCBjb21t
YW5kOiByZWZyZXNoaXAiCiAgd2FybiAiTWFrZSBzdXJlIHlvdXIgVkxFU1MgY2xpZW50IHVzZXMg
dGhlIHN1YmRvbWFpbiwgbm90IHRoZSByYXcgQXp1cmUgSVAuIgp9CgptZW51KCkgewogIHdoaWxl
IHRydWU7IGRvCiAgICBjbGVhciAyPi9kZXYvbnVsbCB8fCB0cnVlCiAgICBlY2hvICIke0JPTER9
QXp1cmUgU2Vjb25kYXJ5IElQICsgQ2xvdWRmbGFyZSBETlMgUm90YXRvciR7UkVTRVR9IgogICAg
ZWNobyAiJHtESU19TWFpbiBJUCBzdGF5cyB1bnRvdWNoZWQuIFNlY29uZGFyeSBQdWJsaWMgSVAg
cm90YXRlcyBhbmQgQ2xvdWRmbGFyZSBBIHJlY29yZCB1cGRhdGVzLiR7UkVTRVR9IgogICAgZWNo
bwogICAgZWNobyAiICAxKSBGdWxsIHNldHVwIHdpemFyZCIKICAgIGVjaG8gIiAgMikgSW5zdGFs
bC91cGRhdGUgcmVxdWlyZWQgdG9vbHMiCiAgICBlY2hvICIgIDMpIEF6dXJlIGxvZ2luICsgZGlz
Y292ZXIgVk0vTklDIgogICAgZWNobyAiICA0KSBDcmVhdGUvdmVyaWZ5IHNlY29uZGFyeSBJUCBj
b25maWciCiAgICBlY2hvICIgIDUpIENsb3VkZmxhcmUgc2V0dXAiCiAgICBlY2hvICIgIDYpIFJl
ZnJlc2ggSVAgbm93IgogICAgZWNobyAiICA3KSBTZXQvY2hhbmdlIGF1dG9tYXRpYyByZWZyZXNo
IGludGVydmFsIgogICAgZWNobyAiICA4KSBTaG93IHN0YXR1cyIKICAgIGVjaG8gIiAgOSkgRGlz
YWJsZSBhdXRvbWF0aWMgcmVmcmVzaCIKICAgIGVjaG8gIiAgMCkgRXhpdCIKICAgIGVjaG8KICAg
IGxvY2FsIGNob2ljZQogICAgcmVhZCAtciAtcCAiQ2hvb3NlOiAiIGNob2ljZSB8fCB0cnVlCiAg
ICBlY2hvCiAgICBjYXNlICIkY2hvaWNlIiBpbgogICAgICAxKSBmdWxsX3NldHVwOyBwYXVzZSA7
OwogICAgICAyKSBpbnN0YWxsX3JlcXVpcmVtZW50czsgaW5zdGFsbF9zZWxmX2FuZF93cmFwcGVy
OyBwYXVzZSA7OwogICAgICAzKSBhenVyZV9sb2dpbl9hbmRfZGlzY292ZXI7IHBhdXNlIDs7CiAg
ICAgIDQpIGNyZWF0ZV9vcl92ZXJpZnlfc2Vjb25kYXJ5OyBwYXVzZSA7OwogICAgICA1KSBjbG91
ZGZsYXJlX3NldHVwOyBwYXVzZSA7OwogICAgICA2KSByZWZyZXNoX2lwOyBwYXVzZSA7OwogICAg
ICA3KSBzZXR1cF90aW1lcjsgcGF1c2UgOzsKICAgICAgOCkgc3RhdHVzOyBwYXVzZSA7OwogICAg
ICA5KSBkaXNhYmxlX3RpbWVyOyBwYXVzZSA7OwogICAgICAwKSBleGl0IDAgOzsKICAgICAgKikg
d2FybiAiSW52YWxpZCBjaG9pY2UiOyBwYXVzZSA7OwogICAgZXNhYwogIGRvbmUKfQoKY2FzZSAi
JHsxOi19IiBpbgogIC0tcmVmcmVzaCkKICAgIHNoaWZ0IHx8IHRydWUKICAgIGlmIFtbICIkezE6
LX0iID09ICItLXF1aWV0IiBdXTsgdGhlbiBRVUlFVD0xOyBmaQogICAgcmVmcmVzaF9pcAogICAg
OzsKICAtLXN0YXR1cykKICAgIHN0YXR1cwogICAgOzsKICAqKQogICAgbWVudQogICAgOzsKZXNh
Ywo=
__END_AZURE__
__BEGIN_VULTR__
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIFZ1bHRyIFJlc2VydmVkIElQICsgQ2xvdWRmbGFyZSBETlMg
cm90YXRvcgojIFJ1bjogYmFzaCB2dWx0ci1jZi1pcC1yb3RhdG9yLnNoCgpzZXQgLXVvIHBpcGVm
YWlsCgpBUFBfRElSPSIvb3B0L3JlZnJlc2hpcC12dWx0ciIKQ09ORklHX0ZJTEU9IiRBUFBfRElS
L3JlZnJlc2hpcC12dWx0ci5jb25mIgpNQU5BR0VSPSIkQVBQX0RJUi9tYW5hZ2VyLnNoIgpXUkFQ
UEVSPSIvdXNyL2xvY2FsL2Jpbi9yZWZyZXNoaXAtdnVsdHIiClRJTUVSX05BTUU9InJlZnJlc2hp
cC12dWx0ci50aW1lciIKU0VSVklDRV9OQU1FPSJyZWZyZXNoaXAtdnVsdHIuc2VydmljZSIKUklQ
X1BSRUZJWD0icmVmcmVzaGlwLXJpcCIKREVGQVVMVF9MSU5VWF9QUkVGSVg9IjMyIgpWVUxUUl9D
TElfQ09ORklHPSIvcm9vdC8udnVsdHItY2xpLnlhbWwiCgppZiBbWyAke0VVSUQ6LSQoaWQgLXUp
fSAtbmUgMCBdXTsgdGhlbgogIGVjaG8gIlRoaXMgc2V0dXAgbmVlZHMgcm9vdCBmb3IgVnVsdHIg
Q0xJIGNvbmZpZywgTGludXggSVAgY2hhbmdlcywgYW5kIHN5c3RlbWQuIEFza2luZyBzdWRvLi4u
IgogIGV4ZWMgc3VkbyBiYXNoICIkMCIgIiRAIgpmaQoKUkVBTF9VU0VSPSIke1NVRE9fVVNFUjot
cm9vdH0iCgppZiBbWyAtdCAxIF1dOyB0aGVuCiAgQk9MRD0iJCh0cHV0IGJvbGQgMj4vZGV2L251
bGwgfHwgdHJ1ZSkiCiAgRElNPSIkKHRwdXQgZGltIDI+L2Rldi9udWxsIHx8IHRydWUpIgogIFJF
RD0iJCh0cHV0IHNldGFmIDEgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgR1JFRU49IiQodHB1dCBz
ZXRhZiAyIDI+L2Rldi9udWxsIHx8IHRydWUpIgogIFlFTExPVz0iJCh0cHV0IHNldGFmIDMgMj4v
ZGV2L251bGwgfHwgdHJ1ZSkiCiAgQkxVRT0iJCh0cHV0IHNldGFmIDQgMj4vZGV2L251bGwgfHwg
dHJ1ZSkiCiAgUkVTRVQ9IiQodHB1dCBzZ3IwIDI+L2Rldi9udWxsIHx8IHRydWUpIgplbHNlCiAg
Qk9MRD0iIjsgRElNPSIiOyBSRUQ9IiI7IEdSRUVOPSIiOyBZRUxMT1c9IiI7IEJMVUU9IiI7IFJF
U0VUPSIiCmZpCgpsb2coKSAgeyBbWyAiJHtRVUlFVDotMH0iICE9ICIxIiBdXSAmJiBlY2hvIC1l
ICIke0dSRUVOfeKclCR7UkVTRVR9ICQqIjsgfQppbmZvKCkgeyBbWyAiJHtRVUlFVDotMH0iICE9
ICIxIiBdXSAmJiBlY2hvIC1lICIke0JMVUV94p6cJHtSRVNFVH0gJCoiOyB9Cndhcm4oKSB7IGVj
aG8gLWUgIiR7WUVMTE9XfSEke1JFU0VUfSAkKiI7IH0KZXJyKCkgIHsgZWNobyAtZSAiJHtSRUR9
4pyWJHtSRVNFVH0gJCoiID4mMjsgfQoKcGF1c2UoKSB7CiAgW1sgIiR7UVVJRVQ6LTB9IiA9PSAi
MSIgXV0gJiYgcmV0dXJuIDAKICByZWFkIC1yIC1wICJQcmVzcyBFbnRlciB0byBjb250aW51ZS4u
LiIgXyB8fCB0cnVlCn0KCmFzaygpIHsKICBsb2NhbCBwcm9tcHQ9IiQxIiBkZWZhdWx0PSIkezI6
LX0iIHZhbHVlCiAgaWYgW1sgLW4gIiRkZWZhdWx0IiBdXTsgdGhlbgogICAgcmVhZCAtciAtcCAi
JHByb21wdCBbJGRlZmF1bHRdOiAiIHZhbHVlIHx8IHRydWUKICAgIGVjaG8gIiR7dmFsdWU6LSRk
ZWZhdWx0fSIKICBlbHNlCiAgICByZWFkIC1yIC1wICIkcHJvbXB0OiAiIHZhbHVlIHx8IHRydWUK
ICAgIGVjaG8gIiR2YWx1ZSIKICBmaQp9Cgphc2tfc2VjcmV0KCkgewogIGxvY2FsIHByb21wdD0i
JDEiIHZhbHVlCiAgcmVhZCAtciAtcyAtcCAiJHByb21wdDogIiB2YWx1ZSB8fCB0cnVlCiAgZWNo
byA+JjIKICBlY2hvICIkdmFsdWUiCn0KCmFza195ZXNfbm8oKSB7CiAgbG9jYWwgcHJvbXB0PSIk
MSIgZGVmYXVsdD0iJHsyOi1ufSIgYW5zd2VyIHN1ZmZpeAogIGlmIFtbICIkZGVmYXVsdCIgPX4g
XltZeV0kIF1dOyB0aGVuIHN1ZmZpeD0iWS9uIjsgZWxzZSBzdWZmaXg9InkvTiI7IGZpCiAgcmVh
ZCAtciAtcCAiJHByb21wdCBbJHN1ZmZpeF06ICIgYW5zd2VyIHx8IHRydWUKICBhbnN3ZXI9IiR7
YW5zd2VyOi0kZGVmYXVsdH0iCiAgW1sgIiRhbnN3ZXIiID1+IF5bWXldJCBdXQp9CgpyZXF1aXJl
X2NtZCgpIHsKICBjb21tYW5kIC12ICIkMSIgPi9kZXYvbnVsbCAyPiYxCn0KCmVuc3VyZV9hcHBf
ZGlyKCkgewogIG1rZGlyIC1wICIkQVBQX0RJUiIKICBjaG1vZCA3MDAgIiRBUFBfRElSIgogIHRv
dWNoICIkQ09ORklHX0ZJTEUiCiAgY2htb2QgNjAwICIkQ09ORklHX0ZJTEUiCn0KCmxvYWRfY29u
ZmlnKCkgewogIGVuc3VyZV9hcHBfZGlyCiAgIyBzaGVsbGNoZWNrIGRpc2FibGU9U0MxMDkwCiAg
c291cmNlICIkQ09ORklHX0ZJTEUiIHx8IHRydWUKICBleHBvcnQgVlVMVFJfQVBJX0tFWT0iJHtW
VUxUUl9BUElfS0VZOi19Igp9CgpzZXRfY29uZigpIHsKICBsb2NhbCBrZXk9IiQxIiB2YWw9IiQy
IiB0bXAKICBlbnN1cmVfYXBwX2RpcgogIHRtcD0iJChta3RlbXApIgogIGdyZXAgLXYgLUUgIl4k
e2tleX09IiAiJENPTkZJR19GSUxFIiA+ICIkdG1wIiAyPi9kZXYvbnVsbCB8fCB0cnVlCiAgcHJp
bnRmICclcz0lcVxuJyAiJGtleSIgIiR2YWwiID4+ICIkdG1wIgogIGluc3RhbGwgLW0gNjAwICIk
dG1wIiAiJENPTkZJR19GSUxFIgogIHJtIC1mICIkdG1wIgp9CgptYXNrKCkgewogIGxvY2FsIHM9
IiR7MTotfSIKICBpZiBbWyAkeyNzfSAtbGUgOCBdXTsgdGhlbiBlY2hvICIqKioqIjsgZWxzZSBl
Y2hvICIke3M6MDo0fS4uLiR7czogLTR9IjsgZmkKfQoKbWlzc2luZ19jb25maWcoKSB7CiAgbG9j
YWwgbWlzc2luZz0wIGtleQogIGZvciBrZXkgaW4gIiRAIjsgZG8KICAgIGlmIFtbIC16ICIkeyFr
ZXk6LX0iIF1dOyB0aGVuCiAgICAgIGVyciAiTWlzc2luZyBjb25maWc6ICRrZXkiCiAgICAgIG1p
c3Npbmc9MQogICAgZmkKICBkb25lCiAgcmV0dXJuICIkbWlzc2luZyIKfQoKd3JpdGVfdnVsdHJf
Y2xpX2NvbmZpZygpIHsKICBsb2FkX2NvbmZpZwogIFtbIC16ICIke1ZVTFRSX0FQSV9LRVk6LX0i
IF1dICYmIHJldHVybiAwCiAgdW1hc2sgMDc3CiAgcHJpbnRmICdhcGkta2V5OiAlc1xuJyAiJFZV
TFRSX0FQSV9LRVkiID4gIiRWVUxUUl9DTElfQ09ORklHIgogIGNobW9kIDYwMCAiJFZVTFRSX0NM
SV9DT05GSUciCn0KCnZjKCkgewogIGxvYWRfY29uZmlnID4vZGV2L251bGwgMj4mMSB8fCB0cnVl
CiAgZXhwb3J0IFZVTFRSX0FQSV9LRVk9IiR7VlVMVFJfQVBJX0tFWTotfSIKICB2dWx0ci1jbGkg
LS1jb25maWcgIiRWVUxUUl9DTElfQ09ORklHIiAiJEAiCn0KCnZjX2pzb24oKSB7CiAgbG9hZF9j
b25maWcgPi9kZXYvbnVsbCAyPiYxIHx8IHRydWUKICBleHBvcnQgVlVMVFJfQVBJX0tFWT0iJHtW
VUxUUl9BUElfS0VZOi19IgogIHZ1bHRyLWNsaSAtLWNvbmZpZyAiJFZVTFRSX0NMSV9DT05GSUci
IC1vIGpzb24gIiRAIgp9CgpqcV9pbnN0YW5jZXM9J2RlZiBpdGVtczoKICBpZiB0eXBlID09ICJh
cnJheSIgdGhlbiAuCiAgZWxpZiBoYXMoImluc3RhbmNlcyIpIHRoZW4gLmluc3RhbmNlcwogIGVs
aWYgaGFzKCJpbnN0YW5jZSIpIHRoZW4gWy5pbnN0YW5jZV0KICBlbHNlIFtdIGVuZDsKICBpdGVt
cycKCmpxX3Jlc2VydmVkX2lwcz0nZGVmIGl0ZW1zOgogIGlmIHR5cGUgPT0gImFycmF5IiB0aGVu
IC4KICBlbGlmIGhhcygicmVzZXJ2ZWRfaXBzIikgdGhlbiAucmVzZXJ2ZWRfaXBzCiAgZWxpZiBo
YXMoInJlc2VydmVkX2lwIikgdGhlbiBbLnJlc2VydmVkX2lwXQogIGVsc2UgW10gZW5kOwogIGl0
ZW1zJwoKaW5zdGFsbF92dWx0cl9jbGkoKSB7CiAgaWYgcmVxdWlyZV9jbWQgdnVsdHItY2xpOyB0
aGVuCiAgICBsb2cgInZ1bHRyLWNsaSBhbHJlYWR5IGluc3RhbGxlZDogJCh2dWx0ci1jbGkgdmVy
c2lvbiAyPi9kZXYvbnVsbCB8IGhlYWQgLW4xIHx8IGVjaG8gaW5zdGFsbGVkKSIKICAgIHJldHVy
biAwCiAgZmkKCiAgaW5mbyAiSW5zdGFsbGluZyB2dWx0ci1jbGkgZnJvbSB0aGUgbGF0ZXN0IEdp
dEh1YiByZWxlYXNlLi4uIgogIGxvY2FsIG9zIGFyY2ggYXNzZXRfdXJsIHRtcGRpciBhc3NldAog
IG9zPSJsaW51eCIKICBjYXNlICIkKHVuYW1lIC1tKSIgaW4KICAgIHg4Nl82NHxhbWQ2NCkgYXJj
aD0iYW1kNjQiIDs7CiAgICBhYXJjaDY0fGFybTY0KSBhcmNoPSJhcm02NCIgOzsKICAgIGFybXY3
bHxhcm1oZikgYXJjaD0iYXJtIiA7OwogICAgaTM4NnxpNjg2KSBhcmNoPSIzODYiIDs7CiAgICAq
KSBlcnIgIlVuc3VwcG9ydGVkIENQVSBhcmNoaXRlY3R1cmU6ICQodW5hbWUgLW0pLiBJbnN0YWxs
IHZ1bHRyLWNsaSBtYW51YWxseSwgdGhlbiByZXJ1bi4iOyByZXR1cm4gMSA7OwogIGVzYWMKCiAg
bG9jYWwgcmVsZWFzZV9qc29uCiAgcmVsZWFzZV9qc29uPSIkKGN1cmwgLWZzU0wgaHR0cHM6Ly9h
cGkuZ2l0aHViLmNvbS9yZXBvcy92dWx0ci92dWx0ci1jbGkvcmVsZWFzZXMvbGF0ZXN0KSIKICBh
c3NldF91cmw9IiQoZWNobyAiJHJlbGVhc2VfanNvbiIgfCBqcSAtciAtLWFyZyBvcyAiJG9zIiAt
LWFyZyBhcmNoICIkYXJjaCIgJwogICAgLmFzc2V0c1tdLmJyb3dzZXJfZG93bmxvYWRfdXJsCiAg
ICB8IHNlbGVjdCh0ZXN0KCRvcyArICJfIiArICRhcmNoICsgIlxcLnRhclxcLmd6JCIpKQogICcg
fCBoZWFkIC1uMSkiCiAgaWYgW1sgLXogIiRhc3NldF91cmwiIHx8ICIkYXNzZXRfdXJsIiA9PSAi
bnVsbCIgXV07IHRoZW4KICAgIGFzc2V0X3VybD0iJChlY2hvICIkcmVsZWFzZV9qc29uIiB8IGpx
IC1yIC0tYXJnIG9zICIkb3MiIC0tYXJnIGFyY2ggIiRhcmNoIiAnCiAgICAgIC5hc3NldHNbXS5i
cm93c2VyX2Rvd25sb2FkX3VybAogICAgICB8IHNlbGVjdCh0ZXN0KCRvcyArICJfIiArICRhcmNo
KSkKICAgICAgfCBzZWxlY3QoKHRlc3QoInNoYTI1NnxjaGVja3N1bXN8c2lnfHR4dCIpIHwgbm90
KSkKICAgICcgfCBoZWFkIC1uMSkiCiAgZmkKCiAgaWYgW1sgLXogIiRhc3NldF91cmwiIHx8ICIk
YXNzZXRfdXJsIiA9PSAibnVsbCIgXV07IHRoZW4KICAgIGVyciAiQ291bGQgbm90IGZpbmQgYSB2
dWx0ci1jbGkgcmVsZWFzZSBhc3NldCBmb3IgJHtvc31fJHthcmNofS4gSW5zdGFsbCB2dWx0ci1j
bGkgbWFudWFsbHkuIgogICAgcmV0dXJuIDEKICBmaQoKICB0bXBkaXI9IiQobWt0ZW1wIC1kKSIK
ICBhc3NldD0iJHRtcGRpci92dWx0ci1jbGktZG93bmxvYWQiCiAgY3VybCAtZkwgIiRhc3NldF91
cmwiIC1vICIkYXNzZXQiCgogIGlmIGZpbGUgIiRhc3NldCIgfCBncmVwIC1xaSAnZ3ppcCBjb21w
cmVzc2VkJzsgdGhlbgogICAgdGFyIC14emYgIiRhc3NldCIgLUMgIiR0bXBkaXIiCiAgICBsb2Nh
bCBmb3VuZAogICAgZm91bmQ9IiQoZmluZCAiJHRtcGRpciIgLXR5cGUgZiAtbmFtZSAndnVsdHIt
Y2xpKicgLXBlcm0gLXUreCB8IGhlYWQgLW4xIHx8IHRydWUpIgogICAgaWYgW1sgLXogIiRmb3Vu
ZCIgXV07IHRoZW4KICAgICAgZm91bmQ9IiQoZmluZCAiJHRtcGRpciIgLXR5cGUgZiAtbmFtZSAn
dnVsdHItY2xpKicgfCBoZWFkIC1uMSB8fCB0cnVlKSIKICAgICAgW1sgLW4gIiRmb3VuZCIgXV0g
JiYgY2htb2QgK3ggIiRmb3VuZCIKICAgIGZpCiAgICBbWyAteiAiJGZvdW5kIiBdXSAmJiB7IGVy
ciAiQ291bGQgbm90IGZpbmQgdnVsdHItY2xpIGJpbmFyeSBpbiByZWxlYXNlIGFyY2hpdmUuIjsg
cm0gLXJmICIkdG1wZGlyIjsgcmV0dXJuIDE7IH0KICAgIGluc3RhbGwgLW0gNzU1ICIkZm91bmQi
IC91c3IvbG9jYWwvYmluL3Z1bHRyLWNsaQogIGVsaWYgZmlsZSAiJGFzc2V0IiB8IGdyZXAgLXFp
ICdEZWJpYW4gYmluYXJ5IHBhY2thZ2UnOyB0aGVuCiAgICBkcGtnIC1pICIkYXNzZXQiIHx8IHsg
ZXJyICJkcGtnIGluc3RhbGwgZmFpbGVkIGZvciB2dWx0ci1jbGkgcGFja2FnZS4iOyBybSAtcmYg
IiR0bXBkaXIiOyByZXR1cm4gMTsgfQogIGVsc2UKICAgIGNobW9kICt4ICIkYXNzZXQiCiAgICBp
bnN0YWxsIC1tIDc1NSAiJGFzc2V0IiAvdXNyL2xvY2FsL2Jpbi92dWx0ci1jbGkKICBmaQoKICBy
bSAtcmYgIiR0bXBkaXIiCiAgcmVxdWlyZV9jbWQgdnVsdHItY2xpIHx8IHsgZXJyICJ2dWx0ci1j
bGkgaW5zdGFsbCBmYWlsZWQuIjsgcmV0dXJuIDE7IH0KICBsb2cgIkluc3RhbGxlZCB2dWx0ci1j
bGk6ICQodnVsdHItY2xpIHZlcnNpb24gMj4vZGV2L251bGwgfCBoZWFkIC1uMSB8fCBlY2hvIGlu
c3RhbGxlZCkiCn0KCmluc3RhbGxfcmVxdWlyZW1lbnRzKCkgewogIGluZm8gIkluc3RhbGxpbmcg
cmVxdWlyZWQgcGFja2FnZXMuLi4iCiAgaWYgISByZXF1aXJlX2NtZCBhcHQtZ2V0OyB0aGVuCiAg
ICBlcnIgIlRoaXMgaW5zdGFsbGVyIHN1cHBvcnRzIERlYmlhbi9VYnVudHUgc3lzdGVtcyB3aXRo
IGFwdC1nZXQuIEluc3RhbGwgdnVsdHItY2xpLCBqcSwgY3VybCwgZGlnLCBpcHJvdXRlMiwgYW5k
IHN5c3RlbWQgbWFudWFsbHkgaWYgeW91ciBPUyBpcyBkaWZmZXJlbnQuIgogICAgcmV0dXJuIDEK
ICBmaQoKICBleHBvcnQgREVCSUFOX0ZST05URU5EPW5vbmludGVyYWN0aXZlCiAgYXB0LWdldCB1
cGRhdGUKICBhcHQtZ2V0IGluc3RhbGwgLXkgY3VybCBqcSBjYS1jZXJ0aWZpY2F0ZXMgZG5zdXRp
bHMgaXByb3V0ZTIgc3lzdGVtZC1zeXN2IGZpbGUgdGFyCgogIGluc3RhbGxfdnVsdHJfY2xpIHx8
IHJldHVybiAxCiAgcmVxdWlyZV9jbWQganEgfHwgeyBlcnIgImpxIGluc3RhbGwgZmFpbGVkLiI7
IHJldHVybiAxOyB9CiAgcmVxdWlyZV9jbWQgY3VybCB8fCB7IGVyciAiY3VybCBpbnN0YWxsIGZh
aWxlZC4iOyByZXR1cm4gMTsgfQogIHJlcXVpcmVfY21kIGlwIHx8IHsgZXJyICJpcHJvdXRlMiBp
bnN0YWxsIGZhaWxlZC4iOyByZXR1cm4gMTsgfQogIGxvZyAiUmVxdWlyZW1lbnRzIGFyZSByZWFk
eS4iCn0KCmluc3RhbGxfc2VsZl9hbmRfd3JhcHBlcigpIHsKICBlbnN1cmVfYXBwX2RpcgogIGxv
Y2FsIHNyYwogIHNyYz0iJChyZWFkbGluayAtZiAiJDAiIDI+L2Rldi9udWxsIHx8IGVjaG8gIiQw
IikiCiAgaWYgW1sgISAtZiAiJHNyYyIgXV07IHRoZW4KICAgIHdhcm4gIkNhbm5vdCBhdXRvLWNv
cHkgdGhpcyBzY3JpcHQgYmVjYXVzZSBpdCB3YXMgbm90IHJ1biBmcm9tIGEgbm9ybWFsIGZpbGUu
IgogICAgd2FybiAiU2F2ZSBpdCBhcyBhIC5zaCBmaWxlLCB0aGVuIHJ1biBpdCBhZ2Fpbi4iCiAg
ICByZXR1cm4gMQogIGZpCiAgY3AgIiRzcmMiICIkTUFOQUdFUiIKICBjaG1vZCA3MDAgIiRNQU5B
R0VSIgoKICBjYXQgPiAiJFdSQVBQRVIiIDw8RU9GMgojIS91c3IvYmluL2VudiBiYXNoCmNhc2Ug
IlwkezE6LX0iIGluCiAgbWVudXxzZXR1cCkKICAgIGV4ZWMgc3VkbyAiJE1BTkFHRVIiCiAgICA7
OwogIHN0YXR1cykKICAgIGV4ZWMgc3VkbyAiJE1BTkFHRVIiIC0tc3RhdHVzCiAgICA7OwogICop
CiAgICBleGVjIHN1ZG8gIiRNQU5BR0VSIiAtLXJlZnJlc2ggIlwkQCIKICAgIDs7CmVzYWMKRU9G
MgogIGNobW9kICt4ICIkV1JBUFBFUiIKICBsb2cgIkluc3RhbGxlZCBjb21tYW5kOiAkV1JBUFBF
UiIKCiAgaWYgW1sgIiRSRUFMX1VTRVIiICE9ICJyb290IiBdXTsgdGhlbgogICAgaWYgYXNrX3ll
c19ubyAiQWxsb3cgdXNlciAnJFJFQUxfVVNFUicgdG8gdHlwZSAncmVmcmVzaGlwLXZ1bHRyJyB3
aXRob3V0IHN1ZG8gcGFzc3dvcmQiICJ5IjsgdGhlbgogICAgICBjYXQgPiAvZXRjL3N1ZG9lcnMu
ZC9yZWZyZXNoaXAtdnVsdHIgPDxFT0YyCiRSRUFMX1VTRVIgQUxMPShyb290KSBOT1BBU1NXRDog
JE1BTkFHRVIsICRNQU5BR0VSIC0tcmVmcmVzaCwgJE1BTkFHRVIgLS1yZWZyZXNoICosICRNQU5B
R0VSIC0tc3RhdHVzCkVPRjIKICAgICAgY2htb2QgNDQwIC9ldGMvc3Vkb2Vycy5kL3JlZnJlc2hp
cC12dWx0cgogICAgICBpZiB2aXN1ZG8gLWNmIC9ldGMvc3Vkb2Vycy5kL3JlZnJlc2hpcC12dWx0
ciA+L2Rldi9udWxsOyB0aGVuCiAgICAgICAgbG9nICJQYXNzd29yZGxlc3MgcmVmcmVzaGlwLXZ1
bHRyIGNvbW1hbmQgZW5hYmxlZCBmb3IgJFJFQUxfVVNFUi4iCiAgICAgIGVsc2UKICAgICAgICBy
bSAtZiAvZXRjL3N1ZG9lcnMuZC9yZWZyZXNoaXAtdnVsdHIKICAgICAgICB3YXJuICJTdWRvZXJz
IHZhbGlkYXRpb24gZmFpbGVkLiBQYXNzd29yZGxlc3MgbW9kZSB3YXMgbm90IGVuYWJsZWQuIgog
ICAgICBmaQogICAgZmkKICBmaQp9Cgp2dWx0cl9sb2dpbl9hbmRfZGlzY292ZXIoKSB7CiAgaW5z
dGFsbF9yZXF1aXJlbWVudHMgfHwgcmV0dXJuIDEKICBsb2FkX2NvbmZpZwoKICBsb2NhbCB0b2tl
bgogIGVjaG8KICBlY2hvICIke0JPTER9VnVsdHIgQVBJIHNldHVwJHtSRVNFVH0iCiAgZWNobyAi
Q3JlYXRlIGEgVnVsdHIgQVBJIGtleSBpbiB0aGUgVnVsdHIgZGFzaGJvYXJkLCB0aGVuIHBhc3Rl
IGl0IGhlcmUuIgoKICBpZiBbWyAtbiAiJHtWVUxUUl9BUElfS0VZOi19IiBdXTsgdGhlbgogICAg
aWYgYXNrX3llc19ubyAiS2VlcCBleGlzdGluZyBWdWx0ciBBUEkga2V5ICQobWFzayAiJFZVTFRS
X0FQSV9LRVkiKSIgInkiOyB0aGVuCiAgICAgIHRva2VuPSIkVlVMVFJfQVBJX0tFWSIKICAgIGVs
c2UKICAgICAgdG9rZW49IiQoYXNrX3NlY3JldCAiUGFzdGUgVnVsdHIgQVBJIGtleSIpIgogICAg
ZmkKICBlbHNlCiAgICB0b2tlbj0iJChhc2tfc2VjcmV0ICJQYXN0ZSBWdWx0ciBBUEkga2V5Iiki
CiAgZmkKCiAgW1sgLXogIiR0b2tlbiIgXV0gJiYgeyBlcnIgIlZ1bHRyIEFQSSBrZXkgY2Fubm90
IGJlIGVtcHR5LiI7IHJldHVybiAxOyB9CiAgc2V0X2NvbmYgVlVMVFJfQVBJX0tFWSAiJHRva2Vu
IgogIFZVTFRSX0FQSV9LRVk9IiR0b2tlbiIKICBleHBvcnQgVlVMVFJfQVBJX0tFWQogIHdyaXRl
X3Z1bHRyX2NsaV9jb25maWcKCiAgaW5mbyAiVGVzdGluZyBWdWx0ciBDTEkgYXV0aGVudGljYXRp
b24gYW5kIGxpc3RpbmcgaW5zdGFuY2VzLi4uIgogIGxvY2FsIGluc3RhbmNlc19qc29uIGluc3Rh
bmNlX2NvdW50IGkgY2hvaWNlIGlkIGxhYmVsIGhvc3RuYW1lIHJlZ2lvbiBtYWluX2lwIHN0YXR1
cyBwb3dlciBwbGFuCiAgaW5zdGFuY2VzX2pzb249IiQodmNfanNvbiBpbnN0YW5jZSBsaXN0IC0t
cGVyLXBhZ2UgNTAwIDI+L3RtcC9yZWZyZXNoaXAtdnVsdHItaW5zdGFuY2UtbGlzdC5lcnIgfHwg
dHJ1ZSkiCiAgaWYgW1sgLXogIiRpbnN0YW5jZXNfanNvbiIgXV0gfHwgISBlY2hvICIkaW5zdGFu
Y2VzX2pzb24iIHwganEgLiA+L2Rldi9udWxsIDI+JjE7IHRoZW4KICAgIGVyciAiQ291bGQgbm90
IGxpc3QgVnVsdHIgaW5zdGFuY2VzLiBDTEkvQVBJIGVycm9yOiIKICAgIGNhdCAvdG1wL3JlZnJl
c2hpcC12dWx0ci1pbnN0YW5jZS1saXN0LmVyciA+JjIgMj4vZGV2L251bGwgfHwgdHJ1ZQogICAg
cmV0dXJuIDEKICBmaQoKICBpbnN0YW5jZV9jb3VudD0iJChlY2hvICIkaW5zdGFuY2VzX2pzb24i
IHwganEgIiRqcV9pbnN0YW5jZXMgfCBsZW5ndGgiKSIKICBpZiBbWyAiJGluc3RhbmNlX2NvdW50
IiAtZXEgMCBdXTsgdGhlbgogICAgZXJyICJObyBWdWx0ciBpbnN0YW5jZXMgZm91bmQgZm9yIHRo
aXMgQVBJIGtleS4iCiAgICByZXR1cm4gMQogIGZpCgogIGVjaG8KICBlY2hvICIke0JPTER9VnVs
dHIgaW5zdGFuY2VzJHtSRVNFVH0iCiAgcHJpbnRmICIgICUycykgJS0yNHMgJS0xNHMgJS0xNXMg
JS0xMnMgJS0xMnMgJXNcbiIgIiMiICJMYWJlbC9Ib3N0IiAiUmVnaW9uIiAiTWFpbiBJUCIgIlN0
YXR1cyIgIlBvd2VyIiAiSUQiCiAgZm9yICgoaT0wOyBpPGluc3RhbmNlX2NvdW50OyBpKyspKTsg
ZG8KICAgIGlkPSIkKGVjaG8gIiRpbnN0YW5jZXNfanNvbiIgfCBqcSAtciAiJGpxX2luc3RhbmNl
cyB8IC5bJGldLmlkIC8vIGVtcHR5IikiCiAgICBsYWJlbD0iJChlY2hvICIkaW5zdGFuY2VzX2pz
b24iIHwganEgLXIgIiRqcV9pbnN0YW5jZXMgfCAuWyRpXS5sYWJlbCAvLyBlbXB0eSIpIgogICAg
aG9zdG5hbWU9IiQoZWNobyAiJGluc3RhbmNlc19qc29uIiB8IGpxIC1yICIkanFfaW5zdGFuY2Vz
IHwgLlskaV0uaG9zdG5hbWUgLy8gZW1wdHkiKSIKICAgIHJlZ2lvbj0iJChlY2hvICIkaW5zdGFu
Y2VzX2pzb24iIHwganEgLXIgIiRqcV9pbnN0YW5jZXMgfCAuWyRpXS5yZWdpb24gLy8gZW1wdHki
KSIKICAgIG1haW5faXA9IiQoZWNobyAiJGluc3RhbmNlc19qc29uIiB8IGpxIC1yICIkanFfaW5z
dGFuY2VzIHwgLlskaV0ubWFpbl9pcCAvLyBlbXB0eSIpIgogICAgc3RhdHVzPSIkKGVjaG8gIiRp
bnN0YW5jZXNfanNvbiIgfCBqcSAtciAiJGpxX2luc3RhbmNlcyB8IC5bJGldLnN0YXR1cyAvLyBl
bXB0eSIpIgogICAgcG93ZXI9IiQoZWNobyAiJGluc3RhbmNlc19qc29uIiB8IGpxIC1yICIkanFf
aW5zdGFuY2VzIHwgLlskaV0ucG93ZXJfc3RhdHVzIC8vIGVtcHR5IikiCiAgICBwbGFuPSIkKGVj
aG8gIiRpbnN0YW5jZXNfanNvbiIgfCBqcSAtciAiJGpxX2luc3RhbmNlcyB8IC5bJGldLnBsYW4g
Ly8gZW1wdHkiKSIKICAgIFtbIC16ICIkbGFiZWwiIHx8ICIkbGFiZWwiID09ICJudWxsIiBdXSAm
JiBsYWJlbD0iJGhvc3RuYW1lIgogICAgW1sgLXogIiRsYWJlbCIgfHwgIiRsYWJlbCIgPT0gIm51
bGwiIF1dICYmIGxhYmVsPSItIgogICAgcHJpbnRmICIgICUyZCkgJS0yNHMgJS0xNHMgJS0xNXMg
JS0xMnMgJS0xMnMgJXNcbiIgIiQoKGkrMSkpIiAiJGxhYmVsIiAiJHJlZ2lvbiIgIiRtYWluX2lw
IiAiJHN0YXR1cyIgIiRwb3dlciIgIiRpZCIKICBkb25lCgogIGNob2ljZT0iJChhc2sgIkNob29z
ZSBpbnN0YW5jZSBudW1iZXIiICIxIikiCiAgaWYgISBbWyAiJGNob2ljZSIgPX4gXlswLTldKyQg
XV0gfHwgKCggY2hvaWNlIDwgMSB8fCBjaG9pY2UgPiBpbnN0YW5jZV9jb3VudCApKTsgdGhlbgog
ICAgZXJyICJJbnZhbGlkIGluc3RhbmNlIGNob2ljZS4iCiAgICByZXR1cm4gMQogIGZpCgogIGlk
PSIkKGVjaG8gIiRpbnN0YW5jZXNfanNvbiIgfCBqcSAtciAiJGpxX2luc3RhbmNlcyB8IC5bJCgo
Y2hvaWNlLTEpKV0uaWQiKSIKICBsYWJlbD0iJChlY2hvICIkaW5zdGFuY2VzX2pzb24iIHwganEg
LXIgIiRqcV9pbnN0YW5jZXMgfCAuWyQoKGNob2ljZS0xKSldLmxhYmVsIC8vIGVtcHR5IikiCiAg
aG9zdG5hbWU9IiQoZWNobyAiJGluc3RhbmNlc19qc29uIiB8IGpxIC1yICIkanFfaW5zdGFuY2Vz
IHwgLlskKChjaG9pY2UtMSkpXS5ob3N0bmFtZSAvLyBlbXB0eSIpIgogIHJlZ2lvbj0iJChlY2hv
ICIkaW5zdGFuY2VzX2pzb24iIHwganEgLXIgIiRqcV9pbnN0YW5jZXMgfCAuWyQoKGNob2ljZS0x
KSldLnJlZ2lvbiIpIgogIG1haW5faXA9IiQoZWNobyAiJGluc3RhbmNlc19qc29uIiB8IGpxIC1y
ICIkanFfaW5zdGFuY2VzIHwgLlskKChjaG9pY2UtMSkpXS5tYWluX2lwIC8vIGVtcHR5IikiCiAg
cGxhbj0iJChlY2hvICIkaW5zdGFuY2VzX2pzb24iIHwganEgLXIgIiRqcV9pbnN0YW5jZXMgfCAu
WyQoKGNob2ljZS0xKSldLnBsYW4gLy8gZW1wdHkiKSIKICBbWyAteiAiJGxhYmVsIiB8fCAiJGxh
YmVsIiA9PSAibnVsbCIgXV0gJiYgbGFiZWw9IiRob3N0bmFtZSIKCiAgc2V0X2NvbmYgSU5TVEFO
Q0VfSUQgIiRpZCIKICBzZXRfY29uZiBJTlNUQU5DRV9MQUJFTCAiJGxhYmVsIgogIHNldF9jb25m
IFJFR0lPTiAiJHJlZ2lvbiIKICBzZXRfY29uZiBNQUlOX0lQICIkbWFpbl9pcCIKICBzZXRfY29u
ZiBQTEFOICIkcGxhbiIKICBzZXRfY29uZiBSSVBfUFJFRklYICIkUklQX1BSRUZJWCIKICBzZXRf
Y29uZiBMSU5VWF9QUkVGSVggIiRERUZBVUxUX0xJTlVYX1BSRUZJWCIKCiAgZWNobwogIGVjaG8g
IiR7Qk9MRH1SZXNlcnZlZCBJUHMgYWxyZWFkeSBhdHRhY2hlZCB0byB0aGlzIGluc3RhbmNlJHtS
RVNFVH0iCiAgbG9jYWwgcmlwc19qc29uIGF0dGFjaGVkX2NvdW50CiAgcmlwc19qc29uPSIkKHZj
X2pzb24gcmVzZXJ2ZWQtaXAgbGlzdCAtLXBlci1wYWdlIDUwMCAyPi9kZXYvbnVsbCB8fCBlY2hv
ICd7fScpIgogIGF0dGFjaGVkX2NvdW50PSIkKGVjaG8gIiRyaXBzX2pzb24iIHwganEgLS1hcmcg
aWlkICIkaWQiICIkanFfcmVzZXJ2ZWRfaXBzIHwgbWFwKHNlbGVjdCgoLmluc3RhbmNlX2lkIC8v
IFwiXCIpID09IFwkaWlkKSkgfCBsZW5ndGgiIDI+L2Rldi9udWxsIHx8IGVjaG8gMCkiCiAgaWYg
W1sgIiRhdHRhY2hlZF9jb3VudCIgLWd0IDAgXV07IHRoZW4KICAgIGVjaG8gIiRyaXBzX2pzb24i
IHwganEgLXIgLS1hcmcgaWlkICIkaWQiICIkanFfcmVzZXJ2ZWRfaXBzIHwgbWFwKHNlbGVjdCgo
Lmluc3RhbmNlX2lkIC8vIFwiXCIpID09IFwkaWlkKSlbXSB8IFwiICAtIFwoLmlwIC8vIC5zdWJu
ZXQgLy8gXCJ1bmtub3duLWlwXCIpICBpZD1cKC5pZCkgIGxhYmVsPVwoLmxhYmVsIC8vIFwiXCIp
XCIiCiAgZWxzZQogICAgZWNobyAiICBub25lIgogIGZpCgogIGxvZyAiVnVsdHIgY29uZmlnIHNh
dmVkLiIKICBlY2hvCiAgc2hvd19jb25maWdfc2hvcnQKfQoKZ2V0X3Jlc2VydmVkX2lwX2pzb24o
KSB7CiAgbG9jYWwgcmlwX2lkPSIkMSIKICBbWyAteiAiJHJpcF9pZCIgXV0gJiYgcmV0dXJuIDAK
ICB2Y19qc29uIHJlc2VydmVkLWlwIGdldCAiJHJpcF9pZCIgMj4vZGV2L251bGwgfHwgdHJ1ZQp9
CgpnZXRfcmVzZXJ2ZWRfaXBfZmllbGQoKSB7CiAgbG9jYWwgcmlwX2lkPSIkMSIgZmllbGQ9IiQy
IiBqc29uCiAganNvbj0iJChnZXRfcmVzZXJ2ZWRfaXBfanNvbiAiJHJpcF9pZCIpIgogIFtbIC16
ICIkanNvbiIgXV0gJiYgcmV0dXJuIDAKICBlY2hvICIkanNvbiIgfCBqcSAtciAtLWFyZyBmICIk
ZmllbGQiICIkanFfcmVzZXJ2ZWRfaXBzIHwgLlswXVtcJGZdIC8vIGVtcHR5IiAyPi9kZXYvbnVs
bCB8fCB0cnVlCn0KCmdldF9yZXNlcnZlZF9pcF9hZGRyZXNzKCkgewogIGxvY2FsIHJpcF9pZD0i
JDEiIGpzb24KICBqc29uPSIkKGdldF9yZXNlcnZlZF9pcF9qc29uICIkcmlwX2lkIikiCiAgW1sg
LXogIiRqc29uIiBdXSAmJiByZXR1cm4gMAogIGVjaG8gIiRqc29uIiB8IGpxIC1yICIkanFfcmVz
ZXJ2ZWRfaXBzIHwgLlswXS5pcCAvLyAuWzBdLnN1Ym5ldCAvLyBlbXB0eSIgMj4vZGV2L251bGwg
fHwgdHJ1ZQp9CgpnZXRfcmVzZXJ2ZWRfaXBfcHJlZml4KCkgewogIGxvY2FsIHJpcF9pZD0iJDEi
IGpzb24gcHJlZml4CiAganNvbj0iJChnZXRfcmVzZXJ2ZWRfaXBfanNvbiAiJHJpcF9pZCIpIgog
IHByZWZpeD0iJChlY2hvICIkanNvbiIgfCBqcSAtciAiJGpxX3Jlc2VydmVkX2lwcyB8IC5bMF0u
c3VibmV0X3NpemUgLy8gZW1wdHkiIDI+L2Rldi9udWxsIHx8IHRydWUpIgogIGlmIFtbICIkcHJl
Zml4IiA9fiBeWzAtOV0rJCBdXSAmJiAoKCBwcmVmaXggPj0gMSAmJiBwcmVmaXggPD0gMzIgKSk7
IHRoZW4KICAgIGVjaG8gIiRwcmVmaXgiCiAgZWxzZQogICAgZWNobyAiJHtMSU5VWF9QUkVGSVg6
LSRERUZBVUxUX0xJTlVYX1BSRUZJWH0iCiAgZmkKfQoKZmluZF9jdXJyZW50X21hbmFnZWRfcmVz
ZXJ2ZWRfaXBfaWQoKSB7CiAgbG9hZF9jb25maWcKICBsb2NhbCByaXBzX2pzb24gYnlfc2F2ZWQg
YnlfbGFiZWwKICByaXBzX2pzb249IiQodmNfanNvbiByZXNlcnZlZC1pcCBsaXN0IC0tcGVyLXBh
Z2UgNTAwIDI+L2Rldi9udWxsIHx8IGVjaG8gJ3t9JykiCgogIGlmIFtbIC1uICIke0NVUlJFTlRf
UkVTRVJWRURfSVBfSUQ6LX0iIF1dOyB0aGVuCiAgICBieV9zYXZlZD0iJChlY2hvICIkcmlwc19q
c29uIiB8IGpxIC1yIC0tYXJnIGlkICIkQ1VSUkVOVF9SRVNFUlZFRF9JUF9JRCIgLS1hcmcgaWlk
ICIke0lOU1RBTkNFX0lEOi19IiAiJGpxX3Jlc2VydmVkX2lwcyB8IG1hcChzZWxlY3QoLmlkID09
IFwkaWQgYW5kICgoLmluc3RhbmNlX2lkIC8vIFwiXCIpID09IFwkaWlkKSkpIHwgLlswXS5pZCAv
LyBlbXB0eSIgMj4vZGV2L251bGwgfHwgdHJ1ZSkiCiAgICBbWyAtbiAiJGJ5X3NhdmVkIiBdXSAm
JiB7IGVjaG8gIiRieV9zYXZlZCI7IHJldHVybiAwOyB9CiAgZmkKCiAgYnlfbGFiZWw9IiQoZWNo
byAiJHJpcHNfanNvbiIgfCBqcSAtciAtLWFyZyBwcmVmaXggIiR7UklQX1BSRUZJWDotJFJJUF9Q
UkVGSVh9IiAtLWFyZyBpaWQgIiR7SU5TVEFOQ0VfSUQ6LX0iICIkanFfcmVzZXJ2ZWRfaXBzIHwg
bWFwKHNlbGVjdCgoKC5pbnN0YW5jZV9pZCAvLyBcIlwiKSA9PSBcJGlpZCkgYW5kICgoLmxhYmVs
IC8vIFwiXCIpIHwgc3RhcnRzd2l0aChcJHByZWZpeCkpKSkgfCAuWzBdLmlkIC8vIGVtcHR5IiAy
Pi9kZXYvbnVsbCB8fCB0cnVlKSIKICBbWyAtbiAiJGJ5X2xhYmVsIiBdXSAmJiBlY2hvICIkYnlf
bGFiZWwiCn0KCmZpbmRfcmVzZXJ2ZWRfaXBfaWRfYnlfbGFiZWwoKSB7CiAgbG9jYWwgbGFiZWw9
IiQxIiByaXBzX2pzb24KICByaXBzX2pzb249IiQodmNfanNvbiByZXNlcnZlZC1pcCBsaXN0IC0t
cGVyLXBhZ2UgNTAwIDI+L2Rldi9udWxsIHx8IGVjaG8gJ3t9JykiCiAgZWNobyAiJHJpcHNfanNv
biIgfCBqcSAtciAtLWFyZyBsYWJlbCAiJGxhYmVsIiAiJGpxX3Jlc2VydmVkX2lwcyB8IG1hcChz
ZWxlY3QoKC5sYWJlbCAvLyBcIlwiKSA9PSBcJGxhYmVsKSkgfCAuWzBdLmlkIC8vIGVtcHR5IiAy
Pi9kZXYvbnVsbCB8fCB0cnVlCn0KCmNyZWF0ZV9yZXNlcnZlZF9pcCgpIHsKICBsb2FkX2NvbmZp
ZwogIG1pc3NpbmdfY29uZmlnIFZVTFRSX0FQSV9LRVkgUkVHSU9OIElOU1RBTkNFX0lEIHx8IHJl
dHVybiAxCiAgbG9jYWwgbGFiZWw9IiQxIiBvdXQgcmlwX2lkIHJpcF9pcAoKICBpbmZvICJDcmVh
dGluZyBuZXcgVnVsdHIgUmVzZXJ2ZWQgSVAgaW4gcmVnaW9uICckUkVHSU9OJzogJGxhYmVsIiA+
JjIKICBvdXQ9IiQodmNfanNvbiByZXNlcnZlZC1pcCBjcmVhdGUgLS1yZWdpb249IiRSRUdJT04i
IC0tdHlwZT0idjQiIC0tbGFiZWw9IiRsYWJlbCIgMj4vdG1wL3JlZnJlc2hpcC12dWx0ci1yaXAt
Y3JlYXRlLmVyciB8fCB0cnVlKSIKCiAgaWYgW1sgLW4gIiRvdXQiIF1dICYmIGVjaG8gIiRvdXQi
IHwganEgLiA+L2Rldi9udWxsIDI+JjE7IHRoZW4KICAgIHJpcF9pZD0iJChlY2hvICIkb3V0IiB8
IGpxIC1yICIkanFfcmVzZXJ2ZWRfaXBzIHwgLlswXS5pZCAvLyBlbXB0eSIgMj4vZGV2L251bGwg
fHwgdHJ1ZSkiCiAgICByaXBfaXA9IiQoZWNobyAiJG91dCIgfCBqcSAtciAiJGpxX3Jlc2VydmVk
X2lwcyB8IC5bMF0uaXAgLy8gLlswXS5zdWJuZXQgLy8gZW1wdHkiIDI+L2Rldi9udWxsIHx8IHRy
dWUpIgogIGVsc2UKICAgIHJpcF9pZD0iIgogIGZpCgogICMgU29tZSB2dWx0ci1jbGkgYnVpbGRz
IHJldHVybiBhIHRleHQgY29uZmlybWF0aW9uIGluc3RlYWQgb2YgdGhlIG9iamVjdC4KICAjIEZh
bGwgYmFjayB0byBsaXN0aW5nIGJ5IHRoZSB1bmlxdWUgbGFiZWwuCiAgaWYgW1sgLXogIiRyaXBf
aWQiIF1dOyB0aGVuCiAgICBzbGVlcCAyCiAgICByaXBfaWQ9IiQoZmluZF9yZXNlcnZlZF9pcF9p
ZF9ieV9sYWJlbCAiJGxhYmVsIikiCiAgZmkKCiAgaWYgW1sgLXogIiRyaXBfaWQiIF1dOyB0aGVu
CiAgICBlcnIgIlJlc2VydmVkIElQIGNyZWF0aW9uIGZhaWxlZCBvciB0aGUgbmV3IElEIGNvdWxk
IG5vdCBiZSBmb3VuZC4gQ0xJIG91dHB1dC9lcnJvcjoiCiAgICBbWyAtbiAiJG91dCIgXV0gJiYg
ZWNobyAiJG91dCIgPiYyCiAgICBjYXQgL3RtcC9yZWZyZXNoaXAtdnVsdHItcmlwLWNyZWF0ZS5l
cnIgPiYyIDI+L2Rldi9udWxsIHx8IHRydWUKICAgIHJldHVybiAxCiAgZmkKCiAgaWYgW1sgLXog
IiR7cmlwX2lwOi19IiBdXTsgdGhlbgogICAgc2xlZXAgMgogICAgcmlwX2lwPSIkKGdldF9yZXNl
cnZlZF9pcF9hZGRyZXNzICIkcmlwX2lkIikiCiAgZmkKCiAgZWNobyAiJHJpcF9pZCIKfQoKYXR0
YWNoX3Jlc2VydmVkX2lwKCkgewogIGxvY2FsIHJpcF9pZD0iJDEiCiAgW1sgLXogIiRyaXBfaWQi
IF1dICYmIHsgZXJyICJhdHRhY2hfcmVzZXJ2ZWRfaXAgY2FsbGVkIHdpdGggZW1wdHkgSUQiOyBy
ZXR1cm4gMTsgfQogIG1pc3NpbmdfY29uZmlnIElOU1RBTkNFX0lEIHx8IHJldHVybiAxCgogIGlu
Zm8gIkF0dGFjaGluZyBSZXNlcnZlZCBJUCAkcmlwX2lkIHRvIGluc3RhbmNlICRJTlNUQU5DRV9J
RC4uLiIKICB2YyByZXNlcnZlZC1pcCBhdHRhY2ggIiRyaXBfaWQiIC0taW5zdGFuY2UtaWQ9IiRJ
TlNUQU5DRV9JRCIgPi90bXAvcmVmcmVzaGlwLXZ1bHRyLXJpcC1hdHRhY2gub3V0IDI+L3RtcC9y
ZWZyZXNoaXAtdnVsdHItcmlwLWF0dGFjaC5lcnIgfHwgewogICAgZXJyICJWdWx0ciBhdHRhY2gg
ZmFpbGVkOiIKICAgIGNhdCAvdG1wL3JlZnJlc2hpcC12dWx0ci1yaXAtYXR0YWNoLmVyciA+JjIg
Mj4vZGV2L251bGwgfHwgdHJ1ZQogICAgcmV0dXJuIDEKICB9CiAgc2xlZXAgMwp9CgpkZXRhY2hf
cmVzZXJ2ZWRfaXAoKSB7CiAgbG9jYWwgcmlwX2lkPSIkMSIKICBbWyAteiAiJHJpcF9pZCIgXV0g
JiYgcmV0dXJuIDAKICBpbmZvICJEZXRhY2hpbmcgb2xkIFJlc2VydmVkIElQICRyaXBfaWQuLi4i
CiAgdmMgcmVzZXJ2ZWQtaXAgZGV0YWNoICIkcmlwX2lkIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1
ZQp9CgpkZWxldGVfcmVzZXJ2ZWRfaXAoKSB7CiAgbG9jYWwgcmlwX2lkPSIkMSIKICBbWyAteiAi
JHJpcF9pZCIgXV0gJiYgcmV0dXJuIDAKICBpbmZvICJEZWxldGluZyBvbGQgbWFuYWdlZCBSZXNl
cnZlZCBJUCAkcmlwX2lkLi4uIgogIHZjIHJlc2VydmVkLWlwIGRlbGV0ZSAiJHJpcF9pZCIgPi9k
ZXYvbnVsbCAyPiYxIHx8IHRydWUKfQoKZ2V0X2RlZmF1bHRfaWZhY2UoKSB7CiAgaXAgcm91dGUg
c2hvdyBkZWZhdWx0IDI+L2Rldi9udWxsIHwgYXdrICd7cHJpbnQgJDU7IGV4aXR9Jwp9CgplbnN1
cmVfbGludXhfaXAoKSB7CiAgbG9jYWwgaXBhZGRyPSIkMSIgcHJlZml4PSIkezI6LSRERUZBVUxU
X0xJTlVYX1BSRUZJWH0iIGlmYWNlCiAgW1sgLXogIiRpcGFkZHIiIHx8ICIkaXBhZGRyIiA9PSAi
bnVsbCIgXV0gJiYgeyBlcnIgIk5vIFJlc2VydmVkIElQIGFkZHJlc3MgZm91bmQuIjsgcmV0dXJu
IDE7IH0KCiAgaWZhY2U9IiQoZ2V0X2RlZmF1bHRfaWZhY2UpIgogIGlmIFtbIC16ICIkaWZhY2Ui
IF1dOyB0aGVuCiAgICBlcnIgIkNvdWxkIG5vdCBkZXRlY3QgZGVmYXVsdCBuZXR3b3JrIGludGVy
ZmFjZS4iCiAgICByZXR1cm4gMQogIGZpCgogIGlmIGlwIC1vIC1mIGluZXQgYWRkciBzaG93IGRl
diAiJGlmYWNlIiB8IGF3ayAne3ByaW50ICQ0fScgfCBjdXQgLWQvIC1mMSB8IGdyZXAgLUZ4cSAi
JGlwYWRkciI7IHRoZW4KICAgIGxvZyAiTGludXggYWxyZWFkeSBoYXMgUmVzZXJ2ZWQgSVAgJGlw
YWRkciBvbiAkaWZhY2UuIgogIGVsc2UKICAgIGluZm8gIkFkZGluZyBSZXNlcnZlZCBJUCBpbnNp
ZGUgTGludXg6ICRpcGFkZHIvJHByZWZpeCBvbiAkaWZhY2UiCiAgICBpcCBhZGRyIGFkZCAiJGlw
YWRkci8kcHJlZml4IiBkZXYgIiRpZmFjZSIgfHwgewogICAgICBlcnIgIkZhaWxlZCB0byBhZGQg
JGlwYWRkci8kcHJlZml4IG9uICRpZmFjZS4iCiAgICAgIHJldHVybiAxCiAgICB9CiAgICBsb2cg
IkxpbnV4IElQIGVuYWJsZWQuIgogIGZpCn0KCnJlbW92ZV9saW51eF9pcCgpIHsKICBsb2NhbCBp
cGFkZHI9IiQxIiBwcmVmaXg9IiR7MjotJERFRkFVTFRfTElOVVhfUFJFRklYfSIgaWZhY2UKICBb
WyAteiAiJGlwYWRkciIgfHwgIiRpcGFkZHIiID09ICJudWxsIiBdXSAmJiByZXR1cm4gMAogIGlm
YWNlPSIkKGdldF9kZWZhdWx0X2lmYWNlKSIKICBbWyAteiAiJGlmYWNlIiBdXSAmJiByZXR1cm4g
MAogIGlmIGlwIC1vIC1mIGluZXQgYWRkciBzaG93IGRldiAiJGlmYWNlIiB8IGF3ayAne3ByaW50
ICQ0fScgfCBjdXQgLWQvIC1mMSB8IGdyZXAgLUZ4cSAiJGlwYWRkciI7IHRoZW4KICAgIGluZm8g
IlJlbW92aW5nIG9sZCBMaW51eCBJUDogJGlwYWRkci8kcHJlZml4IGZyb20gJGlmYWNlIgogICAg
aXAgYWRkciBkZWwgIiRpcGFkZHIvJHByZWZpeCIgZGV2ICIkaWZhY2UiID4vZGV2L251bGwgMj4m
MSB8fCBpcCBhZGRyIGRlbCAiJGlwYWRkci8zMiIgZGV2ICIkaWZhY2UiID4vZGV2L251bGwgMj4m
MSB8fCB0cnVlCiAgZmkKfQoKY3JlYXRlX29yX3ZlcmlmeV9zZWNvbmRhcnkoKSB7CiAgbG9hZF9j
b25maWcKICB3cml0ZV92dWx0cl9jbGlfY29uZmlnCiAgbWlzc2luZ19jb25maWcgVlVMVFJfQVBJ
X0tFWSBJTlNUQU5DRV9JRCBSRUdJT04gfHwgcmV0dXJuIDEKCiAgbG9jYWwgY3VycmVudF9pZCBj
dXJyZW50X2lwIGN1cnJlbnRfcHJlZml4IGxhYmVsCiAgY3VycmVudF9pZD0iJChmaW5kX2N1cnJl
bnRfbWFuYWdlZF9yZXNlcnZlZF9pcF9pZCkiCgogIGlmIFtbIC16ICIkY3VycmVudF9pZCIgXV07
IHRoZW4KICAgIGxhYmVsPSIke1JJUF9QUkVGSVg6LSRSSVBfUFJFRklYfS1pbml0aWFsLSQoZGF0
ZSArJVklbSVkJUglTSVTKSIKICAgIGN1cnJlbnRfaWQ9IiQoY3JlYXRlX3Jlc2VydmVkX2lwICIk
bGFiZWwiKSIgfHwgcmV0dXJuIDEKICAgIGF0dGFjaF9yZXNlcnZlZF9pcCAiJGN1cnJlbnRfaWQi
IHx8IHsgZGVsZXRlX3Jlc2VydmVkX2lwICIkY3VycmVudF9pZCI7IHJldHVybiAxOyB9CiAgZWxz
ZQogICAgaW5mbyAiRm91bmQgbWFuYWdlZCBSZXNlcnZlZCBJUCBhbHJlYWR5IGF0dGFjaGVkOiAk
Y3VycmVudF9pZCIKICBmaQoKICBjdXJyZW50X2lwPSIkKGdldF9yZXNlcnZlZF9pcF9hZGRyZXNz
ICIkY3VycmVudF9pZCIpIgogIGN1cnJlbnRfcHJlZml4PSIkKGdldF9yZXNlcnZlZF9pcF9wcmVm
aXggIiRjdXJyZW50X2lkIikiCiAgaWYgW1sgLXogIiRjdXJyZW50X2lwIiBdXTsgdGhlbgogICAg
ZXJyICJDb3VsZCBub3QgcmVhZCB0aGUgUmVzZXJ2ZWQgSVAgYWRkcmVzcyBmb3IgJGN1cnJlbnRf
aWQuIgogICAgcmV0dXJuIDEKICBmaQoKICBzZXRfY29uZiBDVVJSRU5UX1JFU0VSVkVEX0lQX0lE
ICIkY3VycmVudF9pZCIKICBzZXRfY29uZiBDVVJSRU5UX1JFU0VSVkVEX0lQICIkY3VycmVudF9p
cCIKICBzZXRfY29uZiBMSU5VWF9QUkVGSVggIiRjdXJyZW50X3ByZWZpeCIKCiAgZWNobwogIGVj
aG8gIiR7Qk9MRH1SZXNlcnZlZCBJUCByZWFkeSR7UkVTRVR9IgogIGVjaG8gIiAgSW5zdGFuY2U6
ICAgICAgICR7SU5TVEFOQ0VfTEFCRUw6LSRJTlNUQU5DRV9JRH0iCiAgZWNobyAiICBJbnN0YW5j
ZSBJRDogICAgJElOU1RBTkNFX0lEIgogIGVjaG8gIiAgUmVnaW9uOiAgICAgICAgICRSRUdJT04i
CiAgZWNobyAiICBSZXNlcnZlZCBJUCBJRDogJGN1cnJlbnRfaWQiCiAgZWNobyAiICBQdWJsaWMg
SVA6ICAgICAgJGN1cnJlbnRfaXAiCiAgZWNobyAiICBMaW51eCBwcmVmaXg6ICAgLyRjdXJyZW50
X3ByZWZpeCIKCiAgZW5zdXJlX2xpbnV4X2lwICIkY3VycmVudF9pcCIgIiRjdXJyZW50X3ByZWZp
eCIKCiAgaWYgW1sgLW4gIiR7Q0ZfUkVDT1JEX0lEOi19IiAmJiAtbiAiJHtDRl9aT05FX0lEOi19
IiAmJiAtbiAiJHtDRl9BUElfVE9LRU46LX0iICYmIC1uICIke1NVQkRPTUFJTjotfSIgXV07IHRo
ZW4KICAgIGlmIGFza195ZXNfbm8gIlVwZGF0ZSBDbG91ZGZsYXJlICRTVUJET01BSU4gdG8gY3Vy
cmVudCBSZXNlcnZlZCBJUCAkY3VycmVudF9pcCBub3ciICJ5IjsgdGhlbgogICAgICBjbG91ZGZs
YXJlX3VwZGF0ZV9yZWNvcmQgIiRjdXJyZW50X2lwIiB8fCByZXR1cm4gMQogICAgZmkKICBmaQp9
CgpjZl9yZXF1ZXN0KCkgewogIGxvY2FsIG1ldGhvZD0iJDEiIGVuZHBvaW50PSIkMiIgZGF0YT0i
JHszOi19IgogIGlmIFtbIC1uICIkZGF0YSIgXV07IHRoZW4KICAgIGN1cmwgLXNTIC1YICIkbWV0
aG9kIiAiaHR0cHM6Ly9hcGkuY2xvdWRmbGFyZS5jb20vY2xpZW50L3Y0JGVuZHBvaW50IiBcCiAg
ICAgIC1IICJBdXRob3JpemF0aW9uOiBCZWFyZXIgJENGX0FQSV9UT0tFTiIgXAogICAgICAtSCAi
Q29udGVudC1UeXBlOiBhcHBsaWNhdGlvbi9qc29uIiBcCiAgICAgIC0tZGF0YSAiJGRhdGEiCiAg
ZWxzZQogICAgY3VybCAtc1MgLVggIiRtZXRob2QiICJodHRwczovL2FwaS5jbG91ZGZsYXJlLmNv
bS9jbGllbnQvdjQkZW5kcG9pbnQiIFwKICAgICAgLUggIkF1dGhvcml6YXRpb246IEJlYXJlciAk
Q0ZfQVBJX1RPS0VOIiBcCiAgICAgIC1IICJDb250ZW50LVR5cGU6IGFwcGxpY2F0aW9uL2pzb24i
CiAgZmkKfQoKY2xvdWRmbGFyZV91cGRhdGVfcmVjb3JkKCkgewogIGxvY2FsIG5ld19pcD0iJDEi
IHJlc3BvbnNlIHN1Y2Nlc3MgZGF0YSB0dGwgcHJveGllZAogIGxvYWRfY29uZmlnCiAgbWlzc2lu
Z19jb25maWcgQ0ZfQVBJX1RPS0VOIENGX1pPTkVfSUQgQ0ZfUkVDT1JEX0lEIFNVQkRPTUFJTiB8
fCByZXR1cm4gMQogIHR0bD0iJHtDRl9UVEw6LTYwfSIKICBwcm94aWVkPSIke0NGX1BST1hJRUQ6
LWZhbHNlfSIKICBkYXRhPSIkKGpxIC1uIFwKICAgIC0tYXJnIHR5cGUgIkEiIFwKICAgIC0tYXJn
IG5hbWUgIiRTVUJET01BSU4iIFwKICAgIC0tYXJnIGNvbnRlbnQgIiRuZXdfaXAiIFwKICAgIC0t
YXJnanNvbiB0dGwgIiR0dGwiIFwKICAgIC0tYXJnanNvbiBwcm94aWVkICIkcHJveGllZCIgXAog
ICAgJ3t0eXBlOiR0eXBlLG5hbWU6JG5hbWUsY29udGVudDokY29udGVudCx0dGw6JHR0bCxwcm94
aWVkOiRwcm94aWVkfScpIgoKICByZXNwb25zZT0iJChjZl9yZXF1ZXN0IFBBVENIICIvem9uZXMv
JENGX1pPTkVfSUQvZG5zX3JlY29yZHMvJENGX1JFQ09SRF9JRCIgIiRkYXRhIikiCiAgc3VjY2Vz
cz0iJChlY2hvICIkcmVzcG9uc2UiIHwganEgLXIgJy5zdWNjZXNzIC8vIGZhbHNlJyAyPi9kZXYv
bnVsbCkiCiAgaWYgW1sgIiRzdWNjZXNzIiAhPSAidHJ1ZSIgXV07IHRoZW4KICAgIGVyciAiQ2xv
dWRmbGFyZSB1cGRhdGUgZmFpbGVkOiIKICAgIGVjaG8gIiRyZXNwb25zZSIgfCBqcSAuIDI+L2Rl
di9udWxsIHx8IGVjaG8gIiRyZXNwb25zZSIKICAgIHJldHVybiAxCiAgZmkKICBsb2cgIkNsb3Vk
ZmxhcmUgdXBkYXRlZDogJFNVQkRPTUFJTiAtPiAkbmV3X2lwIgp9CgpjbG91ZGZsYXJlX3NldHVw
KCkgewogIGxvYWRfY29uZmlnCiAgbG9jYWwgdG9rZW4gZG9tYWluIHN1YmRvbWFpbiB6b25lX2pz
b24gem9uZV9pZCByZWNvcmRfanNvbiByZWNvcmRfaWQgcmVjb3JkX2NvdW50IGN1cnJlbnRfaXAg
ZGF0YSByZXNwb25zZSB0dGwKCiAgZWNobwogIGVjaG8gIiR7Qk9MRH1DbG91ZGZsYXJlIHNldHVw
JHtSRVNFVH0iCiAgZWNobyAiVG9rZW4gcGVybWlzc2lvbiBuZWVkZWQ6IFpvbmU6RE5TOkVkaXQg
YW5kIFpvbmU6Wm9uZTpSZWFkIGZvciB5b3VyIGRvbWFpbi4iCgogIGlmIFtbIC1uICIke0NGX0FQ
SV9UT0tFTjotfSIgXV07IHRoZW4KICAgIGlmIGFza195ZXNfbm8gIktlZXAgZXhpc3RpbmcgQ2xv
dWRmbGFyZSB0b2tlbiAkKG1hc2sgIiRDRl9BUElfVE9LRU4iKSIgInkiOyB0aGVuCiAgICAgIHRv
a2VuPSIkQ0ZfQVBJX1RPS0VOIgogICAgZWxzZQogICAgICB0b2tlbj0iJChhc2tfc2VjcmV0ICJQ
YXN0ZSBDbG91ZGZsYXJlIEFQSSB0b2tlbiIpIgogICAgZmkKICBlbHNlCiAgICB0b2tlbj0iJChh
c2tfc2VjcmV0ICJQYXN0ZSBDbG91ZGZsYXJlIEFQSSB0b2tlbiIpIgogIGZpCiAgW1sgLXogIiR0
b2tlbiIgXV0gJiYgeyBlcnIgIkNsb3VkZmxhcmUgdG9rZW4gY2Fubm90IGJlIGVtcHR5LiI7IHJl
dHVybiAxOyB9CiAgc2V0X2NvbmYgQ0ZfQVBJX1RPS0VOICIkdG9rZW4iCiAgQ0ZfQVBJX1RPS0VO
PSIkdG9rZW4iCgogIGRvbWFpbj0iJChhc2sgIlJvb3QgZG9tYWluIC8gem9uZSBuYW1lIiAiJHtE
T01BSU46LWV4YW1wbGUuY29tfSIpIgogIFtbICIkZG9tYWluIiA9PSAiZXhhbXBsZS5jb20iIHx8
IC16ICIkZG9tYWluIiBdXSAmJiB7IGVyciAiUGxlYXNlIGVudGVyIHlvdXIgcmVhbCByb290IGRv
bWFpbiwgbGlrZSB5b3VyZG9tYWluLmNvbSI7IHJldHVybiAxOyB9CiAgc2V0X2NvbmYgRE9NQUlO
ICIkZG9tYWluIgogIERPTUFJTj0iJGRvbWFpbiIKCiAgem9uZV9qc29uPSIkKGNmX3JlcXVlc3Qg
R0VUICIvem9uZXM/bmFtZT0kRE9NQUlOIikiCiAgem9uZV9pZD0iJChlY2hvICIkem9uZV9qc29u
IiB8IGpxIC1yICcucmVzdWx0WzBdLmlkIC8vIGVtcHR5JyAyPi9kZXYvbnVsbCkiCiAgaWYgW1sg
LXogIiR6b25lX2lkIiBdXTsgdGhlbgogICAgZXJyICJDb3VsZCBub3QgZmluZCBDbG91ZGZsYXJl
IHpvbmUgZm9yICRET01BSU4uIEFQSSByZXNwb25zZToiCiAgICBlY2hvICIkem9uZV9qc29uIiB8
IGpxIC4gMj4vZGV2L251bGwgfHwgZWNobyAiJHpvbmVfanNvbiIKICAgIHJldHVybiAxCiAgZmkK
ICBzZXRfY29uZiBDRl9aT05FX0lEICIkem9uZV9pZCIKICBDRl9aT05FX0lEPSIkem9uZV9pZCIK
CiAgc3ViZG9tYWluPSIkKGFzayAiRnVsbCBzdWJkb21haW4gZm9yIFZMRVNTIiAiJHtTVUJET01B
SU46LXZsZXNzLiRET01BSU59IikiCiAgW1sgLXogIiRzdWJkb21haW4iIF1dICYmIHsgZXJyICJT
dWJkb21haW4gY2Fubm90IGJlIGVtcHR5LiI7IHJldHVybiAxOyB9CiAgc2V0X2NvbmYgU1VCRE9N
QUlOICIkc3ViZG9tYWluIgogIFNVQkRPTUFJTj0iJHN1YmRvbWFpbiIKCiAgdHRsPSIkKGFzayAi
Q2xvdWRmbGFyZSBUVEwgc2Vjb25kcyIgIiR7Q0ZfVFRMOi02MH0iKSIKICBbWyAiJHR0bCIgPX4g
XlswLTldKyQgXV0gfHwgdHRsPSI2MCIKICBzZXRfY29uZiBDRl9UVEwgIiR0dGwiCiAgQ0ZfVFRM
PSIkdHRsIgoKICBzZXRfY29uZiBDRl9QUk9YSUVEICJmYWxzZSIKICBDRl9QUk9YSUVEPSJmYWxz
ZSIKCiAgcmVjb3JkX2pzb249IiQoY2ZfcmVxdWVzdCBHRVQgIi96b25lcy8kQ0ZfWk9ORV9JRC9k
bnNfcmVjb3Jkcz90eXBlPUEmbmFtZT0kU1VCRE9NQUlOIikiCiAgcmVjb3JkX2NvdW50PSIkKGVj
aG8gIiRyZWNvcmRfanNvbiIgfCBqcSAnLnJlc3VsdCB8IGxlbmd0aCcgMj4vZGV2L251bGwgfHwg
ZWNobyAwKSIKCiAgaWYgW1sgIiRyZWNvcmRfY291bnQiIC1ndCAwIF1dOyB0aGVuCiAgICByZWNv
cmRfaWQ9IiQoZWNobyAiJHJlY29yZF9qc29uIiB8IGpxIC1yICcucmVzdWx0WzBdLmlkJykiCiAg
ICBzZXRfY29uZiBDRl9SRUNPUkRfSUQgIiRyZWNvcmRfaWQiCiAgICBsb2cgIkZvdW5kIGV4aXN0
aW5nIEEgcmVjb3JkIGZvciAkU1VCRE9NQUlOLiIKICBlbHNlCiAgICB3YXJuICJObyBBIHJlY29y
ZCBmb3VuZCBmb3IgJFNVQkRPTUFJTi4iCiAgICBsb2FkX2NvbmZpZwogICAgY3VycmVudF9pcD0i
JHtDVVJSRU5UX1JFU0VSVkVEX0lQOi19IgogICAgaWYgW1sgLXogIiRjdXJyZW50X2lwIiAmJiAt
biAiJHtDVVJSRU5UX1JFU0VSVkVEX0lQX0lEOi19IiBdXTsgdGhlbgogICAgICBjdXJyZW50X2lw
PSIkKGdldF9yZXNlcnZlZF9pcF9hZGRyZXNzICIkQ1VSUkVOVF9SRVNFUlZFRF9JUF9JRCIpIgog
ICAgZmkKICAgIGN1cnJlbnRfaXA9IiQoYXNrICJJbml0aWFsIElQIGZvciBuZXcgQSByZWNvcmQi
ICIke2N1cnJlbnRfaXA6LX0iKSIKICAgIFtbIC16ICIkY3VycmVudF9pcCIgXV0gJiYgeyBlcnIg
IkluaXRpYWwgSVAgY2Fubm90IGJlIGVtcHR5LiI7IHJldHVybiAxOyB9CgogICAgaWYgYXNrX3ll
c19ubyAiQ3JlYXRlIEROUy1vbmx5IEEgcmVjb3JkICRTVUJET01BSU4gLT4gJGN1cnJlbnRfaXAi
ICJ5IjsgdGhlbgogICAgICBkYXRhPSIkKGpxIC1uIFwKICAgICAgICAtLWFyZyB0eXBlICJBIiBc
CiAgICAgICAgLS1hcmcgbmFtZSAiJFNVQkRPTUFJTiIgXAogICAgICAgIC0tYXJnIGNvbnRlbnQg
IiRjdXJyZW50X2lwIiBcCiAgICAgICAgLS1hcmdqc29uIHR0bCAiJHR0bCIgXAogICAgICAgIC0t
YXJnanNvbiBwcm94aWVkIGZhbHNlIFwKICAgICAgICAne3R5cGU6JHR5cGUsbmFtZTokbmFtZSxj
b250ZW50OiRjb250ZW50LHR0bDokdHRsLHByb3hpZWQ6JHByb3hpZWR9JykiCiAgICAgIHJlc3Bv
bnNlPSIkKGNmX3JlcXVlc3QgUE9TVCAiL3pvbmVzLyRDRl9aT05FX0lEL2Ruc19yZWNvcmRzIiAi
JGRhdGEiKSIKICAgICAgaWYgW1sgIiQoZWNobyAiJHJlc3BvbnNlIiB8IGpxIC1yICcuc3VjY2Vz
cyAvLyBmYWxzZScpIiAhPSAidHJ1ZSIgXV07IHRoZW4KICAgICAgICBlcnIgIkNvdWxkIG5vdCBj
cmVhdGUgRE5TIHJlY29yZDoiCiAgICAgICAgZWNobyAiJHJlc3BvbnNlIiB8IGpxIC4gMj4vZGV2
L251bGwgfHwgZWNobyAiJHJlc3BvbnNlIgogICAgICAgIHJldHVybiAxCiAgICAgIGZpCiAgICAg
IHJlY29yZF9pZD0iJChlY2hvICIkcmVzcG9uc2UiIHwganEgLXIgJy5yZXN1bHQuaWQnKSIKICAg
ICAgc2V0X2NvbmYgQ0ZfUkVDT1JEX0lEICIkcmVjb3JkX2lkIgogICAgICBsb2cgIkNyZWF0ZWQg
QSByZWNvcmQuIgogICAgZWxzZQogICAgICBlcnIgIkNsb3VkZmxhcmUgc2V0dXAgY2FuY2VsbGVk
LiIKICAgICAgcmV0dXJuIDEKICAgIGZpCiAgZmkKCiAgbG9nICJDbG91ZGZsYXJlIGNvbmZpZyBz
YXZlZC4iCn0KCnJlZnJlc2hfaXAoKSB7CiAgUVVJRVQ9IiR7UVVJRVQ6LTB9IgogIGxvYWRfY29u
ZmlnCiAgd3JpdGVfdnVsdHJfY2xpX2NvbmZpZwogIG1pc3NpbmdfY29uZmlnIFZVTFRSX0FQSV9L
RVkgSU5TVEFOQ0VfSUQgUkVHSU9OIENGX0FQSV9UT0tFTiBDRl9aT05FX0lEIENGX1JFQ09SRF9J
RCBTVUJET01BSU4gfHwgcmV0dXJuIDEKCiAgaWYgISB2Y19qc29uIGluc3RhbmNlIGxpc3QgLS1w
ZXItcGFnZSAxID4vZGV2L251bGwgMj4mMTsgdGhlbgogICAgZXJyICJWdWx0ciBDTEkgaXMgbm90
IGF1dGhlbnRpY2F0ZWQuIFJ1biB0aGUgc2V0dXAgbWVudSBhbmQgY2hvb3NlIFZ1bHRyIEFQSSBs
b2dpbi9kaXNjb3ZlcnkuIgogICAgcmV0dXJuIDEKICBmaQoKICBsb2NhbCBvbGRfaWQgb2xkX2lw
IG9sZF9wcmVmaXggb2xkX2xhYmVsIG5ld19sYWJlbCBuZXdfaWQgbmV3X2lwIG5ld19wcmVmaXgg
Y2Zfb2sKICBvbGRfaWQ9IiQoZmluZF9jdXJyZW50X21hbmFnZWRfcmVzZXJ2ZWRfaXBfaWQpIgog
IG9sZF9pcD0iIgogIG9sZF9wcmVmaXg9IiR7TElOVVhfUFJFRklYOi0kREVGQVVMVF9MSU5VWF9Q
UkVGSVh9IgogIG9sZF9sYWJlbD0iIgogIGlmIFtbIC1uICIkb2xkX2lkIiBdXTsgdGhlbgogICAg
b2xkX2lwPSIkKGdldF9yZXNlcnZlZF9pcF9hZGRyZXNzICIkb2xkX2lkIikiCiAgICBvbGRfcHJl
Zml4PSIkKGdldF9yZXNlcnZlZF9pcF9wcmVmaXggIiRvbGRfaWQiKSIKICAgIG9sZF9sYWJlbD0i
JChnZXRfcmVzZXJ2ZWRfaXBfZmllbGQgIiRvbGRfaWQiIGxhYmVsKSIKICBmaQoKICBuZXdfbGFi
ZWw9IiR7UklQX1BSRUZJWDotJFJJUF9QUkVGSVh9LSQoZGF0ZSArJVklbSVkJUglTSVTKSIKICBu
ZXdfaWQ9IiQoY3JlYXRlX3Jlc2VydmVkX2lwICIkbmV3X2xhYmVsIikiIHx8IHJldHVybiAxCiAg
YXR0YWNoX3Jlc2VydmVkX2lwICIkbmV3X2lkIiB8fCB7IGRlbGV0ZV9yZXNlcnZlZF9pcCAiJG5l
d19pZCI7IHJldHVybiAxOyB9CgogIG5ld19pcD0iJChnZXRfcmVzZXJ2ZWRfaXBfYWRkcmVzcyAi
JG5ld19pZCIpIgogIG5ld19wcmVmaXg9IiQoZ2V0X3Jlc2VydmVkX2lwX3ByZWZpeCAiJG5ld19p
ZCIpIgogIGlmIFtbIC16ICIkbmV3X2lwIiBdXTsgdGhlbgogICAgZXJyICJGYWlsZWQgdG8gcmVh
ZCBuZXcgUmVzZXJ2ZWQgSVAuIERlbGV0aW5nICRuZXdfaWQuIgogICAgZGV0YWNoX3Jlc2VydmVk
X2lwICIkbmV3X2lkIgogICAgZGVsZXRlX3Jlc2VydmVkX2lwICIkbmV3X2lkIgogICAgcmV0dXJu
IDEKICBmaQogIGxvZyAiTmV3IFJlc2VydmVkIElQOiAkbmV3X2lwICgkbmV3X2lkKSIKCiAgZW5z
dXJlX2xpbnV4X2lwICIkbmV3X2lwIiAiJG5ld19wcmVmaXgiIHx8IHdhcm4gIlZ1bHRyIGF0dGFj
aGVkIHRoZSBJUCwgYnV0IExpbnV4IElQIGFkZCBmYWlsZWQuIENoZWNrIG5ldHdvcmsgY29uZmln
IG1hbnVhbGx5LiIKCiAgaW5mbyAiVXBkYXRpbmcgQ2xvdWRmbGFyZTogJFNVQkRPTUFJTiAtPiAk
bmV3X2lwIgogIGlmIGNsb3VkZmxhcmVfdXBkYXRlX3JlY29yZCAiJG5ld19pcCI7IHRoZW4KICAg
IGNmX29rPTEKICBlbHNlCiAgICBjZl9vaz0wCiAgZmkKCiAgaWYgW1sgIiRjZl9vayIgIT0gIjEi
IF1dOyB0aGVuCiAgICB3YXJuICJSb2xsaW5nIGJhY2sgVnVsdHIgYXR0YWNobWVudCBiZWNhdXNl
IENsb3VkZmxhcmUgZmFpbGVkLiIKICAgIHJlbW92ZV9saW51eF9pcCAiJG5ld19pcCIgIiRuZXdf
cHJlZml4IgogICAgZGV0YWNoX3Jlc2VydmVkX2lwICIkbmV3X2lkIgogICAgZGVsZXRlX3Jlc2Vy
dmVkX2lwICIkbmV3X2lkIgogICAgaWYgW1sgLW4gIiRvbGRfaWQiIF1dOyB0aGVuCiAgICAgIGF0
dGFjaF9yZXNlcnZlZF9pcCAiJG9sZF9pZCIgfHwgdHJ1ZQogICAgICBbWyAtbiAiJG9sZF9pcCIg
XV0gJiYgZW5zdXJlX2xpbnV4X2lwICIkb2xkX2lwIiAiJG9sZF9wcmVmaXgiIHx8IHRydWUKICAg
IGZpCiAgICByZXR1cm4gMQogIGZpCgogIHNldF9jb25mIENVUlJFTlRfUkVTRVJWRURfSVBfSUQg
IiRuZXdfaWQiCiAgc2V0X2NvbmYgQ1VSUkVOVF9SRVNFUlZFRF9JUCAiJG5ld19pcCIKICBzZXRf
Y29uZiBMSU5VWF9QUkVGSVggIiRuZXdfcHJlZml4IgoKICBpZiBbWyAtbiAiJG9sZF9pZCIgJiYg
IiRvbGRfaWQiICE9ICIkbmV3X2lkIiBdXTsgdGhlbgogICAgcmVtb3ZlX2xpbnV4X2lwICIkb2xk
X2lwIiAiJG9sZF9wcmVmaXgiCiAgICBpZiBbWyAiJG9sZF9sYWJlbCIgPT0gIiR7UklQX1BSRUZJ
WDotJFJJUF9QUkVGSVh9IiogXV07IHRoZW4KICAgICAgZGV0YWNoX3Jlc2VydmVkX2lwICIkb2xk
X2lkIgogICAgICBkZWxldGVfcmVzZXJ2ZWRfaXAgIiRvbGRfaWQiCiAgICBlbHNlCiAgICAgIHdh
cm4gIk9sZCBSZXNlcnZlZCBJUCAnJG9sZF9pZCcgbGFiZWwgJyRvbGRfbGFiZWwnIHdhcyBub3Qg
Y3JlYXRlZCBieSB0aGlzIHRvb2wsIHNvIEkgZGlkIG5vdCBkZWxldGUgaXQuIERldGFjaC9kZWxl
dGUgaXQgbWFudWFsbHkgaWYgeW91IHdhbnQuIgogICAgZmkKICBmaQoKICBsb2cgIkRvbmU6ICRT
VUJET01BSU4gbm93IHBvaW50cyB0byAkbmV3X2lwIgp9Cgpub3JtYWxpemVfaW50ZXJ2YWwoKSB7
CiAgbG9jYWwgeD0iJDEiIG4KICB4PSIkKGVjaG8gIiR4IiB8IHRyICdbOnVwcGVyOl0nICdbOmxv
d2VyOl0nIHwgdHIgLWQgJyAnKSIKICBjYXNlICIkeCIgaW4KICAgICptaW51dGVzKSBuPSIke3gl
bWludXRlc30iOyBlY2hvICIke259bWluIiA7OwogICAgKm1pbnV0ZSkgIG49IiR7eCVtaW51dGV9
IjsgIGVjaG8gIiR7bn1taW4iIDs7CiAgICAqbWlucykgICAgbj0iJHt4JW1pbnN9IjsgICAgZWNo
byAiJHtufW1pbiIgOzsKICAgICptaW4pICAgICBuPSIke3glbWlufSI7ICAgICBlY2hvICIke259
bWluIiA7OwogICAgKm0pICAgICAgIG49IiR7eCVtfSI7ICAgICAgIGVjaG8gIiR7bn1taW4iIDs7
CiAgICAqaG91cnMpICAgbj0iJHt4JWhvdXJzfSI7ICAgZWNobyAiJHtufWgiIDs7CiAgICAqaG91
cikgICAgbj0iJHt4JWhvdXJ9IjsgICAgZWNobyAiJHtufWgiIDs7CiAgICAqaHJzKSAgICAgbj0i
JHt4JWhyc30iOyAgICAgZWNobyAiJHtufWgiIDs7CiAgICAqaHIpICAgICAgbj0iJHt4JWhyfSI7
ICAgICAgZWNobyAiJHtufWgiIDs7CiAgICAqaCkgICAgICAgbj0iJHt4JWh9IjsgICAgICAgZWNo
byAiJHtufWgiIDs7CiAgICAqc2Vjb25kcykgbj0iJHt4JXNlY29uZHN9IjsgZWNobyAiJHtufXMi
IDs7CiAgICAqc2Vjb25kKSAgbj0iJHt4JXNlY29uZH0iOyAgZWNobyAiJHtufXMiIDs7CiAgICAq
c2VjKSAgICAgbj0iJHt4JXNlY30iOyAgICAgZWNobyAiJHtufXMiIDs7CiAgICAqcykgICAgICAg
bj0iJHt4JXN9IjsgICAgICAgZWNobyAiJHtufXMiIDs7CiAgICAqKQogICAgICBpZiBbWyAiJHgi
ID1+IF5bMC05XSskIF1dOyB0aGVuIGVjaG8gIiR7eH1taW4iOyBlbHNlIGVjaG8gIiI7IGZpCiAg
ICAgIDs7CiAgZXNhYwp9CgpzZXR1cF90aW1lcigpIHsKICBpbnN0YWxsX3NlbGZfYW5kX3dyYXBw
ZXIgfHwgcmV0dXJuIDEKICBsb2NhbCByYXcgaW50ZXJ2YWwKICByYXc9IiQoYXNrICJSZWZyZXNo
IGludGVydmFsLCBleGFtcGxlczogMzBtLCAxaCwgOTBtLCA2aCIgIjFoIikiCiAgaW50ZXJ2YWw9
IiQobm9ybWFsaXplX2ludGVydmFsICIkcmF3IikiCiAgaWYgW1sgLXogIiRpbnRlcnZhbCIgfHwg
ISAiJGludGVydmFsIiA9fiBeWzAtOV0rKHN8bWlufGgpJCBdXTsgdGhlbgogICAgZXJyICJJbnZh
bGlkIGludGVydmFsLiBVc2UgZXhhbXBsZXMgbGlrZSAzMG0sIDFoLCA5MG0uIgogICAgcmV0dXJu
IDEKICBmaQoKICBjYXQgPiAiL2V0Yy9zeXN0ZW1kL3N5c3RlbS8kU0VSVklDRV9OQU1FIiA8PEVP
RjIKW1VuaXRdCkRlc2NyaXB0aW9uPVJlZnJlc2ggVnVsdHIgUmVzZXJ2ZWQgSVAgYW5kIENsb3Vk
ZmxhcmUgRE5TCldhbnRzPW5ldHdvcmstb25saW5lLnRhcmdldApBZnRlcj1uZXR3b3JrLW9ubGlu
ZS50YXJnZXQKCltTZXJ2aWNlXQpUeXBlPW9uZXNob3QKRXhlY1N0YXJ0PSRNQU5BR0VSIC0tcmVm
cmVzaCAtLXF1aWV0CkVPRjIKCiAgY2F0ID4gIi9ldGMvc3lzdGVtZC9zeXN0ZW0vJFRJTUVSX05B
TUUiIDw8RU9GMgpbVW5pdF0KRGVzY3JpcHRpb249UnVuIFZ1bHRyIHJlZnJlc2hpcCBhdXRvbWF0
aWNhbGx5CgpbVGltZXJdCk9uQm9vdFNlYz0ybWluCk9uVW5pdEFjdGl2ZVNlYz0kaW50ZXJ2YWwK
QWNjdXJhY3lTZWM9MzBzClBlcnNpc3RlbnQ9dHJ1ZQpVbml0PSRTRVJWSUNFX05BTUUKCltJbnN0
YWxsXQpXYW50ZWRCeT10aW1lcnMudGFyZ2V0CkVPRjIKCiAgc3lzdGVtY3RsIGRhZW1vbi1yZWxv
YWQKICBzeXN0ZW1jdGwgZW5hYmxlIC0tbm93ICIkVElNRVJfTkFNRSIKICBsb2cgIkF1dG8gcmVm
cmVzaCBlbmFibGVkIGV2ZXJ5ICRpbnRlcnZhbC4iCiAgc3lzdGVtY3RsIGxpc3QtdGltZXJzICIk
VElNRVJfTkFNRSIgLS1uby1wYWdlciB8fCB0cnVlCn0KCmRpc2FibGVfdGltZXIoKSB7CiAgc3lz
dGVtY3RsIGRpc2FibGUgLS1ub3cgIiRUSU1FUl9OQU1FIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1
ZQogIHJtIC1mICIvZXRjL3N5c3RlbWQvc3lzdGVtLyRUSU1FUl9OQU1FIiAiL2V0Yy9zeXN0ZW1k
L3N5c3RlbS8kU0VSVklDRV9OQU1FIgogIHN5c3RlbWN0bCBkYWVtb24tcmVsb2FkCiAgbG9nICJB
dXRvIHJlZnJlc2ggZGlzYWJsZWQuIgp9CgpzaG93X2NvbmZpZ19zaG9ydCgpIHsKICBsb2FkX2Nv
bmZpZwogIGVjaG8gIiR7Qk9MRH1TYXZlZCBjb25maWcke1JFU0VUfSIKICBlY2hvICIgIFByb3Zp
ZGVyOiAgICAgICAgICAgIFZ1bHRyIgogIGVjaG8gIiAgSW5zdGFuY2U6ICAgICAgICAgICAgJHtJ
TlNUQU5DRV9MQUJFTDotfSIKICBlY2hvICIgIEluc3RhbmNlIElEOiAgICAgICAgICR7SU5TVEFO
Q0VfSUQ6LX0iCiAgZWNobyAiICBSZWdpb246ICAgICAgICAgICAgICAke1JFR0lPTjotfSIKICBl
Y2hvICIgIE1haW4gSVAgdW50b3VjaGVkOiAgICR7TUFJTl9JUDotfSIKICBlY2hvICIgIFJlc2Vy
dmVkIElQIHByZWZpeDogICR7UklQX1BSRUZJWDotJFJJUF9QUkVGSVh9IgogIGVjaG8gIiAgQ3Vy
cmVudCBSSVAgSUQ6ICAgICAgJHtDVVJSRU5UX1JFU0VSVkVEX0lQX0lEOi19IgogIGVjaG8gIiAg
Q3VycmVudCBSSVAgSVA6ICAgICAgJHtDVVJSRU5UX1JFU0VSVkVEX0lQOi19IgogIGVjaG8gIiAg
TGludXggcHJlZml4OiAgICAgICAgLyR7TElOVVhfUFJFRklYOi0kREVGQVVMVF9MSU5VWF9QUkVG
SVh9IgogIGVjaG8gIiAgRG9tYWluOiAgICAgICAgICAgICAgJHtET01BSU46LX0iCiAgZWNobyAi
ICBTdWJkb21haW46ICAgICAgICAgICAke1NVQkRPTUFJTjotfSIKICBlY2hvICIgIENGIFpvbmUg
SUQ6ICAgICAgICAgICR7Q0ZfWk9ORV9JRDotfSIKICBlY2hvICIgIENGIFJlY29yZCBJRDogICAg
ICAgICR7Q0ZfUkVDT1JEX0lEOi19IgogIGlmIFtbIC1uICIke1ZVTFRSX0FQSV9LRVk6LX0iIF1d
OyB0aGVuCiAgICBlY2hvICIgIFZ1bHRyIEFQSSBrZXk6ICAgICAgICQobWFzayAiJFZVTFRSX0FQ
SV9LRVkiKSIKICBmaQogIGlmIFtbIC1uICIke0NGX0FQSV9UT0tFTjotfSIgXV07IHRoZW4KICAg
IGVjaG8gIiAgQ0YgVG9rZW46ICAgICAgICAgICAgJChtYXNrICIkQ0ZfQVBJX1RPS0VOIikiCiAg
ZmkKfQoKc3RhdHVzKCkgewogIGxvYWRfY29uZmlnCiAgd3JpdGVfdnVsdHJfY2xpX2NvbmZpZwog
IHNob3dfY29uZmlnX3Nob3J0CiAgZWNobwoKICBpZiByZXF1aXJlX2NtZCB2dWx0ci1jbGkgJiYg
W1sgLW4gIiR7VlVMVFJfQVBJX0tFWTotfSIgJiYgLW4gIiR7SU5TVEFOQ0VfSUQ6LX0iIF1dOyB0
aGVuCiAgICBlY2hvICIke0JPTER9VnVsdHIgUmVzZXJ2ZWQgSVAgc3RhdHVzJHtSRVNFVH0iCiAg
ICBsb2NhbCByaXBzX2pzb24gY291bnQKICAgIHJpcHNfanNvbj0iJCh2Y19qc29uIHJlc2VydmVk
LWlwIGxpc3QgLS1wZXItcGFnZSA1MDAgMj4vZGV2L251bGwgfHwgZWNobyAne30nKSIKICAgIGNv
dW50PSIkKGVjaG8gIiRyaXBzX2pzb24iIHwganEgLS1hcmcgaWlkICIkSU5TVEFOQ0VfSUQiICIk
anFfcmVzZXJ2ZWRfaXBzIHwgbWFwKHNlbGVjdCgoLmluc3RhbmNlX2lkIC8vIFwiXCIpID09IFwk
aWlkKSkgfCBsZW5ndGgiIDI+L2Rldi9udWxsIHx8IGVjaG8gMCkiCiAgICBpZiBbWyAiJGNvdW50
IiAtZ3QgMCBdXTsgdGhlbgogICAgICBlY2hvICIkcmlwc19qc29uIiB8IGpxIC1yIC0tYXJnIGlp
ZCAiJElOU1RBTkNFX0lEIiAiJGpxX3Jlc2VydmVkX2lwcyB8IG1hcChzZWxlY3QoKC5pbnN0YW5j
ZV9pZCAvLyBcIlwiKSA9PSBcJGlpZCkpW10gfCBcIiAgUmVzZXJ2ZWQgSVA6IFwoLmlwIC8vIC5z
dWJuZXQgLy8gXCJ1bmtub3duLWlwXCIpICBpZD1cKC5pZCkgIGxhYmVsPVwoLmxhYmVsIC8vIFwi
XCIpICByZWdpb249XCgucmVnaW9uIC8vIFwiXCIpXCIiCiAgICBlbHNlCiAgICAgIGVjaG8gIiAg
Tm8gUmVzZXJ2ZWQgSVBzIGF0dGFjaGVkIHRvIGNvbmZpZ3VyZWQgaW5zdGFuY2UuIgogICAgZmkK
ICBlbHNlCiAgICB3YXJuICJWdWx0ciBzdGF0dXMgdW5hdmFpbGFibGUuIENMSS9hdXRoL2NvbmZp
ZyBtYXkgYmUgbWlzc2luZy4iCiAgZmkKCiAgZWNobwogIGlmIFtbIC1uICIke1NVQkRPTUFJTjot
fSIgXV07IHRoZW4KICAgIGVjaG8gIiR7Qk9MRH1ETlMgY2hlY2ske1JFU0VUfSIKICAgIGVjaG8g
IiAgZGlnICtzaG9ydCAkU1VCRE9NQUlOOiAkKGRpZyArc2hvcnQgIiRTVUJET01BSU4iIEEgMj4v
ZGV2L251bGwgfCBwYXN0ZSAtc2QgJywnIC0gfHwgdHJ1ZSkiCiAgZmkKCiAgZWNobwogIGVjaG8g
IiR7Qk9MRH1MaW51eCBJUCBjaGVjayR7UkVTRVR9IgogIGlmIFtbIC1uICIke0NVUlJFTlRfUkVT
RVJWRURfSVA6LX0iIF1dOyB0aGVuCiAgICBpcCAtbyAtZiBpbmV0IGFkZHIgc2hvdyB8IGdyZXAg
LUYgIiRDVVJSRU5UX1JFU0VSVkVEX0lQIiB8fCBlY2hvICIgICRDVVJSRU5UX1JFU0VSVkVEX0lQ
IG5vdCBjdXJyZW50bHkgYWRkZWQgdG8gTGludXguIgogIGVsc2UKICAgIGVjaG8gIiAgTm8gY3Vy
cmVudCBSZXNlcnZlZCBJUCBzYXZlZC4iCiAgZmkKCiAgZWNobwogIGVjaG8gIiR7Qk9MRH1UaW1l
ciBzdGF0dXMke1JFU0VUfSIKICBzeXN0ZW1jdGwgaXMtZW5hYmxlZCAiJFRJTUVSX05BTUUiID4v
ZGV2L251bGwgMj4mMSAmJiBlY2hvICIgIEVuYWJsZWQ6IHllcyIgfHwgZWNobyAiICBFbmFibGVk
OiBubyIKICBzeXN0ZW1jdGwgaXMtYWN0aXZlICIkVElNRVJfTkFNRSIgPi9kZXYvbnVsbCAyPiYx
ICYmIGVjaG8gIiAgQWN0aXZlOiAgeWVzIiB8fCBlY2hvICIgIEFjdGl2ZTogIG5vIgogIHN5c3Rl
bWN0bCBsaXN0LXRpbWVycyAiJFRJTUVSX05BTUUiIC0tbm8tcGFnZXIgMj4vZGV2L251bGwgfHwg
dHJ1ZQp9CgpmdWxsX3NldHVwKCkgewogIGluc3RhbGxfcmVxdWlyZW1lbnRzIHx8IHJldHVybiAx
CiAgaW5zdGFsbF9zZWxmX2FuZF93cmFwcGVyIHx8IHJldHVybiAxCiAgdnVsdHJfbG9naW5fYW5k
X2Rpc2NvdmVyIHx8IHJldHVybiAxCiAgY3JlYXRlX29yX3ZlcmlmeV9zZWNvbmRhcnkgfHwgcmV0
dXJuIDEKICBjbG91ZGZsYXJlX3NldHVwIHx8IHJldHVybiAxCgogIGxvYWRfY29uZmlnCiAgaWYg
W1sgLW4gIiR7Q1VSUkVOVF9SRVNFUlZFRF9JUDotfSIgXV07IHRoZW4KICAgIGNsb3VkZmxhcmVf
dXBkYXRlX3JlY29yZCAiJENVUlJFTlRfUkVTRVJWRURfSVAiIHx8IHRydWUKICBmaQoKICBpZiBh
c2tfeWVzX25vICJTZXQgdXAgYXV0b21hdGljIHJlZnJlc2ggbm93IiAieSI7IHRoZW4KICAgIHNl
dHVwX3RpbWVyIHx8IHJldHVybiAxCiAgZmkKCiAgZWNobwogIGxvZyAiRnVsbCBzZXR1cCBmaW5p
c2hlZC4gTWFudWFsIHJlZnJlc2ggY29tbWFuZDogcmVmcmVzaGlwLXZ1bHRyIgogIHdhcm4gIk1h
a2Ugc3VyZSB5b3VyIFZMRVNTIGNsaWVudCB1c2VzIHRoZSBzdWJkb21haW4sIG5vdCB0aGUgcmF3
IFZ1bHRyIElQLiIKICB3YXJuICJUaGlzIGtlZXBzIHRoZSBpbnN0YW5jZSBtYWluIElQIHVudG91
Y2hlZDsgaXQgcm90YXRlcyBvbmx5IHRoZSBtYW5hZ2VkIFZ1bHRyIFJlc2VydmVkIElQLiIKfQoK
bWVudSgpIHsKICB3aGlsZSB0cnVlOyBkbwogICAgY2xlYXIgMj4vZGV2L251bGwgfHwgdHJ1ZQog
ICAgZWNobyAiJHtCT0xEfVZ1bHRyIFJlc2VydmVkIElQICsgQ2xvdWRmbGFyZSBETlMgUm90YXRv
ciR7UkVTRVR9IgogICAgZWNobyAiJHtESU19TWFpbiBJUCBzdGF5cyB1bnRvdWNoZWQuIEEgVnVs
dHIgUmVzZXJ2ZWQgSVAgcm90YXRlcyBhbmQgQ2xvdWRmbGFyZSBBIHJlY29yZCB1cGRhdGVzLiR7
UkVTRVR9IgogICAgZWNobwogICAgZWNobyAiICAxKSBGdWxsIHNldHVwIHdpemFyZCIKICAgIGVj
aG8gIiAgMikgSW5zdGFsbC91cGRhdGUgcmVxdWlyZWQgdG9vbHMiCiAgICBlY2hvICIgIDMpIFZ1
bHRyIEFQSSBrZXkgKyBkaXNjb3ZlciBpbnN0YW5jZSIKICAgIGVjaG8gIiAgNCkgQ3JlYXRlL3Zl
cmlmeSBhdHRhY2hlZCBSZXNlcnZlZCBJUCIKICAgIGVjaG8gIiAgNSkgQ2xvdWRmbGFyZSBzZXR1
cCIKICAgIGVjaG8gIiAgNikgUmVmcmVzaCBJUCBub3ciCiAgICBlY2hvICIgIDcpIFNldC9jaGFu
Z2UgYXV0b21hdGljIHJlZnJlc2ggaW50ZXJ2YWwiCiAgICBlY2hvICIgIDgpIFNob3cgc3RhdHVz
IgogICAgZWNobyAiICA5KSBEaXNhYmxlIGF1dG9tYXRpYyByZWZyZXNoIgogICAgZWNobyAiICAw
KSBFeGl0IgogICAgZWNobwogICAgbG9jYWwgY2hvaWNlCiAgICByZWFkIC1yIC1wICJDaG9vc2U6
ICIgY2hvaWNlIHx8IHRydWUKICAgIGVjaG8KICAgIGNhc2UgIiRjaG9pY2UiIGluCiAgICAgIDEp
IGZ1bGxfc2V0dXA7IHBhdXNlIDs7CiAgICAgIDIpIGluc3RhbGxfcmVxdWlyZW1lbnRzOyBpbnN0
YWxsX3NlbGZfYW5kX3dyYXBwZXI7IHBhdXNlIDs7CiAgICAgIDMpIHZ1bHRyX2xvZ2luX2FuZF9k
aXNjb3ZlcjsgcGF1c2UgOzsKICAgICAgNCkgY3JlYXRlX29yX3ZlcmlmeV9zZWNvbmRhcnk7IHBh
dXNlIDs7CiAgICAgIDUpIGNsb3VkZmxhcmVfc2V0dXA7IHBhdXNlIDs7CiAgICAgIDYpIHJlZnJl
c2hfaXA7IHBhdXNlIDs7CiAgICAgIDcpIHNldHVwX3RpbWVyOyBwYXVzZSA7OwogICAgICA4KSBz
dGF0dXM7IHBhdXNlIDs7CiAgICAgIDkpIGRpc2FibGVfdGltZXI7IHBhdXNlIDs7CiAgICAgIDAp
IGV4aXQgMCA7OwogICAgICAqKSB3YXJuICJJbnZhbGlkIGNob2ljZSI7IHBhdXNlIDs7CiAgICBl
c2FjCiAgZG9uZQp9CgpjYXNlICIkezE6LX0iIGluCiAgLS1yZWZyZXNoKQogICAgc2hpZnQgfHwg
dHJ1ZQogICAgaWYgW1sgIiR7MTotfSIgPT0gIi0tcXVpZXQiIF1dOyB0aGVuIFFVSUVUPTE7IGZp
CiAgICByZWZyZXNoX2lwCiAgICA7OwogIC0tc3RhdHVzKQogICAgc3RhdHVzCiAgICA7OwogICop
CiAgICBtZW51CiAgICA7Owplc2FjCg==
__END_VULTR__
__BEGIN_TUNNEL__
IyEvdXNyL2Jpbi9lbnYgYmFzaApzZXQgLWV1byBwaXBlZmFpbAoKU1NIX0FQUD0icmV2ZXJzZS12
bGVzcy10dW5uZWwiClNTSF9TRVJWSUNFPSIke1NTSF9BUFB9LnNlcnZpY2UiClNTSF9DT05GSUc9
Ii9ldGMvJHtTU0hfQVBQfS5jb25mIgpTU0hfUlVOPSIvdXNyL2xvY2FsL2Jpbi8ke1NTSF9BUFB9
LnNoIgpTU0hfS0VZPSIvcm9vdC8uc3NoLyR7U1NIX0FQUH1fZWQyNTUxOSIKClRDUF9BUFA9InRj
cC1yZXZlcnNlLXR1bm5lbCIKVENQX1BZPSIvdXNyL2xvY2FsL2Jpbi8ke1RDUF9BUFB9LnB5IgpU
Q1BfSVJBTl9DT05GSUc9Ii9ldGMvJHtUQ1BfQVBQfS1pcmFuLmNvbmYiClRDUF9GT1JFSUdOX0NP
TkZJRz0iL2V0Yy8ke1RDUF9BUFB9LWZvcmVpZ24uY29uZiIKVENQX0lSQU5fU0VSVklDRT0iJHtU
Q1BfQVBQfS1pcmFuLnNlcnZpY2UiClRDUF9GT1JFSUdOX1NFUlZJQ0U9IiR7VENQX0FQUH0tZm9y
ZWlnbi5zZXJ2aWNlIgoKRldEX1RBRz0iTUFTS0ZXRCIKRldEX1NZU0NUTF9GSUxFPSIvZXRjL3N5
c2N0bC5kLzk5LW1hc2stZm9yd2FyZC1mYXN0LmNvbmYiCkZXRF9OQVRfRE5BVF9DSEFJTj0iJHtG
V0RfVEFHfV9ETkFUIgpGV0RfTkFUX1NOQVRfQ0hBSU49IiR7RldEX1RBR31fU05BVCIKRldEX0ZJ
TFRFUl9DSEFJTj0iJHtGV0RfVEFHfV9GT1JXQVJEIgpGV0RfTUFOR0xFX0NIQUlOPSIke0ZXRF9U
QUd9X01TUyIKCmdyZWVuKCl7IGVjaG8gLWUgIlwwMzNbMzJtJCpcMDMzWzBtIjsgfQpyZWQoKXsg
ZWNobyAtZSAiXDAzM1szMW0kKlwwMzNbMG0iOyB9CnllbGxvdygpeyBlY2hvIC1lICJcMDMzWzMz
bSQqXDAzM1swbSI7IH0KYmx1ZSgpeyBlY2hvIC1lICJcMDMzWzM0bSQqXDAzM1swbSI7IH0KCm1l
bnVfaGVhZGVyKCkgewogIGNsZWFyIHx8IHRydWUKICBlY2hvCiAgYmx1ZSAiKy0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLSsiCiAgcHJpbnRmICJcMDMzWzM0bXwgJS00
MHMgfFwwMzNbMG1cbiIgIiQxIgogIGJsdWUgIistLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0rIgp9CgptZW51X3NlY3Rpb24oKSB7CiAgZWNobwogIHllbGxvdyAiJDEi
Cn0KCm1lbnVfb3B0aW9uKCkgewogIHByaW50ZiAiICAlMnMpICVzXG4iICIkMSIgIiQyIgp9Cgpu
ZWVkX3Jvb3QoKSB7CiAgW1sgIiR7RVVJRH0iIC1lcSAwIF1dIHx8IHsgcmVkICJSdW4gYXMgcm9v
dC4iOyBleGl0IDE7IH0KfQoKaW5zdGFsbF9wYWNrYWdlcygpIHsKICBhcHQtZ2V0IHVwZGF0ZSAt
eSA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQogIGFwdC1nZXQgaW5zdGFsbCAteSBvcGVuc3NoLWNs
aWVudCBvcGVuc3NoLXNlcnZlciBpcHRhYmxlcyBweXRob24zID4vZGV2L251bGwgMj4mMSB8fCB0
cnVlCn0KCm9wZW5fdGNwX3BvcnQoKSB7CiAgbG9jYWwgcG9ydD0iJDEiCiAgaWYgY29tbWFuZCAt
diB1ZncgPi9kZXYvbnVsbCAyPiYxOyB0aGVuCiAgICB1ZncgYWxsb3cgIiR7cG9ydH0vdGNwIiA+
L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQogIGZpCiAgaXB0YWJsZXMgLUMgSU5QVVQgLXAgdGNwIC0t
ZHBvcnQgIiRwb3J0IiAtaiBBQ0NFUFQgPi9kZXYvbnVsbCAyPiYxIHx8IFwKICAgIGlwdGFibGVz
IC1JIElOUFVUIC1wIHRjcCAtLWRwb3J0ICIkcG9ydCIgLWogQUNDRVBUID4vZGV2L251bGwgMj4m
MSB8fCB0cnVlCn0KCmRldGVjdF9zc2hfc2VydmljZSgpIHsKICBpZiBzeXN0ZW1jdGwgbGlzdC11
bml0LWZpbGVzIHwgZ3JlcCAtcSAnXnNzaFwuc2VydmljZSc7IHRoZW4gZWNobyAic3NoIgogIGVs
aWYgc3lzdGVtY3RsIGxpc3QtdW5pdC1maWxlcyB8IGdyZXAgLXEgJ15zc2hkXC5zZXJ2aWNlJzsg
dGhlbiBlY2hvICJzc2hkIgogIGVsc2UgZWNobyAic3NoIgogIGZpCn0KCnNldF9zc2hkX29wdGlv
bigpIHsKICBsb2NhbCBrZXk9IiQxIgogIGxvY2FsIHZhbHVlPSIkMiIKICBsb2NhbCBmaWxlPSIv
ZXRjL3NzaC9zc2hkX2NvbmZpZyIKCiAgaWYgZ3JlcCAtRXEgIl5bI1s6c3BhY2U6XV0qJHtrZXl9
W1s6c3BhY2U6XV0rIiAiJGZpbGUiOyB0aGVuCiAgICBzZWQgLWkgLUUgInN8XlsjWzpzcGFjZTpd
XSoke2tleX1bWzpzcGFjZTpdXS4qfCR7a2V5fSAke3ZhbHVlfXxnIiAiJGZpbGUiCiAgZWxzZQog
ICAgZWNobyAiJHtrZXl9ICR7dmFsdWV9IiA+PiAiJGZpbGUiCiAgZmkKfQoKaW5zdGFsbF90Y3Bf
cHl0aG9uKCkgewogIGNhdCA+ICIkVENQX1BZIiA8PCdQWUVPRicKIyEvdXNyL2Jpbi9lbnYgcHl0
aG9uMwppbXBvcnQgYXN5bmNpbwppbXBvcnQgYXJncGFyc2UKaW1wb3J0IHNvY2tldAppbXBvcnQg
c3lzCmltcG9ydCB0aW1lCgpCVUZGRVIgPSA2NTUzNgoKZGVmIGxvZyhtc2cpOgogICAgcHJpbnQo
ZiJbe3RpbWUuc3RyZnRpbWUoJyVZLSVtLSVkICVIOiVNOiVTJyl9XSB7bXNnfSIsIGZsdXNoPVRy
dWUpCgpkZWYgc2V0X2tlZXBhbGl2ZSh3cml0ZXIpOgogICAgc29jayA9IHdyaXRlci5nZXRfZXh0
cmFfaW5mbygic29ja2V0IikKICAgIGlmIHNvY2s6CiAgICAgICAgdHJ5OgogICAgICAgICAgICBz
b2NrLnNldHNvY2tvcHQoc29ja2V0LlNPTF9TT0NLRVQsIHNvY2tldC5TT19LRUVQQUxJVkUsIDEp
CiAgICAgICAgZXhjZXB0IEV4Y2VwdGlvbjoKICAgICAgICAgICAgcGFzcwoKYXN5bmMgZGVmIHBp
cGUocmVhZGVyLCB3cml0ZXIpOgogICAgdHJ5OgogICAgICAgIHdoaWxlIFRydWU6CiAgICAgICAg
ICAgIGRhdGEgPSBhd2FpdCByZWFkZXIucmVhZChCVUZGRVIpCiAgICAgICAgICAgIGlmIG5vdCBk
YXRhOgogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgd3JpdGVyLndyaXRlKGRhdGEp
CiAgICAgICAgICAgIGF3YWl0IHdyaXRlci5kcmFpbigpCiAgICBleGNlcHQgRXhjZXB0aW9uOgog
ICAgICAgIHBhc3MKICAgIGZpbmFsbHk6CiAgICAgICAgdHJ5OgogICAgICAgICAgICB3cml0ZXIu
Y2xvc2UoKQogICAgICAgICAgICBhd2FpdCB3cml0ZXIud2FpdF9jbG9zZWQoKQogICAgICAgIGV4
Y2VwdCBFeGNlcHRpb246CiAgICAgICAgICAgIHBhc3MKCmFzeW5jIGRlZiBicmlkZ2UoYV9yZWFk
ZXIsIGFfd3JpdGVyLCBiX3JlYWRlciwgYl93cml0ZXIpOgogICAgc2V0X2tlZXBhbGl2ZShhX3dy
aXRlcikKICAgIHNldF9rZWVwYWxpdmUoYl93cml0ZXIpCgogICAgdDEgPSBhc3luY2lvLmNyZWF0
ZV90YXNrKHBpcGUoYV9yZWFkZXIsIGJfd3JpdGVyKSkKICAgIHQyID0gYXN5bmNpby5jcmVhdGVf
dGFzayhwaXBlKGJfcmVhZGVyLCBhX3dyaXRlcikpCgogICAgZG9uZSwgcGVuZGluZyA9IGF3YWl0
IGFzeW5jaW8ud2FpdCgKICAgICAgICBbdDEsIHQyXSwKICAgICAgICByZXR1cm5fd2hlbj1hc3lu
Y2lvLkZJUlNUX0NPTVBMRVRFRAogICAgKQoKICAgIGZvciB0YXNrIGluIHBlbmRpbmc6CiAgICAg
ICAgdGFzay5jYW5jZWwoKQoKICAgIGZvciB3IGluIChhX3dyaXRlciwgYl93cml0ZXIpOgogICAg
ICAgIHRyeToKICAgICAgICAgICAgdy5jbG9zZSgpCiAgICAgICAgICAgIGF3YWl0IHcud2FpdF9j
bG9zZWQoKQogICAgICAgIGV4Y2VwdCBFeGNlcHRpb246CiAgICAgICAgICAgIHBhc3MKCmNsYXNz
IFJldmVyc2VTZXJ2ZXI6CiAgICBkZWYgX19pbml0X18oc2VsZiwgcHVibGljX2hvc3QsIHB1Ymxp
Y19wb3J0LCBjb250cm9sX2hvc3QsIGNvbnRyb2xfcG9ydCk6CiAgICAgICAgc2VsZi5wdWJsaWNf
aG9zdCA9IHB1YmxpY19ob3N0CiAgICAgICAgc2VsZi5wdWJsaWNfcG9ydCA9IHB1YmxpY19wb3J0
CiAgICAgICAgc2VsZi5jb250cm9sX2hvc3QgPSBjb250cm9sX2hvc3QKICAgICAgICBzZWxmLmNv
bnRyb2xfcG9ydCA9IGNvbnRyb2xfcG9ydAogICAgICAgIHNlbGYuaWRsZSA9IGFzeW5jaW8uUXVl
dWUoKQoKICAgIGFzeW5jIGRlZiBoYW5kbGVfY29udHJvbChzZWxmLCByZWFkZXIsIHdyaXRlcik6
CiAgICAgICAgcGVlciA9IHdyaXRlci5nZXRfZXh0cmFfaW5mbygicGVlcm5hbWUiKQogICAgICAg
IHNldF9rZWVwYWxpdmUod3JpdGVyKQogICAgICAgIGxvZyhmImZvcmVpZ24gY29ubmVjdGVkIHRv
IGNvbnRyb2w6IHtwZWVyfSIpCiAgICAgICAgYXdhaXQgc2VsZi5pZGxlLnB1dCgocmVhZGVyLCB3
cml0ZXIpKQoKICAgIGFzeW5jIGRlZiBnZXRfY29udHJvbChzZWxmKToKICAgICAgICB3aGlsZSBU
cnVlOgogICAgICAgICAgICByZWFkZXIsIHdyaXRlciA9IGF3YWl0IHNlbGYuaWRsZS5nZXQoKQog
ICAgICAgICAgICBpZiB3cml0ZXIuaXNfY2xvc2luZygpOgogICAgICAgICAgICAgICAgY29udGlu
dWUKICAgICAgICAgICAgdHJ5OgogICAgICAgICAgICAgICAgd3JpdGVyLndyaXRlKGIiU1RBUlRc
biIpCiAgICAgICAgICAgICAgICBhd2FpdCB3cml0ZXIuZHJhaW4oKQogICAgICAgICAgICAgICAg
cmV0dXJuIHJlYWRlciwgd3JpdGVyCiAgICAgICAgICAgIGV4Y2VwdCBFeGNlcHRpb246CiAgICAg
ICAgICAgICAgICB0cnk6CiAgICAgICAgICAgICAgICAgICAgd3JpdGVyLmNsb3NlKCkKICAgICAg
ICAgICAgICAgICAgICBhd2FpdCB3cml0ZXIud2FpdF9jbG9zZWQoKQogICAgICAgICAgICAgICAg
ZXhjZXB0IEV4Y2VwdGlvbjoKICAgICAgICAgICAgICAgICAgICBwYXNzCgogICAgYXN5bmMgZGVm
IGhhbmRsZV9wdWJsaWMoc2VsZiwgY2xpZW50X3JlYWRlciwgY2xpZW50X3dyaXRlcik6CiAgICAg
ICAgcGVlciA9IGNsaWVudF93cml0ZXIuZ2V0X2V4dHJhX2luZm8oInBlZXJuYW1lIikKICAgICAg
ICBsb2coZiJjbGllbnQgY29ubmVjdGVkOiB7cGVlcn0iKQoKICAgICAgICB0cnk6CiAgICAgICAg
ICAgIGNvbnRyb2xfcmVhZGVyLCBjb250cm9sX3dyaXRlciA9IGF3YWl0IGFzeW5jaW8ud2FpdF9m
b3Ioc2VsZi5nZXRfY29udHJvbCgpLCB0aW1lb3V0PTEwKQogICAgICAgIGV4Y2VwdCBhc3luY2lv
LlRpbWVvdXRFcnJvcjoKICAgICAgICAgICAgbG9nKCJubyBmb3JlaWduIHJldmVyc2UgY29ubmVj
dGlvbiBhdmFpbGFibGU7IGNsb3NpbmcgY2xpZW50IikKICAgICAgICAgICAgdHJ5OgogICAgICAg
ICAgICAgICAgY2xpZW50X3dyaXRlci5jbG9zZSgpCiAgICAgICAgICAgICAgICBhd2FpdCBjbGll
bnRfd3JpdGVyLndhaXRfY2xvc2VkKCkKICAgICAgICAgICAgZXhjZXB0IEV4Y2VwdGlvbjoKICAg
ICAgICAgICAgICAgIHBhc3MKICAgICAgICAgICAgcmV0dXJuCgogICAgICAgIGF3YWl0IGJyaWRn
ZShjbGllbnRfcmVhZGVyLCBjbGllbnRfd3JpdGVyLCBjb250cm9sX3JlYWRlciwgY29udHJvbF93
cml0ZXIpCiAgICAgICAgbG9nKGYiY2xpZW50IGNsb3NlZDoge3BlZXJ9IikKCiAgICBhc3luYyBk
ZWYgcnVuKHNlbGYpOgogICAgICAgIGNvbnRyb2xfc3J2ID0gYXdhaXQgYXN5bmNpby5zdGFydF9z
ZXJ2ZXIoCiAgICAgICAgICAgIHNlbGYuaGFuZGxlX2NvbnRyb2wsCiAgICAgICAgICAgIHNlbGYu
Y29udHJvbF9ob3N0LAogICAgICAgICAgICBzZWxmLmNvbnRyb2xfcG9ydCwKICAgICAgICAgICAg
YmFja2xvZz00MDk2LAogICAgICAgICAgICBsaW1pdD0xMDI0ICogMTAyNAogICAgICAgICkKCiAg
ICAgICAgcHVibGljX3NydiA9IGF3YWl0IGFzeW5jaW8uc3RhcnRfc2VydmVyKAogICAgICAgICAg
ICBzZWxmLmhhbmRsZV9wdWJsaWMsCiAgICAgICAgICAgIHNlbGYucHVibGljX2hvc3QsCiAgICAg
ICAgICAgIHNlbGYucHVibGljX3BvcnQsCiAgICAgICAgICAgIGJhY2tsb2c9NDA5NiwKICAgICAg
ICAgICAgbGltaXQ9MTAyNCAqIDEwMjQKICAgICAgICApCgogICAgICAgIGxvZyhmIklSQU4gcHVi
bGljIGxpc3RlbmVyOiB7c2VsZi5wdWJsaWNfaG9zdH06e3NlbGYucHVibGljX3BvcnR9IikKICAg
ICAgICBsb2coZiJJUkFOIHJldmVyc2UgY29udHJvbDogIHtzZWxmLmNvbnRyb2xfaG9zdH06e3Nl
bGYuY29udHJvbF9wb3J0fSIpCiAgICAgICAgbG9nKCJXYWl0aW5nIGZvciBmb3JlaWduIHNlcnZl
ciByZXZlcnNlIGNvbm5lY3Rpb25zLi4uIikKCiAgICAgICAgYXN5bmMgd2l0aCBjb250cm9sX3Ny
diwgcHVibGljX3NydjoKICAgICAgICAgICAgYXdhaXQgYXN5bmNpby5nYXRoZXIoCiAgICAgICAg
ICAgICAgICBjb250cm9sX3Nydi5zZXJ2ZV9mb3JldmVyKCksCiAgICAgICAgICAgICAgICBwdWJs
aWNfc3J2LnNlcnZlX2ZvcmV2ZXIoKQogICAgICAgICAgICApCgpjbGFzcyBSZXZlcnNlQ2xpZW50
OgogICAgZGVmIF9faW5pdF9fKHNlbGYsIGlyYW5faXAsIGNvbnRyb2xfcG9ydCwgdGFyZ2V0X2hv
c3QsIHRhcmdldF9wb3J0LCB3b3JrZXJzKToKICAgICAgICBzZWxmLmlyYW5faXAgPSBpcmFuX2lw
CiAgICAgICAgc2VsZi5jb250cm9sX3BvcnQgPSBjb250cm9sX3BvcnQKICAgICAgICBzZWxmLnRh
cmdldF9ob3N0ID0gdGFyZ2V0X2hvc3QKICAgICAgICBzZWxmLnRhcmdldF9wb3J0ID0gdGFyZ2V0
X3BvcnQKICAgICAgICBzZWxmLndvcmtlcnMgPSB3b3JrZXJzCgogICAgYXN5bmMgZGVmIHdvcmtl
cihzZWxmLCB3aWQpOgogICAgICAgIHdoaWxlIFRydWU6CiAgICAgICAgICAgIHRyeToKICAgICAg
ICAgICAgICAgIGxvZyhmIndvcmtlciB7d2lkfTogY29ubmVjdGluZyB0byBJcmFuIGNvbnRyb2wg
e3NlbGYuaXJhbl9pcH06e3NlbGYuY29udHJvbF9wb3J0fSIpCiAgICAgICAgICAgICAgICBjdHJs
X3JlYWRlciwgY3RybF93cml0ZXIgPSBhd2FpdCBhc3luY2lvLm9wZW5fY29ubmVjdGlvbigKICAg
ICAgICAgICAgICAgICAgICBzZWxmLmlyYW5faXAsCiAgICAgICAgICAgICAgICAgICAgc2VsZi5j
b250cm9sX3BvcnQsCiAgICAgICAgICAgICAgICAgICAgbGltaXQ9MTAyNCAqIDEwMjQKICAgICAg
ICAgICAgICAgICkKICAgICAgICAgICAgICAgIHNldF9rZWVwYWxpdmUoY3RybF93cml0ZXIpCgog
ICAgICAgICAgICAgICAgbGluZSA9IGF3YWl0IGN0cmxfcmVhZGVyLnJlYWRsaW5lKCkKICAgICAg
ICAgICAgICAgIGlmIGxpbmUuc3RyaXAoKSAhPSBiIlNUQVJUIjoKICAgICAgICAgICAgICAgICAg
ICByYWlzZSBSdW50aW1lRXJyb3IoImJhZCBjb250cm9sIGNvbW1hbmQiKQoKICAgICAgICAgICAg
ICAgIGxvZyhmIndvcmtlciB7d2lkfTogU1RBUlQgcmVjZWl2ZWQsIGNvbm5lY3RpbmcgdG8gbG9j
YWwgdGFyZ2V0IHtzZWxmLnRhcmdldF9ob3N0fTp7c2VsZi50YXJnZXRfcG9ydH0iKQogICAgICAg
ICAgICAgICAgdGFyZ2V0X3JlYWRlciwgdGFyZ2V0X3dyaXRlciA9IGF3YWl0IGFzeW5jaW8ub3Bl
bl9jb25uZWN0aW9uKAogICAgICAgICAgICAgICAgICAgIHNlbGYudGFyZ2V0X2hvc3QsCiAgICAg
ICAgICAgICAgICAgICAgc2VsZi50YXJnZXRfcG9ydCwKICAgICAgICAgICAgICAgICAgICBsaW1p
dD0xMDI0ICogMTAyNAogICAgICAgICAgICAgICAgKQogICAgICAgICAgICAgICAgc2V0X2tlZXBh
bGl2ZSh0YXJnZXRfd3JpdGVyKQoKICAgICAgICAgICAgICAgIGF3YWl0IGJyaWRnZShjdHJsX3Jl
YWRlciwgY3RybF93cml0ZXIsIHRhcmdldF9yZWFkZXIsIHRhcmdldF93cml0ZXIpCiAgICAgICAg
ICAgICAgICBsb2coZiJ3b3JrZXIge3dpZH06IHNlc3Npb24gY2xvc2VkIikKCiAgICAgICAgICAg
IGV4Y2VwdCBFeGNlcHRpb24gYXMgZToKICAgICAgICAgICAgICAgIGxvZyhmIndvcmtlciB7d2lk
fToge2V9OyByZWNvbm5lY3Rpbmcgc29vbiIpCiAgICAgICAgICAgICAgICBhd2FpdCBhc3luY2lv
LnNsZWVwKDEpCgogICAgYXN5bmMgZGVmIHJ1bihzZWxmKToKICAgICAgICBsb2coZiJGT1JFSUdO
IHRhcmdldDoge3NlbGYudGFyZ2V0X2hvc3R9OntzZWxmLnRhcmdldF9wb3J0fSIpCiAgICAgICAg
bG9nKGYiQ29ubmVjdGluZyByZXZlcnNlIHBvb2wgdG8gSXJhbjoge3NlbGYuaXJhbl9pcH06e3Nl
bGYuY29udHJvbF9wb3J0fSIpCiAgICAgICAgbG9nKGYiV29ya2Vyczoge3NlbGYud29ya2Vyc30i
KQogICAgICAgIHRhc2tzID0gW2FzeW5jaW8uY3JlYXRlX3Rhc2soc2VsZi53b3JrZXIoaSArIDEp
KSBmb3IgaSBpbiByYW5nZShzZWxmLndvcmtlcnMpXQogICAgICAgIGF3YWl0IGFzeW5jaW8uZ2F0
aGVyKCp0YXNrcykKCmFzeW5jIGRlZiBtYWluKCk6CiAgICBwID0gYXJncGFyc2UuQXJndW1lbnRQ
YXJzZXIoKQogICAgc3ViID0gcC5hZGRfc3VicGFyc2VycyhkZXN0PSJtb2RlIiwgcmVxdWlyZWQ9
VHJ1ZSkKCiAgICBzID0gc3ViLmFkZF9wYXJzZXIoInNlcnZlciIpCiAgICBzLmFkZF9hcmd1bWVu
dCgiLS1wdWJsaWMtaG9zdCIsIGRlZmF1bHQ9IjAuMC4wLjAiKQogICAgcy5hZGRfYXJndW1lbnQo
Ii0tcHVibGljLXBvcnQiLCB0eXBlPWludCwgcmVxdWlyZWQ9VHJ1ZSkKICAgIHMuYWRkX2FyZ3Vt
ZW50KCItLWNvbnRyb2wtaG9zdCIsIGRlZmF1bHQ9IjAuMC4wLjAiKQogICAgcy5hZGRfYXJndW1l
bnQoIi0tY29udHJvbC1wb3J0IiwgdHlwZT1pbnQsIHJlcXVpcmVkPVRydWUpCgogICAgYyA9IHN1
Yi5hZGRfcGFyc2VyKCJjbGllbnQiKQogICAgYy5hZGRfYXJndW1lbnQoIi0taXJhbi1pcCIsIHJl
cXVpcmVkPVRydWUpCiAgICBjLmFkZF9hcmd1bWVudCgiLS1jb250cm9sLXBvcnQiLCB0eXBlPWlu
dCwgcmVxdWlyZWQ9VHJ1ZSkKICAgIGMuYWRkX2FyZ3VtZW50KCItLXRhcmdldC1ob3N0IiwgZGVm
YXVsdD0iMTI3LjAuMC4xIikKICAgIGMuYWRkX2FyZ3VtZW50KCItLXRhcmdldC1wb3J0IiwgdHlw
ZT1pbnQsIHJlcXVpcmVkPVRydWUpCiAgICBjLmFkZF9hcmd1bWVudCgiLS13b3JrZXJzIiwgdHlw
ZT1pbnQsIGRlZmF1bHQ9MTI4KQoKICAgIGFyZ3MgPSBwLnBhcnNlX2FyZ3MoKQoKICAgIGlmIGFy
Z3MubW9kZSA9PSAic2VydmVyIjoKICAgICAgICBhd2FpdCBSZXZlcnNlU2VydmVyKAogICAgICAg
ICAgICBhcmdzLnB1YmxpY19ob3N0LAogICAgICAgICAgICBhcmdzLnB1YmxpY19wb3J0LAogICAg
ICAgICAgICBhcmdzLmNvbnRyb2xfaG9zdCwKICAgICAgICAgICAgYXJncy5jb250cm9sX3BvcnQK
ICAgICAgICApLnJ1bigpCiAgICBlbHNlOgogICAgICAgIGF3YWl0IFJldmVyc2VDbGllbnQoCiAg
ICAgICAgICAgIGFyZ3MuaXJhbl9pcCwKICAgICAgICAgICAgYXJncy5jb250cm9sX3BvcnQsCiAg
ICAgICAgICAgIGFyZ3MudGFyZ2V0X2hvc3QsCiAgICAgICAgICAgIGFyZ3MudGFyZ2V0X3BvcnQs
CiAgICAgICAgICAgIGFyZ3Mud29ya2VycwogICAgICAgICkucnVuKCkKCmlmIF9fbmFtZV9fID09
ICJfX21haW5fXyI6CiAgICB0cnk6CiAgICAgICAgYXN5bmNpby5ydW4obWFpbigpKQogICAgZXhj
ZXB0IEtleWJvYXJkSW50ZXJydXB0OgogICAgICAgIHN5cy5leGl0KDApClBZRU9GCgogIGNobW9k
ICt4ICIkVENQX1BZIgp9CgpzZXR1cF9pcmFuX3NzaCgpIHsKICBibHVlICI9PT0gU1NIIFJldmVy
c2UgVHVubmVsOiBJcmFuIHNldHVwID09PSIKICBpbnN0YWxsX3BhY2thZ2VzCgogIHJlYWQgLXJw
ICJJcmFuIHB1YmxpYyBsaXN0ZW4gcG9ydCBmb3IgY2xpZW50cyBbOTA5MF06ICIgSVJBTl9QVUJM
SUNfUE9SVAogIElSQU5fUFVCTElDX1BPUlQ9IiR7SVJBTl9QVUJMSUNfUE9SVDotOTA5MH0iCgog
IGVjaG8KICB5ZWxsb3cgIlBhc3RlIHRoZSBGT1JFSUdOIHNlcnZlciBwdWJsaWMga2V5IGhlcmUu
IgogIHllbGxvdyAiTGVhdmUgZW1wdHkgaWYgeW91IHdhbnQgdG8gYWRkIGl0IGxhdGVyLiIKICBy
ZWFkIC1ycCAiRm9yZWlnbiBwdWJsaWMga2V5OiAiIEZPUkVJR05fUFVCS0VZCgogIG1rZGlyIC1w
IC9yb290Ly5zc2gKICBjaG1vZCA3MDAgL3Jvb3QvLnNzaAogIHRvdWNoIC9yb290Ly5zc2gvYXV0
aG9yaXplZF9rZXlzCiAgY2htb2QgNjAwIC9yb290Ly5zc2gvYXV0aG9yaXplZF9rZXlzCgogIGlm
IFtbIC1uICIke0ZPUkVJR05fUFVCS0VZfSIgXV07IHRoZW4KICAgIGdyZXAgLXF4RiAiJHtGT1JF
SUdOX1BVQktFWX0iIC9yb290Ly5zc2gvYXV0aG9yaXplZF9rZXlzIHx8IGVjaG8gIiR7Rk9SRUlH
Tl9QVUJLRVl9IiA+PiAvcm9vdC8uc3NoL2F1dGhvcml6ZWRfa2V5cwogICAgZ3JlZW4gIktleSBh
ZGRlZC4iCiAgZmkKCiAgY3AgL2V0Yy9zc2gvc3NoZF9jb25maWcgIi9ldGMvc3NoL3NzaGRfY29u
ZmlnLmJhay4ke1NTSF9BUFB9LiQoZGF0ZSArJUYtJUglTSVTKSIKCiAgc2V0X3NzaGRfb3B0aW9u
ICJQdWJrZXlBdXRoZW50aWNhdGlvbiIgInllcyIKICBzZXRfc3NoZF9vcHRpb24gIkFsbG93VGNw
Rm9yd2FyZGluZyIgInllcyIKICBzZXRfc3NoZF9vcHRpb24gIkdhdGV3YXlQb3J0cyIgImNsaWVu
dHNwZWNpZmllZCIKCiAgcmVhZCAtcnAgIkFsbG93IHJvb3QgU1NIIGxvZ2luPyBOZWVkZWQgaWYg
Zm9yZWlnbiBjb25uZWN0cyBhcyByb290LiBbeS9OXTogIiBBTExPV19ST09UCiAgaWYgW1sgIiR7
QUxMT1dfUk9PVCwsfSIgPT0gInkiIHx8ICIke0FMTE9XX1JPT1QsLH0iID09ICJ5ZXMiIF1dOyB0
aGVuCiAgICBzZXRfc3NoZF9vcHRpb24gIlBlcm1pdFJvb3RMb2dpbiIgInllcyIKICBmaQoKICBT
U0hfU0VSVklDRV9SRUFMPSIkKGRldGVjdF9zc2hfc2VydmljZSkiCiAgc3lzdGVtY3RsIHJlc3Rh
cnQgIiRTU0hfU0VSVklDRV9SRUFMIiB8fCBzeXN0ZW1jdGwgcmVzdGFydCBzc2hkIHx8IHN5c3Rl
bWN0bCByZXN0YXJ0IHNzaAoKICBvcGVuX3RjcF9wb3J0ICIkSVJBTl9QVUJMSUNfUE9SVCIKICBn
cmVlbiAiSXJhbiBTU0ggcmV2ZXJzZSBzaWRlIHJlYWR5LiIKfQoKc2V0dXBfZm9yZWlnbl9zc2go
KSB7CiAgYmx1ZSAiPT09IFNTSCBSZXZlcnNlIFR1bm5lbDogRm9yZWlnbiBzZXR1cCA9PT0iCiAg
aW5zdGFsbF9wYWNrYWdlcwoKICByZWFkIC1ycCAiSXJhbiBJUDogIiBJUkFOX0lQCiAgcmVhZCAt
cnAgIklyYW4gU1NIIHVzZXIgW3Jvb3RdOiAiIElSQU5fU1NIX1VTRVIKICBJUkFOX1NTSF9VU0VS
PSIke0lSQU5fU1NIX1VTRVI6LXJvb3R9IgoKICByZWFkIC1ycCAiSXJhbiBTU0ggcG9ydCBbODQ0
M106ICIgSVJBTl9TU0hfUE9SVAogIElSQU5fU1NIX1BPUlQ9IiR7SVJBTl9TU0hfUE9SVDotODQ0
M30iCgogIHJlYWQgLXJwICJJcmFuIHB1YmxpYyBwb3J0IGNsaWVudHMgY29ubmVjdCB0byBbOTA5
MF06ICIgSVJBTl9QVUJMSUNfUE9SVAogIElSQU5fUFVCTElDX1BPUlQ9IiR7SVJBTl9QVUJMSUNf
UE9SVDotOTA5MH0iCgogIHJlYWQgLXJwICJGb3JlaWduIFZMRVNTIGluYm91bmQgaG9zdCBbMTI3
LjAuMC4xXTogIiBGT1JFSUdOX1ZMRVNTX0hPU1QKICBGT1JFSUdOX1ZMRVNTX0hPU1Q9IiR7Rk9S
RUlHTl9WTEVTU19IT1NUOi0xMjcuMC4wLjF9IgoKICByZWFkIC1ycCAiRm9yZWlnbiBWTEVTUyBp
bmJvdW5kIHBvcnQgWzkwOTBdOiAiIEZPUkVJR05fVkxFU1NfUE9SVAogIEZPUkVJR05fVkxFU1Nf
UE9SVD0iJHtGT1JFSUdOX1ZMRVNTX1BPUlQ6LTkwOTB9IgoKICByZWFkIC1ycCAiQmluZCBvbiBJ
cmFuIHB1YmxpYyBJUCBbMC4wLjAuMF06ICIgSVJBTl9CSU5ECiAgSVJBTl9CSU5EPSIke0lSQU5f
QklORDotMC4wLjAuMH0iCgogIG1rZGlyIC1wIC9yb290Ly5zc2gKICBjaG1vZCA3MDAgL3Jvb3Qv
LnNzaAoKICBpZiBbWyAhIC1mICIkU1NIX0tFWSIgXV07IHRoZW4KICAgIHNzaC1rZXlnZW4gLXQg
ZWQyNTUxOSAtZiAiJFNTSF9LRVkiIC1OICIiIC1DICIke1NTSF9BUFB9QCQoaG9zdG5hbWUpIiA+
L2Rldi9udWxsCiAgZmkKCiAgZWNobwogIHllbGxvdyAiQ09QWSBUSElTIFBVQkxJQyBLRVkgYW5k
IGFkZCBpdCBvbiB0aGUgSVJBTiBzZXJ2ZXIgdXNpbmcgb3B0aW9uIDE6IgogIGNhdCAiJHtTU0hf
S0VZfS5wdWIiCiAgZWNobwoKICByZWFkIC1ycCAiRGlkIHlvdSBhbHJlYWR5IGFkZCB0aGlzIGtl
eSBvbiBJcmFuPyBbeS9OXTogIiBLRVlfQURERUQKCiAgY2F0ID4gIiRTU0hfQ09ORklHIiA8PENP
TkYKSVJBTl9JUD0iJHtJUkFOX0lQfSIKSVJBTl9TU0hfVVNFUj0iJHtJUkFOX1NTSF9VU0VSfSIK
SVJBTl9TU0hfUE9SVD0iJHtJUkFOX1NTSF9QT1JUfSIKSVJBTl9CSU5EPSIke0lSQU5fQklORH0i
CklSQU5fUFVCTElDX1BPUlQ9IiR7SVJBTl9QVUJMSUNfUE9SVH0iCkZPUkVJR05fVkxFU1NfSE9T
VD0iJHtGT1JFSUdOX1ZMRVNTX0hPU1R9IgpGT1JFSUdOX1ZMRVNTX1BPUlQ9IiR7Rk9SRUlHTl9W
TEVTU19QT1JUfSIKS0VZX0ZJTEU9IiR7U1NIX0tFWX0iCkNPTkYKCiAgY2F0ID4gIiRTU0hfUlVO
IiA8PCdTQ1JJUFQnCiMhL3Vzci9iaW4vZW52IGJhc2gKc2V0IC1ldW8gcGlwZWZhaWwKc291cmNl
IC9ldGMvcmV2ZXJzZS12bGVzcy10dW5uZWwuY29uZgoKd2hpbGUgdHJ1ZTsgZG8KICBlY2hvICJb
K10gU1NIIHJldmVyc2UgdHVubmVsIHN0YXJ0aW5nOiIKICBlY2hvICIgICAgJHtJUkFOX0lQfTok
e0lSQU5fUFVCTElDX1BPUlR9IC0+ICR7Rk9SRUlHTl9WTEVTU19IT1NUfToke0ZPUkVJR05fVkxF
U1NfUE9SVH0iCiAgc3NoIFwKICAgIC1OIFwKICAgIC1UIFwKICAgIC1pICIkS0VZX0ZJTEUiIFwK
ICAgIC1vIEV4aXRPbkZvcndhcmRGYWlsdXJlPXllcyBcCiAgICAtbyBTZXJ2ZXJBbGl2ZUludGVy
dmFsPTE1IFwKICAgIC1vIFNlcnZlckFsaXZlQ291bnRNYXg9MyBcCiAgICAtbyBUQ1BLZWVwQWxp
dmU9eWVzIFwKICAgIC1vIFN0cmljdEhvc3RLZXlDaGVja2luZz1hY2NlcHQtbmV3IFwKICAgIC1w
ICIkSVJBTl9TU0hfUE9SVCIgXAogICAgLVIgIiR7SVJBTl9CSU5EfToke0lSQU5fUFVCTElDX1BP
UlR9OiR7Rk9SRUlHTl9WTEVTU19IT1NUfToke0ZPUkVJR05fVkxFU1NfUE9SVH0iIFwKICAgICIk
e0lSQU5fU1NIX1VTRVJ9QCR7SVJBTl9JUH0iCgogIGVjaG8gIlshXSBTU0ggdHVubmVsIGRpZWQu
IFJlc3RhcnRpbmcgaW4gMyBzZWNvbmRzLi4uIgogIHNsZWVwIDMKZG9uZQpTQ1JJUFQKCiAgY2ht
b2QgK3ggIiRTU0hfUlVOIgoKICBjYXQgPiAiL2V0Yy9zeXN0ZW1kL3N5c3RlbS8ke1NTSF9TRVJW
SUNFfSIgPDxTRVJWSUNFCltVbml0XQpEZXNjcmlwdGlvbj1SZXZlcnNlIFNTSCBUdW5uZWwgZm9y
IFZMRVNTCkFmdGVyPW5ldHdvcmstb25saW5lLnRhcmdldApXYW50cz1uZXR3b3JrLW9ubGluZS50
YXJnZXQKCltTZXJ2aWNlXQpUeXBlPXNpbXBsZQpFeGVjU3RhcnQ9JHtTU0hfUlVOfQpSZXN0YXJ0
PWFsd2F5cwpSZXN0YXJ0U2VjPTMKTGltaXROT0ZJTEU9MTA0ODU3NgoKW0luc3RhbGxdCldhbnRl
ZEJ5PW11bHRpLXVzZXIudGFyZ2V0ClNFUlZJQ0UKCiAgc3lzdGVtY3RsIGRhZW1vbi1yZWxvYWQK
ICBzeXN0ZW1jdGwgZW5hYmxlIC0tbm93ICIkU1NIX1NFUlZJQ0UiCgogIGdyZWVuICJTU0ggcmV2
ZXJzZSB0dW5uZWwgZm9yZWlnbiBzaWRlIGluc3RhbGxlZC4iCiAgc3lzdGVtY3RsIC0tbm8tcGFn
ZXIgLS1mdWxsIHN0YXR1cyAiJFNTSF9TRVJWSUNFIiB8fCB0cnVlCn0KCnNzaF9yZXZlcnNlX3R1
bm5lbCgpIHsKICBtZW51X2hlYWRlciAiU1NIIFR1bm5lbCIKICBtZW51X3NlY3Rpb24gIlNldHVw
IgogIG1lbnVfb3B0aW9uICIxIiAiU2V0dXAgSVJBTiBzZXJ2ZXIiCiAgbWVudV9vcHRpb24gIjIi
ICJTZXR1cCBGT1JFSUdOIHNlcnZlciIKICBlY2hvCiAgbWVudV9vcHRpb24gIjAiICJCYWNrIgog
IGVjaG8KICByZWFkIC1ycCAiQ2hvb3NlOiAiIHNjaG9pY2UKCiAgY2FzZSAiJHNjaG9pY2UiIGlu
CiAgICAxKSBzZXR1cF9pcmFuX3NzaCA7OwogICAgMikgc2V0dXBfZm9yZWlnbl9zc2ggOzsKICAg
IDApIG1lbnUgOzsKICAgICopIHJlZCAiSW52YWxpZCBvcHRpb24uIiA7OwogIGVzYWMKfQoKdGNw
X3JldmVyc2VfdHVubmVsKCkgewogIG1lbnVfaGVhZGVyICJUQ1AgUmV2ZXJzZSBUdW5uZWwiCiAg
bWVudV9zZWN0aW9uICJTZXR1cCIKICBtZW51X29wdGlvbiAiMSIgIlNldHVwIElSQU4gc2lkZSIK
ICBtZW51X29wdGlvbiAiMiIgIlNldHVwIEZPUkVJR04gc2lkZSIKICBtZW51X3NlY3Rpb24gIk1h
bmFnZSIKICBtZW51X29wdGlvbiAiMyIgIlJlc3RhcnQgVENQIHR1bm5lbCIKICBtZW51X29wdGlv
biAiNCIgIlNob3cgVENQIHN0YXR1cyIKICBlY2hvCiAgbWVudV9vcHRpb24gIjAiICJCYWNrIgog
IGVjaG8KICByZWFkIC1ycCAiQ2hvb3NlOiAiIHRjaG9pY2UKCiAgY2FzZSAiJHRjaG9pY2UiIGlu
CiAgICAxKSBzZXR1cF90Y3BfaXJhbiA7OwogICAgMikgc2V0dXBfdGNwX2ZvcmVpZ24gOzsKICAg
IDMpIHJlc3RhcnRfdGNwIDs7CiAgICA0KSBzdGF0dXNfdGNwIDs7CiAgICAwKSBtZW51IDs7CiAg
ICAqKSByZWQgIkludmFsaWQgb3B0aW9uLiIgOzsKICBlc2FjCn0KCnNldHVwX3RjcF9pcmFuKCkg
ewogIGJsdWUgIj09PSBUQ1AgUmV2ZXJzZSBUdW5uZWw6IElyYW4gc2lkZSA9PT0iCiAgaW5zdGFs
bF9wYWNrYWdlcwogIGluc3RhbGxfdGNwX3B5dGhvbgoKICByZWFkIC1ycCAiSXJhbiBwdWJsaWMg
cG9ydCBjbGllbnRzIGNvbm5lY3QgdG8gWzkwOTBdOiAiIFBVQkxJQ19QT1JUCiAgUFVCTElDX1BP
UlQ9IiR7UFVCTElDX1BPUlQ6LTkwOTB9IgoKICByZWFkIC1ycCAiSXJhbiByZXZlcnNlIGNvbnRy
b2wgcG9ydCBmb3IgZm9yZWlnbiB0byBjb25uZWN0IFszOTAwMF06ICIgQ09OVFJPTF9QT1JUCiAg
Q09OVFJPTF9QT1JUPSIke0NPTlRST0xfUE9SVDotMzkwMDB9IgoKICByZWFkIC1ycCAiUHVibGlj
IGJpbmQgSVAgWzAuMC4wLjBdOiAiIFBVQkxJQ19IT1NUCiAgUFVCTElDX0hPU1Q9IiR7UFVCTElD
X0hPU1Q6LTAuMC4wLjB9IgoKICByZWFkIC1ycCAiQ29udHJvbCBiaW5kIElQIFswLjAuMC4wXTog
IiBDT05UUk9MX0hPU1QKICBDT05UUk9MX0hPU1Q9IiR7Q09OVFJPTF9IT1NUOi0wLjAuMC4wfSIK
CiAgY2F0ID4gIiRUQ1BfSVJBTl9DT05GSUciIDw8Q09ORgpQVUJMSUNfSE9TVD0iJHtQVUJMSUNf
SE9TVH0iClBVQkxJQ19QT1JUPSIke1BVQkxJQ19QT1JUfSIKQ09OVFJPTF9IT1NUPSIke0NPTlRS
T0xfSE9TVH0iCkNPTlRST0xfUE9SVD0iJHtDT05UUk9MX1BPUlR9IgpDT05GCgogIGNhdCA+ICIv
ZXRjL3N5c3RlbWQvc3lzdGVtLyR7VENQX0lSQU5fU0VSVklDRX0iIDw8U0VSVklDRQpbVW5pdF0K
RGVzY3JpcHRpb249VENQIFJldmVyc2UgVHVubmVsIElyYW4gU2VydmVyCkFmdGVyPW5ldHdvcmst
b25saW5lLnRhcmdldApXYW50cz1uZXR3b3JrLW9ubGluZS50YXJnZXQKCltTZXJ2aWNlXQpUeXBl
PXNpbXBsZQpFbnZpcm9ubWVudEZpbGU9JHtUQ1BfSVJBTl9DT05GSUd9CkV4ZWNTdGFydD0ke1RD
UF9QWX0gc2VydmVyIC0tcHVibGljLWhvc3QgXCR7UFVCTElDX0hPU1R9IC0tcHVibGljLXBvcnQg
XCR7UFVCTElDX1BPUlR9IC0tY29udHJvbC1ob3N0IFwke0NPTlRST0xfSE9TVH0gLS1jb250cm9s
LXBvcnQgXCR7Q09OVFJPTF9QT1JUfQpSZXN0YXJ0PWFsd2F5cwpSZXN0YXJ0U2VjPTIKTGltaXRO
T0ZJTEU9MTA0ODU3NgoKW0luc3RhbGxdCldhbnRlZEJ5PW11bHRpLXVzZXIudGFyZ2V0ClNFUlZJ
Q0UKCiAgb3Blbl90Y3BfcG9ydCAiJFBVQkxJQ19QT1JUIgogIG9wZW5fdGNwX3BvcnQgIiRDT05U
Uk9MX1BPUlQiCgogIHN5c3RlbWN0bCBkYWVtb24tcmVsb2FkCiAgc3lzdGVtY3RsIGVuYWJsZSAt
LW5vdyAiJFRDUF9JUkFOX1NFUlZJQ0UiCgogIGdyZWVuICJUQ1AgcmV2ZXJzZSBJcmFuIHNpZGUg
c3RhcnRlZC4iCiAgZWNobwogIGVjaG8gIkNsaWVudHMgY29ubmVjdCB0bzogSXJhbklQOiR7UFVC
TElDX1BPUlR9IgogIGVjaG8gIkZvcmVpZ24gc2lkZSBtdXN0IGNvbm5lY3QgdG8gY29udHJvbCBw
b3J0OiBJcmFuSVA6JHtDT05UUk9MX1BPUlR9IgogIHN5c3RlbWN0bCAtLW5vLXBhZ2VyIC0tZnVs
bCBzdGF0dXMgIiRUQ1BfSVJBTl9TRVJWSUNFIiB8fCB0cnVlCn0KCnNldHVwX3RjcF9mb3JlaWdu
KCkgewogIGJsdWUgIj09PSBUQ1AgUmV2ZXJzZSBUdW5uZWw6IEZvcmVpZ24gc2lkZSA9PT0iCiAg
aW5zdGFsbF9wYWNrYWdlcwogIGluc3RhbGxfdGNwX3B5dGhvbgoKICByZWFkIC1ycCAiSXJhbiBJ
UDogIiBJUkFOX0lQCgogIHJlYWQgLXJwICJJcmFuIHJldmVyc2UgY29udHJvbCBwb3J0IFszOTAw
MF06ICIgQ09OVFJPTF9QT1JUCiAgQ09OVFJPTF9QT1JUPSIke0NPTlRST0xfUE9SVDotMzkwMDB9
IgoKICByZWFkIC1ycCAiRm9yZWlnbiBWTEVTUyBpbmJvdW5kIGhvc3QgWzEyNy4wLjAuMV06ICIg
VEFSR0VUX0hPU1QKICBUQVJHRVRfSE9TVD0iJHtUQVJHRVRfSE9TVDotMTI3LjAuMC4xfSIKCiAg
cmVhZCAtcnAgIkZvcmVpZ24gVkxFU1MgaW5ib3VuZCBwb3J0IFs5MDkwXTogIiBUQVJHRVRfUE9S
VAogIFRBUkdFVF9QT1JUPSIke1RBUkdFVF9QT1JUOi05MDkwfSIKCiAgcmVhZCAtcnAgIlJldmVy
c2UgY29ubmVjdGlvbiBwb29sIC8gbWF4IHJlYWR5IGNsaWVudHMgWzEyOF06ICIgV09SS0VSUwog
IFdPUktFUlM9IiR7V09SS0VSUzotMTI4fSIKCiAgY2F0ID4gIiRUQ1BfRk9SRUlHTl9DT05GSUci
IDw8Q09ORgpJUkFOX0lQPSIke0lSQU5fSVB9IgpDT05UUk9MX1BPUlQ9IiR7Q09OVFJPTF9QT1JU
fSIKVEFSR0VUX0hPU1Q9IiR7VEFSR0VUX0hPU1R9IgpUQVJHRVRfUE9SVD0iJHtUQVJHRVRfUE9S
VH0iCldPUktFUlM9IiR7V09SS0VSU30iCkNPTkYKCiAgY2F0ID4gIi9ldGMvc3lzdGVtZC9zeXN0
ZW0vJHtUQ1BfRk9SRUlHTl9TRVJWSUNFfSIgPDxTRVJWSUNFCltVbml0XQpEZXNjcmlwdGlvbj1U
Q1AgUmV2ZXJzZSBUdW5uZWwgRm9yZWlnbiBDbGllbnQKQWZ0ZXI9bmV0d29yay1vbmxpbmUudGFy
Z2V0CldhbnRzPW5ldHdvcmstb25saW5lLnRhcmdldAoKW1NlcnZpY2VdClR5cGU9c2ltcGxlCkVu
dmlyb25tZW50RmlsZT0ke1RDUF9GT1JFSUdOX0NPTkZJR30KRXhlY1N0YXJ0PSR7VENQX1BZfSBj
bGllbnQgLS1pcmFuLWlwIFwke0lSQU5fSVB9IC0tY29udHJvbC1wb3J0IFwke0NPTlRST0xfUE9S
VH0gLS10YXJnZXQtaG9zdCBcJHtUQVJHRVRfSE9TVH0gLS10YXJnZXQtcG9ydCBcJHtUQVJHRVRf
UE9SVH0gLS13b3JrZXJzIFwke1dPUktFUlN9ClJlc3RhcnQ9YWx3YXlzClJlc3RhcnRTZWM9MgpM
aW1pdE5PRklMRT0xMDQ4NTc2CgpbSW5zdGFsbF0KV2FudGVkQnk9bXVsdGktdXNlci50YXJnZXQK
U0VSVklDRQoKICBzeXN0ZW1jdGwgZGFlbW9uLXJlbG9hZAogIHN5c3RlbWN0bCBlbmFibGUgLS1u
b3cgIiRUQ1BfRk9SRUlHTl9TRVJWSUNFIgoKICBncmVlbiAiVENQIHJldmVyc2UgZm9yZWlnbiBz
aWRlIHN0YXJ0ZWQuIgogIHN5c3RlbWN0bCAtLW5vLXBhZ2VyIC0tZnVsbCBzdGF0dXMgIiRUQ1Bf
Rk9SRUlHTl9TRVJWSUNFIiB8fCB0cnVlCn0KCnN0YXR1c190Y3AoKSB7CiAgYmx1ZSAiPT09IFRD
UCBSZXZlcnNlIFR1bm5lbCBTdGF0dXMgPT09IgoKICBpZiBzeXN0ZW1jdGwgbGlzdC11bml0LWZp
bGVzIHwgZ3JlcCAtcSAiXiR7VENQX0lSQU5fU0VSVklDRX0iOyB0aGVuCiAgICBlY2hvCiAgICBl
Y2hvICJJUkFOIHNpZGUgc2VydmljZToiCiAgICBpZiBzeXN0ZW1jdGwgaXMtYWN0aXZlIC0tcXVp
ZXQgIiRUQ1BfSVJBTl9TRVJWSUNFIjsgdGhlbgogICAgICBncmVlbiAiQUNUSVZFIgogICAgZWxz
ZQogICAgICByZWQgIk5PVCBBQ1RJVkUiCiAgICBmaQogICAgc3lzdGVtY3RsIC0tbm8tcGFnZXIg
LS1mdWxsIHN0YXR1cyAiJFRDUF9JUkFOX1NFUlZJQ0UiIHx8IHRydWUKICAgIGVjaG8KICAgIGpv
dXJuYWxjdGwgLXUgIiRUQ1BfSVJBTl9TRVJWSUNFIiAtbiAyMCAtLW5vLXBhZ2VyIHx8IHRydWUK
ICBmaQoKICBpZiBzeXN0ZW1jdGwgbGlzdC11bml0LWZpbGVzIHwgZ3JlcCAtcSAiXiR7VENQX0ZP
UkVJR05fU0VSVklDRX0iOyB0aGVuCiAgICBlY2hvCiAgICBlY2hvICJGT1JFSUdOIHNpZGUgc2Vy
dmljZToiCiAgICBpZiBzeXN0ZW1jdGwgaXMtYWN0aXZlIC0tcXVpZXQgIiRUQ1BfRk9SRUlHTl9T
RVJWSUNFIjsgdGhlbgogICAgICBncmVlbiAiQUNUSVZFIgogICAgZWxzZQogICAgICByZWQgIk5P
VCBBQ1RJVkUiCiAgICBmaQogICAgc3lzdGVtY3RsIC0tbm8tcGFnZXIgLS1mdWxsIHN0YXR1cyAi
JFRDUF9GT1JFSUdOX1NFUlZJQ0UiIHx8IHRydWUKICAgIGVjaG8KICAgIGpvdXJuYWxjdGwgLXUg
IiRUQ1BfRk9SRUlHTl9TRVJWSUNFIiAtbiAyMCAtLW5vLXBhZ2VyIHx8IHRydWUKICBmaQoKICBl
Y2hvCiAgZWNobyAiTGlzdGVuaW5nIHBvcnRzOiIKICBzcyAtbG50cCB8IGdyZXAgLUUgJzooOTA5
MHwzOTAwMClcYicgfHwgdHJ1ZQp9CgpyZXN0YXJ0X3RjcCgpIHsKICBzeXN0ZW1jdGwgcmVzdGFy
dCAiJFRDUF9JUkFOX1NFUlZJQ0UiID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgc3lzdGVtY3Rs
IHJlc3RhcnQgIiRUQ1BfRk9SRUlHTl9TRVJWSUNFIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQog
IGdyZWVuICJUQ1AgcmV2ZXJzZSB0dW5uZWwgcmVzdGFydGVkIGlmIGluc3RhbGxlZC4iCiAgc3Rh
dHVzX3RjcAp9CgpyZXN0YXJ0X3R1bm5lbCgpIHsKICBsb2NhbCByZXN0YXJ0ZWQ9MAoKICBibHVl
ICI9PT0gUmVzdGFydCBTY3JpcHQgVHVubmVscyA9PT0iCgogIGlmIHN5c3RlbWN0bCBsaXN0LXVu
aXQtZmlsZXMgfCBncmVwIC1xICJeJHtTU0hfU0VSVklDRX0iOyB0aGVuCiAgICBzeXN0ZW1jdGwg
cmVzdGFydCAiJFNTSF9TRVJWSUNFIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQogICAgZ3JlZW4g
IlJlc3RhcnRlZCBTU0ggcmV2ZXJzZSB0dW5uZWwuIgogICAgcmVzdGFydGVkPTEKICBmaQoKICBp
ZiBzeXN0ZW1jdGwgbGlzdC11bml0LWZpbGVzIHwgZ3JlcCAtcSAiXiR7VENQX0lSQU5fU0VSVklD
RX0iOyB0aGVuCiAgICBzeXN0ZW1jdGwgcmVzdGFydCAiJFRDUF9JUkFOX1NFUlZJQ0UiID4vZGV2
L251bGwgMj4mMSB8fCB0cnVlCiAgICBncmVlbiAiUmVzdGFydGVkIFRDUCBJcmFuIHNpZGUuIgog
ICAgcmVzdGFydGVkPTEKICBmaQoKICBpZiBzeXN0ZW1jdGwgbGlzdC11bml0LWZpbGVzIHwgZ3Jl
cCAtcSAiXiR7VENQX0ZPUkVJR05fU0VSVklDRX0iOyB0aGVuCiAgICBzeXN0ZW1jdGwgcmVzdGFy
dCAiJFRDUF9GT1JFSUdOX1NFUlZJQ0UiID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgICBncmVl
biAiUmVzdGFydGVkIFRDUCBGb3JlaWduIHNpZGUuIgogICAgcmVzdGFydGVkPTEKICBmaQoKICBp
ZiBbWyAiJHJlc3RhcnRlZCIgLWVxIDAgXV07IHRoZW4KICAgIHllbGxvdyAiTm8gc2NyaXB0LW1h
bmFnZWQgdHVubmVsIHNlcnZpY2VzIGZvdW5kLiIKICBmaQoKICBzaG93X3N0YXR1cwp9Cgpmb3J3
YXJkZXJfdmFsaWRfcG9ydCgpIHsKICBbWyAiJDEiID1+IF5bMC05XSskIF1dICYmICgoICIkMSIg
Pj0gMSAmJiAiJDEiIDw9IDY1NTM1ICkpCn0KCmZvcndhcmRlcl9kZWZhdWx0X2lmYWNlKCkgewog
IGlwIHJvdXRlIGdldCAxLjEuMS4xIDI+L2Rldi9udWxsIHwgYXdrICcKICAgIHsKICAgICAgZm9y
IChpPTE7IGk8PU5GOyBpKyspIHsKICAgICAgICBpZiAoJGk9PSJkZXYiKSB7IHByaW50ICQoaSsx
KTsgZXhpdCB9CiAgICAgIH0KICAgIH0nCn0KCmZvcndhcmRlcl9kZWZhdWx0X2lwKCkgewogIGlw
IHJvdXRlIGdldCAxLjEuMS4xIDI+L2Rldi9udWxsIHwgYXdrICcKICAgIHsKICAgICAgZm9yIChp
PTE7IGk8PU5GOyBpKyspIHsKICAgICAgICBpZiAoJGk9PSJzcmMiKSB7IHByaW50ICQoaSsxKTsg
ZXhpdCB9CiAgICAgIH0KICAgIH0nCn0KCmZvcndhcmRlcl9pbnN0YWxsX2Jhc2VfcGFja2FnZXMo
KSB7CiAgaWYgY29tbWFuZCAtdiBpcHRhYmxlcyA+L2Rldi9udWxsIDI+JjE7IHRoZW4KICAgIHJl
dHVybiAwCiAgZmkKCiAgeWVsbG93ICJpcHRhYmxlcyBub3QgZm91bmQuIFRyeWluZyB0byBpbnN0
YWxsIGl0Li4uIgoKICBpZiBjb21tYW5kIC12IGFwdC1nZXQgPi9kZXYvbnVsbCAyPiYxOyB0aGVu
CiAgICBhcHQtZ2V0IHVwZGF0ZSAteSA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQogICAgYXB0LWdl
dCBpbnN0YWxsIC15IGlwdGFibGVzID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgZWxpZiBjb21t
YW5kIC12IGRuZiA+L2Rldi9udWxsIDI+JjE7IHRoZW4KICAgIGRuZiBpbnN0YWxsIC15IGlwdGFi
bGVzIGlwdGFibGVzLXNlcnZpY2VzID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgZWxpZiBjb21t
YW5kIC12IHl1bSA+L2Rldi9udWxsIDI+JjE7IHRoZW4KICAgIHl1bSBpbnN0YWxsIC15IGlwdGFi
bGVzIGlwdGFibGVzLXNlcnZpY2VzID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgZmkKfQoKZm9y
d2FyZGVyX3ByZXBhcmUoKSB7CiAgZm9yd2FyZGVyX2luc3RhbGxfYmFzZV9wYWNrYWdlcwoKICBp
ZiAhIGNvbW1hbmQgLXYgaXB0YWJsZXMgPi9kZXYvbnVsbCAyPiYxOyB0aGVuCiAgICByZWQgImlw
dGFibGVzIGlzIHJlcXVpcmVkIGJ1dCB3YXMgbm90IGZvdW5kLiIKICAgIHJldHVybiAxCiAgZmkK
CiAgY29tbWFuZCAtdiBtb2Rwcm9iZSA+L2Rldi9udWxsIDI+JjEgJiYgbW9kcHJvYmUgbmZfY29u
bnRyYWNrID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCn0KCmZvcndhcmRlcl9hZGRfcnVsZV9vbmNl
KCkgewogIGxvY2FsIHRhYmxlPSIkMSIKICBzaGlmdAoKICBpZiAhIGlwdGFibGVzIC10ICIkdGFi
bGUiIC1DICIkQCIgMj4vZGV2L251bGw7IHRoZW4KICAgIGlwdGFibGVzIC10ICIkdGFibGUiIC1B
ICIkQCIKICBmaQp9Cgpmb3J3YXJkZXJfZGVsZXRlX3J1bGVfbG9vcCgpIHsKICBsb2NhbCB0YWJs
ZT0iJDEiCiAgc2hpZnQKCiAgd2hpbGUgaXB0YWJsZXMgLXQgIiR0YWJsZSIgLUMgIiRAIiAyPi9k
ZXYvbnVsbDsgZG8KICAgIGlwdGFibGVzIC10ICIkdGFibGUiIC1EICIkQCIgfHwgYnJlYWsKICBk
b25lCn0KCmZvcndhcmRlcl9jaGFpbl9leGlzdHMoKSB7CiAgbG9jYWwgdGFibGU9IiQxIgogIGxv
Y2FsIGNoYWluPSIkMiIKCiAgaXB0YWJsZXMgLXQgIiR0YWJsZSIgLUwgIiRjaGFpbiIgLW4gPi9k
ZXYvbnVsbCAyPiYxCn0KCmZvcndhcmRlcl9jcmVhdGVfY2hhaW5fb25jZSgpIHsKICBsb2NhbCB0
YWJsZT0iJDEiCiAgbG9jYWwgY2hhaW49IiQyIgoKICBpZiAhIGZvcndhcmRlcl9jaGFpbl9leGlz
dHMgIiR0YWJsZSIgIiRjaGFpbiI7IHRoZW4KICAgIGlwdGFibGVzIC10ICIkdGFibGUiIC1OICIk
Y2hhaW4iCiAgZmkKfQoKZm9yd2FyZGVyX2ZsdXNoX2RlbGV0ZV9jaGFpbigpIHsKICBsb2NhbCB0
YWJsZT0iJDEiCiAgbG9jYWwgY2hhaW49IiQyIgoKICBpZiBmb3J3YXJkZXJfY2hhaW5fZXhpc3Rz
ICIkdGFibGUiICIkY2hhaW4iOyB0aGVuCiAgICBpcHRhYmxlcyAtdCAiJHRhYmxlIiAtRiAiJGNo
YWluIiB8fCB0cnVlCiAgICBpcHRhYmxlcyAtdCAiJHRhYmxlIiAtWCAiJGNoYWluIiB8fCB0cnVl
CiAgZmkKfQoKZm9yd2FyZGVyX3NldHVwX2N1c3RvbV9jaGFpbnMoKSB7CiAgZm9yd2FyZGVyX2Ny
ZWF0ZV9jaGFpbl9vbmNlIG5hdCAiJEZXRF9OQVRfRE5BVF9DSEFJTiIKICBmb3J3YXJkZXJfY3Jl
YXRlX2NoYWluX29uY2UgbmF0ICIkRldEX05BVF9TTkFUX0NIQUlOIgogIGZvcndhcmRlcl9jcmVh
dGVfY2hhaW5fb25jZSBmaWx0ZXIgIiRGV0RfRklMVEVSX0NIQUlOIgogIGZvcndhcmRlcl9jcmVh
dGVfY2hhaW5fb25jZSBtYW5nbGUgIiRGV0RfTUFOR0xFX0NIQUlOIgoKICBmb3J3YXJkZXJfYWRk
X3J1bGVfb25jZSBuYXQgUFJFUk9VVElORyAtbSBjb21tZW50IC0tY29tbWVudCAiJEZXRF9UQUcg
anVtcCBkbmF0IiAtaiAiJEZXRF9OQVRfRE5BVF9DSEFJTiIKICBmb3J3YXJkZXJfYWRkX3J1bGVf
b25jZSBuYXQgUE9TVFJPVVRJTkcgLW0gY29tbWVudCAtLWNvbW1lbnQgIiRGV0RfVEFHIGp1bXAg
c25hdCIgLWogIiRGV0RfTkFUX1NOQVRfQ0hBSU4iCiAgZm9yd2FyZGVyX2FkZF9ydWxlX29uY2Ug
ZmlsdGVyIEZPUldBUkQgLW0gY29tbWVudCAtLWNvbW1lbnQgIiRGV0RfVEFHIGp1bXAgZm9yd2Fy
ZCIgLWogIiRGV0RfRklMVEVSX0NIQUlOIgogIGZvcndhcmRlcl9hZGRfcnVsZV9vbmNlIG1hbmds
ZSBGT1JXQVJEIC1tIGNvbW1lbnQgLS1jb21tZW50ICIkRldEX1RBRyBqdW1wIG1zcyIgLWogIiRG
V0RfTUFOR0xFX0NIQUlOIgp9Cgpmb3J3YXJkZXJfcmVtb3ZlX2FsbF9jdXN0b21fcnVsZXMoKSB7
CiAgeWVsbG93ICJSZW1vdmluZyBhbGwgY3VzdG9tICR7RldEX1RBR30gaXB0YWJsZXMgcnVsZXMu
Li4iCgogIGlmIGNvbW1hbmQgLXYgaXB0YWJsZXMgPi9kZXYvbnVsbCAyPiYxOyB0aGVuCiAgICBm
b3J3YXJkZXJfZGVsZXRlX3J1bGVfbG9vcCBuYXQgUFJFUk9VVElORyAtbSBjb21tZW50IC0tY29t
bWVudCAiJEZXRF9UQUcganVtcCBkbmF0IiAtaiAiJEZXRF9OQVRfRE5BVF9DSEFJTiIKICAgIGZv
cndhcmRlcl9kZWxldGVfcnVsZV9sb29wIG5hdCBQT1NUUk9VVElORyAtbSBjb21tZW50IC0tY29t
bWVudCAiJEZXRF9UQUcganVtcCBzbmF0IiAtaiAiJEZXRF9OQVRfU05BVF9DSEFJTiIKICAgIGZv
cndhcmRlcl9kZWxldGVfcnVsZV9sb29wIGZpbHRlciBGT1JXQVJEIC1tIGNvbW1lbnQgLS1jb21t
ZW50ICIkRldEX1RBRyBqdW1wIGZvcndhcmQiIC1qICIkRldEX0ZJTFRFUl9DSEFJTiIKICAgIGZv
cndhcmRlcl9kZWxldGVfcnVsZV9sb29wIG1hbmdsZSBGT1JXQVJEIC1tIGNvbW1lbnQgLS1jb21t
ZW50ICIkRldEX1RBRyBqdW1wIG1zcyIgLWogIiRGV0RfTUFOR0xFX0NIQUlOIgoKICAgIGZvcndh
cmRlcl9mbHVzaF9kZWxldGVfY2hhaW4gbmF0ICIkRldEX05BVF9ETkFUX0NIQUlOIgogICAgZm9y
d2FyZGVyX2ZsdXNoX2RlbGV0ZV9jaGFpbiBuYXQgIiRGV0RfTkFUX1NOQVRfQ0hBSU4iCiAgICBm
b3J3YXJkZXJfZmx1c2hfZGVsZXRlX2NoYWluIGZpbHRlciAiJEZXRF9GSUxURVJfQ0hBSU4iCiAg
ICBmb3J3YXJkZXJfZmx1c2hfZGVsZXRlX2NoYWluIG1hbmdsZSAiJEZXRF9NQU5HTEVfQ0hBSU4i
CiAgZWxzZQogICAgeWVsbG93ICJpcHRhYmxlcyBub3QgZm91bmQ7IHNraXBwaW5nIGlwdGFibGVz
IGNsZWFudXAuIgogIGZpCgogIGlmIFtbIC1mICIkRldEX1NZU0NUTF9GSUxFIiBdXTsgdGhlbgog
ICAgcm0gLWYgIiRGV0RfU1lTQ1RMX0ZJTEUiCiAgICBjb21tYW5kIC12IHN5c2N0bCA+L2Rldi9u
dWxsIDI+JjEgJiYgc3lzY3RsIC0tc3lzdGVtID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgZmkK
CiAgZ3JlZW4gIkFsbCBjdXN0b20gJHtGV0RfVEFHfSBydWxlcyByZW1vdmVkLiIKfQoKZm9yd2Fy
ZGVyX3R1bmVfa2VybmVsX2Zhc3RfbmF0KCkgewogIHllbGxvdyAiQXBwbHlpbmcgZmFzdCBOQVQg
a2VybmVsIHR1bmluZy4uLiIKCiAgY2F0ID4gIiRGV0RfU1lTQ1RMX0ZJTEUiIDw8J0VPRicKbmV0
LmlwdjQuaXBfZm9yd2FyZD0xCgpuZXQuY29yZS5ybWVtX21heD0yNjg0MzU0NTYKbmV0LmNvcmUu
d21lbV9tYXg9MjY4NDM1NDU2Cm5ldC5jb3JlLnJtZW1fZGVmYXVsdD0xMDQ4NTc2Cm5ldC5jb3Jl
LndtZW1fZGVmYXVsdD0xMDQ4NTc2CgpuZXQuaXB2NC50Y3Bfcm1lbT00MDk2IDg3MzgwIDI2ODQz
NTQ1NgpuZXQuaXB2NC50Y3Bfd21lbT00MDk2IDY1NTM2IDI2ODQzNTQ1NgoKbmV0Lm5ldGZpbHRl
ci5uZl9jb25udHJhY2tfbWF4PTEwNDg1NzYKCm5ldC5pcHY0LnRjcF90d19yZXVzZT0xCm5ldC5p
cHY0LnRjcF9tdHVfcHJvYmluZz0xCgpuZXQuY29yZS5uZXRkZXZfbWF4X2JhY2tsb2c9MjUwMDAw
Cm5ldC5jb3JlLnNvbWF4Y29ubj02NTUzNQpuZXQuaXB2NC50Y3BfbWF4X3N5bl9iYWNrbG9nPTY1
NTM1CkVPRgoKICBjb21tYW5kIC12IHN5c2N0bCA+L2Rldi9udWxsIDI+JjEgJiYgc3lzY3RsIC0t
c3lzdGVtID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCgogIGlmIFtbIC13IC9zeXMvbW9kdWxlL25m
X2Nvbm50cmFjay9wYXJhbWV0ZXJzL2hhc2hzaXplIF1dOyB0aGVuCiAgICBlY2hvIDI2MjE0NCA+
IC9zeXMvbW9kdWxlL25mX2Nvbm50cmFjay9wYXJhbWV0ZXJzL2hhc2hzaXplIDI+L2Rldi9udWxs
IHx8IHRydWUKICBmaQp9Cgpmb3J3YXJkZXJfcmVtb3ZlX2R1cGxpY2F0ZV9mb3JfcG9ydCgpIHsK
ICBsb2NhbCBkZXN0X2lwPSIkMSIKICBsb2NhbCBwb3J0PSIkMiIKICBsb2NhbCBwcm90bz0iJDMi
CiAgbG9jYWwgbWFza19pcD0iJDQiCgogIHdoaWxlIGlwdGFibGVzIC10IG5hdCAtQyAiJEZXRF9O
QVRfRE5BVF9DSEFJTiIgLXAgIiRwcm90byIgLS1kcG9ydCAiJHBvcnQiIC1tIGNvbW1lbnQgLS1j
b21tZW50ICIkRldEX1RBRyBkbmF0ICRwcm90byAkcG9ydCIgLWogRE5BVCAtLXRvLWRlc3RpbmF0
aW9uICIkZGVzdF9pcDokcG9ydCIgMj4vZGV2L251bGw7IGRvCiAgICBpcHRhYmxlcyAtdCBuYXQg
LUQgIiRGV0RfTkFUX0ROQVRfQ0hBSU4iIC1wICIkcHJvdG8iIC0tZHBvcnQgIiRwb3J0IiAtbSBj
b21tZW50IC0tY29tbWVudCAiJEZXRF9UQUcgZG5hdCAkcHJvdG8gJHBvcnQiIC1qIEROQVQgLS10
by1kZXN0aW5hdGlvbiAiJGRlc3RfaXA6JHBvcnQiCiAgZG9uZQoKICB3aGlsZSBpcHRhYmxlcyAt
dCBuYXQgLUMgIiRGV0RfTkFUX1NOQVRfQ0hBSU4iIC1wICIkcHJvdG8iIC1kICIkZGVzdF9pcCIg
LS1kcG9ydCAiJHBvcnQiIC1tIGNvbW1lbnQgLS1jb21tZW50ICIkRldEX1RBRyBtYXNxdWVyYWRl
ICRwcm90byAkcG9ydCIgLWogTUFTUVVFUkFERSAyPi9kZXYvbnVsbDsgZG8KICAgIGlwdGFibGVz
IC10IG5hdCAtRCAiJEZXRF9OQVRfU05BVF9DSEFJTiIgLXAgIiRwcm90byIgLWQgIiRkZXN0X2lw
IiAtLWRwb3J0ICIkcG9ydCIgLW0gY29tbWVudCAtLWNvbW1lbnQgIiRGV0RfVEFHIG1hc3F1ZXJh
ZGUgJHByb3RvICRwb3J0IiAtaiBNQVNRVUVSQURFCiAgZG9uZQoKICBpZiBbWyAtbiAiJG1hc2tf
aXAiIF1dOyB0aGVuCiAgICB3aGlsZSBpcHRhYmxlcyAtdCBuYXQgLUMgIiRGV0RfTkFUX1NOQVRf
Q0hBSU4iIC1wICIkcHJvdG8iIC1kICIkZGVzdF9pcCIgLS1kcG9ydCAiJHBvcnQiIC1tIGNvbW1l
bnQgLS1jb21tZW50ICIkRldEX1RBRyBzbmF0ICRwcm90byAkcG9ydCIgLWogU05BVCAtLXRvLXNv
dXJjZSAiJG1hc2tfaXAiIDI+L2Rldi9udWxsOyBkbwogICAgICBpcHRhYmxlcyAtdCBuYXQgLUQg
IiRGV0RfTkFUX1NOQVRfQ0hBSU4iIC1wICIkcHJvdG8iIC1kICIkZGVzdF9pcCIgLS1kcG9ydCAi
JHBvcnQiIC1tIGNvbW1lbnQgLS1jb21tZW50ICIkRldEX1RBRyBzbmF0ICRwcm90byAkcG9ydCIg
LWogU05BVCAtLXRvLXNvdXJjZSAiJG1hc2tfaXAiCiAgICBkb25lCiAgZmkKCiAgd2hpbGUgaXB0
YWJsZXMgLXQgZmlsdGVyIC1DICIkRldEX0ZJTFRFUl9DSEFJTiIgLXAgIiRwcm90byIgLWQgIiRk
ZXN0X2lwIiAtLWRwb3J0ICIkcG9ydCIgLW0gY29tbWVudCAtLWNvbW1lbnQgIiRGV0RfVEFHIGZv
cndhcmQgaW4gJHByb3RvICRwb3J0IiAtaiBBQ0NFUFQgMj4vZGV2L251bGw7IGRvCiAgICBpcHRh
YmxlcyAtdCBmaWx0ZXIgLUQgIiRGV0RfRklMVEVSX0NIQUlOIiAtcCAiJHByb3RvIiAtZCAiJGRl
c3RfaXAiIC0tZHBvcnQgIiRwb3J0IiAtbSBjb21tZW50IC0tY29tbWVudCAiJEZXRF9UQUcgZm9y
d2FyZCBpbiAkcHJvdG8gJHBvcnQiIC1qIEFDQ0VQVAogIGRvbmUKCiAgd2hpbGUgaXB0YWJsZXMg
LXQgZmlsdGVyIC1DICIkRldEX0ZJTFRFUl9DSEFJTiIgLXAgIiRwcm90byIgLXMgIiRkZXN0X2lw
IiAtLXNwb3J0ICIkcG9ydCIgLW0gY29tbWVudCAtLWNvbW1lbnQgIiRGV0RfVEFHIGZvcndhcmQg
b3V0ICRwcm90byAkcG9ydCIgLWogQUNDRVBUIDI+L2Rldi9udWxsOyBkbwogICAgaXB0YWJsZXMg
LXQgZmlsdGVyIC1EICIkRldEX0ZJTFRFUl9DSEFJTiIgLXAgIiRwcm90byIgLXMgIiRkZXN0X2lw
IiAtLXNwb3J0ICIkcG9ydCIgLW0gY29tbWVudCAtLWNvbW1lbnQgIiRGV0RfVEFHIGZvcndhcmQg
b3V0ICRwcm90byAkcG9ydCIgLWogQUNDRVBUCiAgZG9uZQp9Cgpmb3J3YXJkZXJfYWRkX2Zvcndh
cmRfcnVsZXMoKSB7CiAgbG9jYWwgZGVzdF9pcD0iJDEiCiAgbG9jYWwgcG9ydD0iJDIiCiAgbG9j
YWwgcHJvdG89IiQzIgogIGxvY2FsIHVzZV9zbmF0PSIkNCIKICBsb2NhbCBtYXNrX2lwPSIkNSIK
CiAgZm9yd2FyZGVyX3JlbW92ZV9kdXBsaWNhdGVfZm9yX3BvcnQgIiRkZXN0X2lwIiAiJHBvcnQi
ICIkcHJvdG8iICIkbWFza19pcCIKCiAgaXB0YWJsZXMgLXQgbmF0IC1BICIkRldEX05BVF9ETkFU
X0NIQUlOIiBcCiAgICAtcCAiJHByb3RvIiAtLWRwb3J0ICIkcG9ydCIgXAogICAgLW0gY29tbWVu
dCAtLWNvbW1lbnQgIiRGV0RfVEFHIGRuYXQgJHByb3RvICRwb3J0IiBcCiAgICAtaiBETkFUIC0t
dG8tZGVzdGluYXRpb24gIiRkZXN0X2lwOiRwb3J0IgoKICBpZiBbWyAiJHVzZV9zbmF0IiA9fiBe
W1l5XSQgXV07IHRoZW4KICAgIGlwdGFibGVzIC10IG5hdCAtQSAiJEZXRF9OQVRfU05BVF9DSEFJ
TiIgXAogICAgICAtcCAiJHByb3RvIiAtZCAiJGRlc3RfaXAiIC0tZHBvcnQgIiRwb3J0IiBcCiAg
ICAgIC1tIGNvbW1lbnQgLS1jb21tZW50ICIkRldEX1RBRyBzbmF0ICRwcm90byAkcG9ydCIgXAog
ICAgICAtaiBTTkFUIC0tdG8tc291cmNlICIkbWFza19pcCIKICBlbHNlCiAgICBpcHRhYmxlcyAt
dCBuYXQgLUEgIiRGV0RfTkFUX1NOQVRfQ0hBSU4iIFwKICAgICAgLXAgIiRwcm90byIgLWQgIiRk
ZXN0X2lwIiAtLWRwb3J0ICIkcG9ydCIgXAogICAgICAtbSBjb21tZW50IC0tY29tbWVudCAiJEZX
RF9UQUcgbWFzcXVlcmFkZSAkcHJvdG8gJHBvcnQiIFwKICAgICAgLWogTUFTUVVFUkFERQogIGZp
CgogIGlwdGFibGVzIC10IGZpbHRlciAtQSAiJEZXRF9GSUxURVJfQ0hBSU4iIFwKICAgIC1wICIk
cHJvdG8iIC1kICIkZGVzdF9pcCIgLS1kcG9ydCAiJHBvcnQiIFwKICAgIC1tIGNvbW1lbnQgLS1j
b21tZW50ICIkRldEX1RBRyBmb3J3YXJkIGluICRwcm90byAkcG9ydCIgXAogICAgLWogQUNDRVBU
CgogIGlwdGFibGVzIC10IGZpbHRlciAtQSAiJEZXRF9GSUxURVJfQ0hBSU4iIFwKICAgIC1wICIk
cHJvdG8iIC1zICIkZGVzdF9pcCIgLS1zcG9ydCAiJHBvcnQiIFwKICAgIC1tIGNvbW1lbnQgLS1j
b21tZW50ICIkRldEX1RBRyBmb3J3YXJkIG91dCAkcHJvdG8gJHBvcnQiIFwKICAgIC1qIEFDQ0VQ
VAp9Cgpmb3J3YXJkZXJfc2V0dXBfbXNzX3J1bGUoKSB7CiAgbG9jYWwgZm9yY2VfbXNzPSIkMSIK
CiAgaXB0YWJsZXMgLXQgbWFuZ2xlIC1GICIkRldEX01BTkdMRV9DSEFJTiIgfHwgdHJ1ZQoKICBp
ZiBbWyAiJGZvcmNlX21zcyIgPX4gXltZeV0kIF1dOyB0aGVuCiAgICBpcHRhYmxlcyAtdCBtYW5n
bGUgLUEgIiRGV0RfTUFOR0xFX0NIQUlOIiBcCiAgICAgIC1wIHRjcCAtLXRjcC1mbGFncyBTWU4s
UlNUIFNZTiBcCiAgICAgIC1tIGNvbW1lbnQgLS1jb21tZW50ICIkRldEX1RBRyB0Y3AgbXNzIDEz
NjAiIFwKICAgICAgLWogVENQTVNTIC0tc2V0LW1zcyAxMzYwCiAgZWxzZQogICAgaXB0YWJsZXMg
LXQgbWFuZ2xlIC1BICIkRldEX01BTkdMRV9DSEFJTiIgXAogICAgICAtcCB0Y3AgLS10Y3AtZmxh
Z3MgU1lOLFJTVCBTWU4gXAogICAgICAtbSBjb21tZW50IC0tY29tbWVudCAiJEZXRF9UQUcgdGNw
IG1zcyBjbGFtcCIgXAogICAgICAtaiBUQ1BNU1MgLS1jbGFtcC1tc3MtdG8tcG10dQogIGZpCn0K
CmZvcndhcmRlcl9zYXZlX3BlcnNpc3RlbnQoKSB7CiAgaWYgY29tbWFuZCAtdiBuZXRmaWx0ZXIt
cGVyc2lzdGVudCA+L2Rldi9udWxsIDI+JjE7IHRoZW4KICAgIG5ldGZpbHRlci1wZXJzaXN0ZW50
IHNhdmUgfHwgdHJ1ZQogIGVsaWYgY29tbWFuZCAtdiBzZXJ2aWNlID4vZGV2L251bGwgMj4mMTsg
dGhlbgogICAgc2VydmljZSBpcHRhYmxlcyBzYXZlIHx8IHRydWUKICBlbHNlCiAgICB5ZWxsb3cg
Ik5vIGlwdGFibGVzIHBlcnNpc3RlbmNlIHNlcnZpY2UgZm91bmQuIgogIGZpCn0KCmZvcndhcmRl
cl9pbnN0YWxsX3BlcnNpc3RlbnQoKSB7CiAgaWYgY29tbWFuZCAtdiBhcHQtZ2V0ID4vZGV2L251
bGwgMj4mMTsgdGhlbgogICAgZXhwb3J0IERFQklBTl9GUk9OVEVORD1ub25pbnRlcmFjdGl2ZQog
ICAgYXB0LWdldCB1cGRhdGUgLXkKICAgIGFwdC1nZXQgaW5zdGFsbCAteSBpcHRhYmxlcy1wZXJz
aXN0ZW50IG5ldGZpbHRlci1wZXJzaXN0ZW50CiAgICBuZXRmaWx0ZXItcGVyc2lzdGVudCBzYXZl
IHx8IHRydWUKICBlbGlmIGNvbW1hbmQgLXYgZG5mID4vZGV2L251bGwgMj4mMTsgdGhlbgogICAg
ZG5mIGluc3RhbGwgLXkgaXB0YWJsZXMtc2VydmljZXMKICAgIHNlcnZpY2UgaXB0YWJsZXMgc2F2
ZSB8fCB0cnVlCiAgICBzeXN0ZW1jdGwgZW5hYmxlIGlwdGFibGVzIHx8IHRydWUKICBlbGlmIGNv
bW1hbmQgLXYgeXVtID4vZGV2L251bGwgMj4mMTsgdGhlbgogICAgeXVtIGluc3RhbGwgLXkgaXB0
YWJsZXMtc2VydmljZXMKICAgIHNlcnZpY2UgaXB0YWJsZXMgc2F2ZSB8fCB0cnVlCiAgICBzeXN0
ZW1jdGwgZW5hYmxlIGlwdGFibGVzIHx8IHRydWUKICBlbHNlCiAgICByZWQgIkNvdWxkIG5vdCBk
ZXRlY3QgcGFja2FnZSBtYW5hZ2VyLiBSdWxlcyBhcmUgYWN0aXZlIGJ1dCBub3Qgc2F2ZWQgcGVy
c2lzdGVudGx5LiIKICBmaQp9Cgpmb3J3YXJkZXJfcmVtb3ZlX2Zsb3coKSB7CiAgbG9jYWwgc2F2
ZV9yZW1vdmUKCiAgZm9yd2FyZGVyX3JlbW92ZV9hbGxfY3VzdG9tX3J1bGVzCiAgZWNobwogIHJl
YWQgLXJwICJTYXZlIHJlbW92YWwgcGVyc2lzdGVudGx5PyBbeS9OXTogIiBzYXZlX3JlbW92ZQog
IHNhdmVfcmVtb3ZlPSIke3NhdmVfcmVtb3ZlOi1OfSIKCiAgaWYgW1sgIiRzYXZlX3JlbW92ZSIg
PX4gXltZeV0kIF1dOyB0aGVuCiAgICBmb3J3YXJkZXJfc2F2ZV9wZXJzaXN0ZW50CiAgZmkKCiAg
Z3JlZW4gIlJlbW92YWwgY29tcGxldGUuIgp9Cgpmb3J3YXJkZXJfc2hvd19ydWxlcygpIHsKICBt
ZW51X2hlYWRlciAiRm9yd2FyZGVyIFN0YXR1cyIKCiAgaWYgISBjb21tYW5kIC12IGlwdGFibGVz
ID4vZGV2L251bGwgMj4mMTsgdGhlbgogICAgeWVsbG93ICJpcHRhYmxlcyBub3QgZm91bmQgb24g
dGhpcyBzZXJ2ZXIuIgogICAgcmV0dXJuIDAKICBmaQoKICBlY2hvCiAgeWVsbG93ICJOQVQgcnVs
ZXM6IgogIGlwdGFibGVzIC10IG5hdCAtUyB8IGdyZXAgIiRGV0RfVEFHIiB8fCB5ZWxsb3cgIk5v
IEZvcndhcmRlciBOQVQgcnVsZXMgZm91bmQuIgoKICBlY2hvCiAgeWVsbG93ICJGaWx0ZXIgcnVs
ZXM6IgogIGlwdGFibGVzIC1TIHwgZ3JlcCAiJEZXRF9UQUciIHx8IHllbGxvdyAiTm8gRm9yd2Fy
ZGVyIGZpbHRlciBydWxlcyBmb3VuZC4iCgogIGVjaG8KICB5ZWxsb3cgIk1hbmdsZSBydWxlczoi
CiAgaXB0YWJsZXMgLXQgbWFuZ2xlIC1TIHwgZ3JlcCAiJEZXRF9UQUciIHx8IHllbGxvdyAiTm8g
Rm9yd2FyZGVyIG1hbmdsZSBydWxlcyBmb3VuZC4iCgogIGVjaG8KICB5ZWxsb3cgIktlcm5lbCBm
b3J3YXJkaW5nOiIKICBzeXNjdGwgbmV0LmlwdjQuaXBfZm9yd2FyZCAyPi9kZXYvbnVsbCB8fCB0
cnVlCn0KCmZvcndhcmRlcl9hZGRfZmxvdygpIHsKICBsb2NhbCBkZWZhdWx0X2lmYWNlCiAgbG9j
YWwgZGVmYXVsdF9pcAogIGxvY2FsIGRlc3RfaXAKICBsb2NhbCBwb3J0CiAgbG9jYWwgZG9fdGNw
CiAgbG9jYWwgZG9fdWRwCiAgbG9jYWwgdXNlX3NuYXQKICBsb2NhbCBtYXNrX3B1YmxpY19pcD0i
IgogIGxvY2FsIG1ha2VfcGVyc2lzdGVudAogIGxvY2FsIGZvcmNlX21zcwoKICBmb3J3YXJkZXJf
cHJlcGFyZQoKICBkZWZhdWx0X2lmYWNlPSIkKGZvcndhcmRlcl9kZWZhdWx0X2lmYWNlIHx8IHRy
dWUpIgogIGRlZmF1bHRfaXA9IiQoZm9yd2FyZGVyX2RlZmF1bHRfaXAgfHwgdHJ1ZSkiCgogIGVj
aG8KICByZWFkIC1ycCAiRW50ZXIgZGVzdGluYXRpb24gc2VydmVyIElQLCBleGFtcGxlIDEuMS4x
LjE6ICIgZGVzdF9pcAogIHJlYWQgLXJwICJFbnRlciBpbmJvdW5kIHBvcnQsIGV4YW1wbGUgOTA5
MDogIiBwb3J0CgogIGlmIFtbIC16ICIkZGVzdF9pcCIgXV07IHRoZW4KICAgIHJlZCAiRGVzdGlu
YXRpb24gSVAgY2Fubm90IGJlIGVtcHR5LiIKICAgIHJldHVybiAxCiAgZmkKCiAgaWYgW1sgIiRk
ZXN0X2lwIiA9fiBbWzpzcGFjZTpdXSBdXTsgdGhlbgogICAgcmVkICJEZXN0aW5hdGlvbiBJUCBj
YW5ub3QgY29udGFpbiBzcGFjZXMuIgogICAgcmV0dXJuIDEKICBmaQoKICBpZiAhIGZvcndhcmRl
cl92YWxpZF9wb3J0ICIkcG9ydCI7IHRoZW4KICAgIHJlZCAiSW52YWxpZCBwb3J0OiAkcG9ydCIK
ICAgIHJldHVybiAxCiAgZmkKCiAgZWNobwogIHJlYWQgLXJwICJJbmNsdWRlIFRDUCBydWxlcz8g
W1kvbl06ICIgZG9fdGNwCiAgZG9fdGNwPSIke2RvX3RjcDotWX0iCgogIHJlYWQgLXJwICJJbmNs
dWRlIFVEUCBydWxlcz8gW3kvTl06ICIgZG9fdWRwCiAgZG9fdWRwPSIke2RvX3VkcDotTn0iCgog
IGlmIFtbICEgIiRkb190Y3AiID1+IF5bWXldJCAmJiAhICIkZG9fdWRwIiA9fiBeW1l5XSQgXV07
IHRoZW4KICAgIHJlZCAiWW91IG11c3QgZW5hYmxlIFRDUCBvciBVRFAuIgogICAgcmV0dXJuIDEK
ICBmaQoKICBlY2hvCiAgZWNobyAiRGV0ZWN0ZWQgZGVmYXVsdCBpbnRlcmZhY2U6ICR7ZGVmYXVs
dF9pZmFjZTotdW5rbm93bn0iCiAgZWNobyAiRGV0ZWN0ZWQgbG9jYWwvc291cmNlIElQOiAgICR7
ZGVmYXVsdF9pcDotdW5rbm93bn0iCiAgZWNobwogIHJlYWQgLXJwICJVc2UgZml4ZWQgU05BVCBz
b3VyY2UgSVA/IFtZL25dOiAiIHVzZV9zbmF0CiAgdXNlX3NuYXQ9IiR7dXNlX3NuYXQ6LVl9IgoK
ICBpZiBbWyAiJHVzZV9zbmF0IiA9fiBeW1l5XSQgXV07IHRoZW4KICAgIHJlYWQgLXJwICJFbnRl
ciB0aGlzIG1hc2svZnJvbnQgc2VydmVyIHB1YmxpYyBJUCBbJHtkZWZhdWx0X2lwOi1tYW51YWx9
XTogIiBtYXNrX3B1YmxpY19pcAogICAgbWFza19wdWJsaWNfaXA9IiR7bWFza19wdWJsaWNfaXA6
LSR7ZGVmYXVsdF9pcDotfX0iCgogICAgaWYgW1sgLXogIiRtYXNrX3B1YmxpY19pcCIgXV07IHRo
ZW4KICAgICAgcmVkICJTTkFUIHNvdXJjZSBJUCBjYW5ub3QgYmUgZW1wdHkuIFJlLXJ1biBhbmQg
ZW50ZXIgeW91ciBtYXNrIHNlcnZlciBwdWJsaWMgSVAuIgogICAgICByZXR1cm4gMQogICAgZmkK
CiAgICBpZiBbWyAiJG1hc2tfcHVibGljX2lwIiA9fiBbWzpzcGFjZTpdXSBdXTsgdGhlbgogICAg
ICByZWQgIlNOQVQgc291cmNlIElQIGNhbm5vdCBjb250YWluIHNwYWNlcy4iCiAgICAgIHJldHVy
biAxCiAgICBmaQogIGVsc2UKICAgIHllbGxvdyAiVXNpbmcgTUFTUVVFUkFERSBmYWxsYmFjay4g
U05BVCBpcyBmYXN0ZXIgaWYgeW91ciBzZXJ2ZXIgaGFzIGEgZml4ZWQgcHVibGljIElQLiIKICBm
aQoKICBlY2hvCiAgcmVhZCAtcnAgIk1ha2UgaXB0YWJsZXMgcnVsZXMgcGVyc2lzdGVudD8gW3kv
Tl06ICIgbWFrZV9wZXJzaXN0ZW50CiAgbWFrZV9wZXJzaXN0ZW50PSIke21ha2VfcGVyc2lzdGVu
dDotTn0iCgogIGVjaG8KICByZWFkIC1ycCAiRm9yY2UgVENQIE1TUyB0byAxMzYwIGluc3RlYWQg
b2YgYXV0byBjbGFtcD8gW3kvTl06ICIgZm9yY2VfbXNzCiAgZm9yY2VfbXNzPSIke2ZvcmNlX21z
czotTn0iCgogIGZvcndhcmRlcl90dW5lX2tlcm5lbF9mYXN0X25hdAogIGZvcndhcmRlcl9zZXR1
cF9jdXN0b21fY2hhaW5zCgogIHllbGxvdyAiQWRkaW5nIGZhc3QgZm9yd2FyZGluZyBydWxlcy4u
LiIKCiAgaWYgW1sgIiRkb190Y3AiID1+IF5bWXldJCBdXTsgdGhlbgogICAgZm9yd2FyZGVyX2Fk
ZF9mb3J3YXJkX3J1bGVzICIkZGVzdF9pcCIgIiRwb3J0IiB0Y3AgIiR1c2Vfc25hdCIgIiRtYXNr
X3B1YmxpY19pcCIKICAgIGZvcndhcmRlcl9zZXR1cF9tc3NfcnVsZSAiJGZvcmNlX21zcyIKICBm
aQoKICBpZiBbWyAiJGRvX3VkcCIgPX4gXltZeV0kIF1dOyB0aGVuCiAgICBmb3J3YXJkZXJfYWRk
X2ZvcndhcmRfcnVsZXMgIiRkZXN0X2lwIiAiJHBvcnQiIHVkcCAiJHVzZV9zbmF0IiAiJG1hc2tf
cHVibGljX2lwIgogIGZpCgogIGlmIGNvbW1hbmQgLXYgdWZ3ID4vZGV2L251bGwgMj4mMTsgdGhl
bgogICAgaWYgdWZ3IHN0YXR1cyB8IGdyZXAgLXFpICJTdGF0dXM6IGFjdGl2ZSI7IHRoZW4KICAg
ICAgeWVsbG93ICJVRlcgaXMgYWN0aXZlLiBBbGxvd2luZyBwb3J0ICRwb3J0Li4uIgogICAgICBb
WyAiJGRvX3RjcCIgPX4gXltZeV0kIF1dICYmIHVmdyBhbGxvdyAiJHBvcnQvdGNwIiB8fCB0cnVl
CiAgICAgIFtbICIkZG9fdWRwIiA9fiBeW1l5XSQgXV0gJiYgdWZ3IGFsbG93ICIkcG9ydC91ZHAi
IHx8IHRydWUKICAgIGZpCiAgZmkKCiAgaWYgW1sgIiRtYWtlX3BlcnNpc3RlbnQiID1+IF5bWXld
JCBdXTsgdGhlbgogICAgeWVsbG93ICJJbnN0YWxsaW5nL3NhdmluZyBwZXJzaXN0ZW50IGlwdGFi
bGVzIHN1cHBvcnQuLi4iCiAgICBmb3J3YXJkZXJfaW5zdGFsbF9wZXJzaXN0ZW50CiAgZWxzZQog
ICAgeWVsbG93ICJQZXJzaXN0ZW50IHJ1bGVzIHNraXBwZWQuIFJ1bGVzIHdpbGwgZGlzYXBwZWFy
IGFmdGVyIHJlYm9vdC4iCiAgZmkKCiAgZWNobwogIGdyZWVuICJEb25lLiIKICBlY2hvCiAgZWNo
byAiRm9yd2FyZGluZyBzdW1tYXJ5OiIKICBlY2hvICIgIEZyb250L21hc2sgc2VydmVyIHBvcnQ6
ICRwb3J0IgogIGVjaG8gIiAgRGVzdGluYXRpb246ICAgICAgICAgICAgJGRlc3RfaXA6JHBvcnQi
CiAgZWNobyAiICBEZWZhdWx0IGludGVyZmFjZTogICAgICAke2RlZmF1bHRfaWZhY2U6LXVua25v
d259IgoKICBpZiBbWyAiJHVzZV9zbmF0IiA9fiBeW1l5XSQgXV07IHRoZW4KICAgIGVjaG8gIiAg
TkFUIG1vZGU6ICAgICAgICAgICAgICAgU05BVCwgZmFzdGVyIgogICAgZWNobyAiICBTTkFUIHNv
dXJjZSBJUDogICAgICAgICAkbWFza19wdWJsaWNfaXAiCiAgZWxzZQogICAgZWNobyAiICBOQVQg
bW9kZTogICAgICAgICAgICAgICBNQVNRVUVSQURFLCBzbG93ZXIgZmFsbGJhY2siCiAgZmkKCiAg
W1sgIiRkb190Y3AiID1+IF5bWXldJCBdXSAmJiBlY2hvICIgIFRDUDogICAgICAgICAgICAgICAg
ICAgIGVuYWJsZWQiCiAgW1sgIiRkb191ZHAiID1+IF5bWXldJCBdXSAmJiBlY2hvICIgIFVEUDog
ICAgICAgICAgICAgICAgICAgIGVuYWJsZWQiCgogIGlmIFtbICIkZG9fdGNwIiA9fiBeW1l5XSQg
XV07IHRoZW4KICAgIFtbICIkZm9yY2VfbXNzIiA9fiBeW1l5XSQgXV0gJiYgZWNobyAiICBUQ1Ag
TVNTOiAgICAgICAgICAgICAgICBmb3JjZWQgMTM2MCIgfHwgZWNobyAiICBUQ1AgTVNTOiAgICAg
ICAgICAgICAgICBjbGFtcCB0byBQTVRVIgogIGZpCgogIGVjaG8KICBlY2hvICJDaGVjayBhY3Rp
dmUgY3VzdG9tIHJ1bGVzOiIKICBlY2hvICIgIGlwdGFibGVzIC10IG5hdCAtUyB8IGdyZXAgJyRG
V0RfVEFHJyIKICBlY2hvICIgIGlwdGFibGVzIC1TIHwgZ3JlcCAnJEZXRF9UQUcnIgogIGVjaG8g
IiAgaXB0YWJsZXMgLXQgbWFuZ2xlIC1TIHwgZ3JlcCAnJEZXRF9UQUcnIgogIGVjaG8KICBlY2hv
ICJSZW1vdmUgZXZlcnl0aGluZyBsYXRlcjoiCiAgZWNobyAiICBPcGVuIEZvcndhcmRlciBhbmQg
Y2hvb3NlIG9wdGlvbiAyIgogIGVjaG8KICBlY2hvICJTcGVlZCB0ZXN0IGJldHdlZW4gbWFzayBh
bmQgZGVzdGluYXRpb246IgogIGVjaG8gIiAgT24gZGVzdGluYXRpb246IGlwZXJmMyAtcyIKICBl
Y2hvICIgIE9uIG1hc2s6ICAgICAgICBpcGVyZjMgLWMgJGRlc3RfaXAgLVAgOCAtdCAzMCIKICBl
Y2hvCiAgZWNobyAiTGl2ZSB0cmFmZmljIGRlYnVnOiIKICBlY2hvICIgIHRjcGR1bXAgLW5pIGFu
eSBwb3J0ICRwb3J0IgogIGVjaG8gIiAgd2F0Y2ggLW4xICdjYXQgL3Byb2Mvc3lzL25ldC9uZXRm
aWx0ZXIvbmZfY29ubnRyYWNrX2NvdW50OyBjYXQgL3Byb2Mvc3lzL25ldC9uZXRmaWx0ZXIvbmZf
Y29ubnRyYWNrX21heCciCiAgZWNobwogIGVjaG8gIlVzZXJzIHNob3VsZCBjb25uZWN0IHRvIHRo
aXMgZnJvbnQvbWFzayBzZXJ2ZXIgSVAgb24gcG9ydCAkcG9ydC4iCiAgZWNobwogIGVjaG8gIj09
PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09
PSIKICBlY2hvICJJTVBPUlRBTlQgTk9URVMgRk9SIERFU1RJTkFUSU9OIFNFUlZFUiIKICBlY2hv
ICI9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09
PT09PT0iCiAgZWNobwogIGVjaG8gIk9uIHRoZSBkZXN0aW5hdGlvbiBzZXJ2ZXIsIGFsbG93IHRo
aXMgbWFzay9mcm9udCBzZXJ2ZXIgSVA6IgogIGVjaG8KICBlY2hvICJGb3IgVENQOiIKICBlY2hv
ICIgIGlwdGFibGVzIC1BIElOUFVUIC1wIHRjcCAtcyAke21hc2tfcHVibGljX2lwOi1NQVNLX1NF
UlZFUl9JUH0gLS1kcG9ydCAkcG9ydCAtaiBBQ0NFUFQiCiAgZWNobwogIGVjaG8gIkZvciBVRFAg
dG9vOiIKICBlY2hvICIgIGlwdGFibGVzIC1BIElOUFVUIC1wIHVkcCAtcyAke21hc2tfcHVibGlj
X2lwOi1NQVNLX1NFUlZFUl9JUH0gLS1kcG9ydCAkcG9ydCAtaiBBQ0NFUFQiCiAgZWNobwogIGVj
aG8gIklmIHlvdSB1c2UgYSBmaXJld2FsbC9zZWN1cml0eSBncm91cCwgb3BlbiBwb3J0ICRwb3J0
IGZyb20gdGhlIG1hc2sgc2VydmVyIElQLiIKICBlY2hvICI9PT09PT09PT09PT09PT09PT09PT09
PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0iCn0KCmZvcndhcmRlcl9tZW51
KCkgewogIG1lbnVfaGVhZGVyICJGb3J3YXJkZXIiCiAgbWVudV9zZWN0aW9uICJGYXN0IElQIE1h
c2sgLyBQb3J0IEZvcndhcmQgTWFuYWdlciIKICBtZW51X29wdGlvbiAiMSIgIkFkZCBmb3J3YXJk
aW5nIHJ1bGVzIgogIG1lbnVfb3B0aW9uICIyIiAiUmVtb3ZlIEFMTCBGb3J3YXJkZXIgcnVsZXMi
CiAgbWVudV9vcHRpb24gIjMiICJTaG93IEZvcndhcmRlciBydWxlcyIKICBlY2hvCiAgbWVudV9v
cHRpb24gIjAiICJCYWNrIgogIGVjaG8KICByZWFkIC1ycCAiQ2hvb3NlOiAiIGZjaG9pY2UKCiAg
Y2FzZSAiJGZjaG9pY2UiIGluCiAgICAxKSBmb3J3YXJkZXJfYWRkX2Zsb3cgOzsKICAgIDIpIGZv
cndhcmRlcl9yZW1vdmVfZmxvdyA7OwogICAgMykgZm9yd2FyZGVyX3Nob3dfcnVsZXMgOzsKICAg
IDApIG1lbnUgOzsKICAgICopIHJlZCAiSW52YWxpZCBvcHRpb24uIiA7OwogIGVzYWMKfQoKbmV3
X3NzaF9wb3J0KCkgewogIGxvY2FsIHNzaGRfY29uZmlnPSIvZXRjL3NzaC9zc2hkX2NvbmZpZyIK
ICBsb2NhbCBuZXdfcG9ydAogIGxvY2FsIGJhY2t1cAogIGxvY2FsIHNzaF9zZXJ2aWNlX3JlYWwK
CiAgbWVudV9oZWFkZXIgIk5ldyBTU0ggUG9ydCIKCiAgcmVhZCAtcnAgIlNTSCBwb3J0IHRvIGFk
ZCBbODQ0M106ICIgbmV3X3BvcnQKICBuZXdfcG9ydD0iJHtuZXdfcG9ydDotODQ0M30iCgogIGlm
ICEgW1sgIiRuZXdfcG9ydCIgPX4gXlswLTldKyQgXV0gfHwgKCggbmV3X3BvcnQgPCAxIHx8IG5l
d19wb3J0ID4gNjU1MzUgKSk7IHRoZW4KICAgIHJlZCAiSW52YWxpZCBwb3J0LiBFbnRlciBhIG51
bWJlciBmcm9tIDEgdG8gNjU1MzUuIgogICAgcmV0dXJuIDEKICBmaQoKICBpZiBbWyAhIC1mICIk
c3NoZF9jb25maWciIF1dOyB0aGVuCiAgICByZWQgIkVycm9yOiAke3NzaGRfY29uZmlnfSBub3Qg
Zm91bmQuIgogICAgcmV0dXJuIDEKICBmaQoKICBiYWNrdXA9IiR7c3NoZF9jb25maWd9LmJhay4k
KGRhdGUgKyVGXyVIJU0lUykiCiAgY3AgLWEgIiRzc2hkX2NvbmZpZyIgIiRiYWNrdXAiCiAgZ3Jl
ZW4gIkJhY2t1cCBjcmVhdGVkOiAke2JhY2t1cH0iCgogIGlmIGdyZXAgLUVxICdeW1s6c3BhY2U6
XV0qI1tbOnNwYWNlOl1dKlBvcnRbWzpzcGFjZTpdXSsyMltbOnNwYWNlOl1dKiQnICIkc3NoZF9j
b25maWciOyB0aGVuCiAgICBzZWQgLUVpICdzL15bWzpzcGFjZTpdXSojW1s6c3BhY2U6XV0qUG9y
dFtbOnNwYWNlOl1dKzIyW1s6c3BhY2U6XV0qJC9Qb3J0IDIyLycgIiRzc2hkX2NvbmZpZyIKICBl
bGlmICEgZ3JlcCAtRXEgJ15bWzpzcGFjZTpdXSpQb3J0W1s6c3BhY2U6XV0rMjJbWzpzcGFjZTpd
XSokJyAiJHNzaGRfY29uZmlnIjsgdGhlbgogICAgZWNobyAiUG9ydCAyMiIgPj4gIiRzc2hkX2Nv
bmZpZyIKICBmaQoKICBpZiAhIGdyZXAgLUVxICJeW1s6c3BhY2U6XV0qUG9ydFtbOnNwYWNlOl1d
KyR7bmV3X3BvcnR9W1s6c3BhY2U6XV0qJCIgIiRzc2hkX2NvbmZpZyI7IHRoZW4KICAgIGVjaG8g
IlBvcnQgJHtuZXdfcG9ydH0iID4+ICIkc3NoZF9jb25maWciCiAgZmkKCiAgaWYgY29tbWFuZCAt
diBzc2hkID4vZGV2L251bGwgMj4mMTsgdGhlbgogICAgaWYgISBzc2hkIC10IC1mICIkc3NoZF9j
b25maWciOyB0aGVuCiAgICAgIHJlZCAic3NoZCBjb25maWcgdGVzdCBmYWlsZWQuIFJlc3Rvcmlu
ZyBiYWNrdXAuLi4iCiAgICAgIGNwIC1hICIkYmFja3VwIiAiJHNzaGRfY29uZmlnIgogICAgICBy
ZXR1cm4gMQogICAgZmkKICBlbHNlCiAgICB5ZWxsb3cgIldhcm5pbmc6IHNzaGQgbm90IGZvdW5k
IGluIFBBVEg7IHNraXBwaW5nIGNvbmZpZyB2YWxpZGF0aW9uLiIKICBmaQoKICBpZiBjb21tYW5k
IC12IHVmdyA+L2Rldi9udWxsIDI+JjE7IHRoZW4KICAgIHVmdyBhbGxvdyAiJHtuZXdfcG9ydH0v
dGNwIiB8fCB0cnVlCgogICAgaWYgdWZ3IHN0YXR1cyB8IGdyZXAgLXFpICJTdGF0dXM6IGluYWN0
aXZlIjsgdGhlbgogICAgICB5ZWxsb3cgIkVuYWJsaW5nIFVGVy4uLiIKICAgICAgdWZ3IC0tZm9y
Y2UgZW5hYmxlIHx8IHRydWUKICAgIGZpCiAgZWxzZQogICAgeWVsbG93ICJOb3RlOiB1Zncgbm90
IGluc3RhbGxlZDsgc2tpcHBpbmcgZmlyZXdhbGwgcnVsZS4iCiAgZmkKCiAgc3lzdGVtY3RsIGRp
c2FibGUgLS1ub3cgc3NoLnNvY2tldCA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQoKICBzc2hfc2Vy
dmljZV9yZWFsPSIkKGRldGVjdF9zc2hfc2VydmljZSkiCiAgc3lzdGVtY3RsIGVuYWJsZSAtLW5v
dyAiJHNzaF9zZXJ2aWNlX3JlYWwiID4vZGV2L251bGwgMj4mMSB8fCBcCiAgICBzeXN0ZW1jdGwg
ZW5hYmxlIC0tbm93IHNzaC5zZXJ2aWNlID4vZGV2L251bGwgMj4mMSB8fCBcCiAgICBzeXN0ZW1j
dGwgZW5hYmxlIC0tbm93IHNzaGQuc2VydmljZSA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQoKICBp
ZiBzeXN0ZW1jdGwgcmVzdGFydCAiJHNzaF9zZXJ2aWNlX3JlYWwiIHx8IHN5c3RlbWN0bCByZXN0
YXJ0IHNzaC5zZXJ2aWNlIHx8IHN5c3RlbWN0bCByZXN0YXJ0IHNzaGQuc2VydmljZTsgdGhlbgog
ICAgZ3JlZW4gIkRvbmUuIFRyeSBpbiBhIE5FVyB0ZXJtaW5hbDogc3NoIC1wICR7bmV3X3BvcnR9
IDx1c2VyPkA8c2VydmVyX2lwPiIKICBlbHNlCiAgICByZWQgIkZhaWxlZCB0byByZXN0YXJ0IFNT
SCBzZXJ2aWNlLiBSZXN0b3JpbmcgYmFja3VwLi4uIgogICAgY3AgLWEgIiRiYWNrdXAiICIkc3No
ZF9jb25maWciCiAgICByZXR1cm4gMQogIGZpCn0KCmVuYWJsZV9yb290KCkgewogIGxvY2FsIHNz
aGRfY29uZmlnPSIvZXRjL3NzaC9zc2hkX2NvbmZpZyIKICBsb2NhbCBzc2hfc2VydmljZV9yZWFs
CgogIGJsdWUgIj09PSBFbmFibGUgUm9vdCA9PT0iCgogIGlmIFtbICEgLWYgIiRzc2hkX2NvbmZp
ZyIgXV07IHRoZW4KICAgIHJlZCAiRXJyb3I6ICR7c3NoZF9jb25maWd9IG5vdCBmb3VuZC4iCiAg
ICByZXR1cm4gMQogIGZpCgogIHNlZCAtaSAncy8jUGVybWl0Um9vdExvZ2luIHByb2hpYml0LXBh
c3N3b3JkL1Blcm1pdFJvb3RMb2dpbiB5ZXMvJyAiJHNzaGRfY29uZmlnIgoKICBpZiAhIGdyZXAg
LUVxICdeW1s6c3BhY2U6XV0qUGVybWl0Um9vdExvZ2luW1s6c3BhY2U6XV0reWVzW1s6c3BhY2U6
XV0qJCcgIiRzc2hkX2NvbmZpZyI7IHRoZW4KICAgIGVjaG8gIlBlcm1pdFJvb3RMb2dpbiB5ZXMi
ID4+ICIkc3NoZF9jb25maWciCiAgZmkKCiAgc3NoX3NlcnZpY2VfcmVhbD0iJChkZXRlY3Rfc3No
X3NlcnZpY2UpIgogIHN5c3RlbWN0bCByZXN0YXJ0ICIkc3NoX3NlcnZpY2VfcmVhbCIgfHwgc3lz
dGVtY3RsIHJlc3RhcnQgc3NoIHx8IHN5c3RlbWN0bCByZXN0YXJ0IHNzaGQKICBwYXNzd2QKfQoK
c2hvd19zdGF0dXMoKSB7CiAgYmx1ZSAiPT09IFN0YXR1cyAvIEluZGljYXRvciA9PT0iCgogIGVj
aG8KICBlY2hvICJTU0ggcmV2ZXJzZSB0dW5uZWw6IgogIGlmIHN5c3RlbWN0bCBsaXN0LXVuaXQt
ZmlsZXMgfCBncmVwIC1xICJeJHtTU0hfU0VSVklDRX0iOyB0aGVuCiAgICBpZiBzeXN0ZW1jdGwg
aXMtYWN0aXZlIC0tcXVpZXQgIiRTU0hfU0VSVklDRSI7IHRoZW4gZ3JlZW4gIkFDVElWRSI7IGVs
c2UgcmVkICJOT1QgQUNUSVZFIjsgZmkKICAgIHN5c3RlbWN0bCAtLW5vLXBhZ2VyIC0tZnVsbCBz
dGF0dXMgIiRTU0hfU0VSVklDRSIgfHwgdHJ1ZQogIGVsc2UKICAgIHllbGxvdyAiTm90IGluc3Rh
bGxlZCBvbiB0aGlzIHNlcnZlci4iCiAgZmkKCiAgZWNobwogIGVjaG8gIlRDUCByZXZlcnNlIHR1
bm5lbDoiCiAgc3RhdHVzX3RjcAp9CgpyZW1vdmVfdHVubmVsKCkgewogIGJsdWUgIj09PSBSZW1v
dmUgU2NyaXB0IFR1bm5lbHMgPT09IgoKICBzeXN0ZW1jdGwgZGlzYWJsZSAtLW5vdyAiJFNTSF9T
RVJWSUNFIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQogIHN5c3RlbWN0bCBkaXNhYmxlIC0tbm93
ICIkVENQX0lSQU5fU0VSVklDRSIgPi9kZXYvbnVsbCAyPiYxIHx8IHRydWUKICBzeXN0ZW1jdGwg
ZGlzYWJsZSAtLW5vdyAiJFRDUF9GT1JFSUdOX1NFUlZJQ0UiID4vZGV2L251bGwgMj4mMSB8fCB0
cnVlCgogIHJtIC1mICIvZXRjL3N5c3RlbWQvc3lzdGVtLyR7U1NIX1NFUlZJQ0V9IiAiJFNTSF9S
VU4iICIkU1NIX0NPTkZJRyIKICBybSAtZiAiL2V0Yy9zeXN0ZW1kL3N5c3RlbS8ke1RDUF9JUkFO
X1NFUlZJQ0V9IiAiL2V0Yy9zeXN0ZW1kL3N5c3RlbS8ke1RDUF9GT1JFSUdOX1NFUlZJQ0V9Igog
IHJtIC1mICIkVENQX0lSQU5fQ09ORklHIiAiJFRDUF9GT1JFSUdOX0NPTkZJRyIgIiRUQ1BfUFki
CiAgcm0gLWYgIiRTU0hfS0VZIiAiJHtTU0hfS0VZfS5wdWIiCgogIHN5c3RlbWN0bCBkYWVtb24t
cmVsb2FkCiAgc3lzdGVtY3RsIHJlc2V0LWZhaWxlZCAiJFNTSF9TRVJWSUNFIiAiJFRDUF9JUkFO
X1NFUlZJQ0UiICIkVENQX0ZPUkVJR05fU0VSVklDRSIgPi9kZXYvbnVsbCAyPiYxIHx8IHRydWUK
ICBmb3J3YXJkZXJfcmVtb3ZlX2FsbF9jdXN0b21fcnVsZXMKCiAgZ3JlZW4gIlJlbW92ZWQgYWxs
IHNjcmlwdC1tYW5hZ2VkIHR1bm5lbCBzZXJ2aWNlcywgY29uZmlncywgc2NyaXB0cywgZ2VuZXJh
dGVkIGtleXMsIGFuZCBGb3J3YXJkZXIgcnVsZXMuIgp9CgptZW51KCkgewogIG1lbnVfaGVhZGVy
ICJSZXZlcnNlIFR1bm5lbCBNYW5hZ2VyIgogIG1lbnVfc2VjdGlvbiAiVHVubmVsIFNldHVwIgog
IG1lbnVfb3B0aW9uICIxIiAiU1NIIHR1bm5lbCIKICBtZW51X29wdGlvbiAiMiIgIlRDUCByZXZl
cnNlIHR1bm5lbCBtZW51IgogIG1lbnVfb3B0aW9uICIzIiAiRm9yd2FyZGVyIgogIG1lbnVfc2Vj
dGlvbiAiTWFuYWdlIgogIG1lbnVfb3B0aW9uICI0IiAiU2hvdyB0dW5uZWwgc3RhdHVzIgogIG1l
bnVfb3B0aW9uICI1IiAiUmVzdGFydCBpbnN0YWxsZWQgdHVubmVscyIKICBtZW51X29wdGlvbiAi
NiIgIlJlbW92ZSBhbGwgc2NyaXB0IHR1bm5lbHMiCiAgbWVudV9zZWN0aW9uICJNb3JlIgogIG1l
bnVfb3B0aW9uICI3IiAiTmV3IFNTSCBQb3J0IgogIG1lbnVfb3B0aW9uICI4IiAiRW5hYmxlIFJv
b3QiCiAgZWNobwogIG1lbnVfb3B0aW9uICIwIiAiRXhpdCIKICBlY2hvCiAgcmVhZCAtcnAgIkNo
b29zZTogIiBjaG9pY2UKCiAgY2FzZSAiJGNob2ljZSIgaW4KICAgIDEpIHNzaF9yZXZlcnNlX3R1
bm5lbCA7OwogICAgMikgdGNwX3JldmVyc2VfdHVubmVsIDs7CiAgICAzKSBmb3J3YXJkZXJfbWVu
dSA7OwogICAgNCkgc2hvd19zdGF0dXMgOzsKICAgIDUpIHJlc3RhcnRfdHVubmVsIDs7CiAgICA2
KSByZW1vdmVfdHVubmVsIDs7CiAgICA3KSBuZXdfc3NoX3BvcnQgOzsKICAgIDgpIGVuYWJsZV9y
b290IDs7CiAgICAwKSBleGl0IDAgOzsKICAgICopIHJlZCAiSW52YWxpZCBvcHRpb24uIiA7Owog
IGVzYWMKfQoKbmVlZF9yb290Cm1lbnUK
__END_TUNNEL__
