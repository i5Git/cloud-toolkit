#!/usr/bin/env bash
set -euo pipefail

SSH_APP="reverse-vless-tunnel"
SSH_SERVICE="${SSH_APP}.service"
SSH_CONFIG="/etc/${SSH_APP}.conf"
SSH_RUN="/usr/local/bin/${SSH_APP}.sh"
SSH_KEY="/root/.ssh/${SSH_APP}_ed25519"

TCP_APP="tcp-reverse-tunnel"
TCP_PY="/usr/local/bin/${TCP_APP}.py"
TCP_IRAN_CONFIG="/etc/${TCP_APP}-iran.conf"
TCP_FOREIGN_CONFIG="/etc/${TCP_APP}-foreign.conf"
TCP_IRAN_SERVICE="${TCP_APP}-iran.service"
TCP_FOREIGN_SERVICE="${TCP_APP}-foreign.service"

FWD_TAG="MASKFWD"
FWD_SYSCTL_FILE="/etc/sysctl.d/99-mask-forward-fast.conf"
FWD_NAT_DNAT_CHAIN="${FWD_TAG}_DNAT"
FWD_NAT_SNAT_CHAIN="${FWD_TAG}_SNAT"
FWD_FILTER_CHAIN="${FWD_TAG}_FORWARD"
FWD_MANGLE_CHAIN="${FWD_TAG}_MSS"

green(){ echo -e "\033[32m$*\033[0m"; }
red(){ echo -e "\033[31m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }
blue(){ echo -e "\033[34m$*\033[0m"; }

menu_header() {
  clear || true
  echo
  blue "+------------------------------------------+"
  printf "\033[34m| %-40s |\033[0m\n" "$1"
  blue "+------------------------------------------+"
}

menu_section() {
  echo
  yellow "$1"
}

menu_option() {
  printf "  %2s) %s\n" "$1" "$2"
}

need_root() {
  [[ "${EUID}" -eq 0 ]] || { red "Run as root."; exit 1; }
}

install_packages() {
  apt-get update -y >/dev/null 2>&1 || true
  apt-get install -y openssh-client openssh-server iptables python3 >/dev/null 2>&1 || true
}

open_tcp_port() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1; then
    ufw allow "${port}/tcp" >/dev/null 2>&1 || true
  fi
  iptables -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || \
    iptables -I INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
}

detect_ssh_service() {
  if systemctl list-unit-files | grep -q '^ssh\.service'; then echo "ssh"
  elif systemctl list-unit-files | grep -q '^sshd\.service'; then echo "sshd"
  else echo "ssh"
  fi
}

set_sshd_option() {
  local key="$1"
  local value="$2"
  local file="/etc/ssh/sshd_config"

  if grep -Eq "^[#[:space:]]*${key}[[:space:]]+" "$file"; then
    sed -i -E "s|^[#[:space:]]*${key}[[:space:]].*|${key} ${value}|g" "$file"
  else
    echo "${key} ${value}" >> "$file"
  fi
}

install_tcp_python() {
  cat > "$TCP_PY" <<'PYEOF'
#!/usr/bin/env python3
import asyncio
import argparse
import socket
import sys
import time

BUFFER = 65536

def log(msg):
    print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}", flush=True)

def set_keepalive(writer):
    sock = writer.get_extra_info("socket")
    if sock:
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        except Exception:
            pass

async def pipe(reader, writer):
    try:
        while True:
            data = await reader.read(BUFFER)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
            await writer.wait_closed()
        except Exception:
            pass

async def bridge(a_reader, a_writer, b_reader, b_writer):
    set_keepalive(a_writer)
    set_keepalive(b_writer)

    t1 = asyncio.create_task(pipe(a_reader, b_writer))
    t2 = asyncio.create_task(pipe(b_reader, a_writer))

    done, pending = await asyncio.wait(
        [t1, t2],
        return_when=asyncio.FIRST_COMPLETED
    )

    for task in pending:
        task.cancel()

    for w in (a_writer, b_writer):
        try:
            w.close()
            await w.wait_closed()
        except Exception:
            pass

class ReverseServer:
    def __init__(self, public_host, public_port, control_host, control_port):
        self.public_host = public_host
        self.public_port = public_port
        self.control_host = control_host
        self.control_port = control_port
        self.idle = asyncio.Queue()

    async def handle_control(self, reader, writer):
        peer = writer.get_extra_info("peername")
        set_keepalive(writer)
        log(f"foreign connected to control: {peer}")
        await self.idle.put((reader, writer))

    async def get_control(self):
        while True:
            reader, writer = await self.idle.get()
            if writer.is_closing():
                continue
            try:
                writer.write(b"START\n")
                await writer.drain()
                return reader, writer
            except Exception:
                try:
                    writer.close()
                    await writer.wait_closed()
                except Exception:
                    pass

    async def handle_public(self, client_reader, client_writer):
        peer = client_writer.get_extra_info("peername")
        log(f"client connected: {peer}")

        try:
            control_reader, control_writer = await asyncio.wait_for(self.get_control(), timeout=10)
        except asyncio.TimeoutError:
            log("no foreign reverse connection available; closing client")
            try:
                client_writer.close()
                await client_writer.wait_closed()
            except Exception:
                pass
            return

        await bridge(client_reader, client_writer, control_reader, control_writer)
        log(f"client closed: {peer}")

    async def run(self):
        control_srv = await asyncio.start_server(
            self.handle_control,
            self.control_host,
            self.control_port,
            backlog=4096,
            limit=1024 * 1024
        )

        public_srv = await asyncio.start_server(
            self.handle_public,
            self.public_host,
            self.public_port,
            backlog=4096,
            limit=1024 * 1024
        )

        log(f"IRAN public listener: {self.public_host}:{self.public_port}")
        log(f"IRAN reverse control:  {self.control_host}:{self.control_port}")
        log("Waiting for foreign server reverse connections...")

        async with control_srv, public_srv:
            await asyncio.gather(
                control_srv.serve_forever(),
                public_srv.serve_forever()
            )

class ReverseClient:
    def __init__(self, iran_ip, control_port, target_host, target_port, workers):
        self.iran_ip = iran_ip
        self.control_port = control_port
        self.target_host = target_host
        self.target_port = target_port
        self.workers = workers

    async def worker(self, wid):
        while True:
            try:
                log(f"worker {wid}: connecting to Iran control {self.iran_ip}:{self.control_port}")
                ctrl_reader, ctrl_writer = await asyncio.open_connection(
                    self.iran_ip,
                    self.control_port,
                    limit=1024 * 1024
                )
                set_keepalive(ctrl_writer)

                line = await ctrl_reader.readline()
                if line.strip() != b"START":
                    raise RuntimeError("bad control command")

                log(f"worker {wid}: START received, connecting to local target {self.target_host}:{self.target_port}")
                target_reader, target_writer = await asyncio.open_connection(
                    self.target_host,
                    self.target_port,
                    limit=1024 * 1024
                )
                set_keepalive(target_writer)

                await bridge(ctrl_reader, ctrl_writer, target_reader, target_writer)
                log(f"worker {wid}: session closed")

            except Exception as e:
                log(f"worker {wid}: {e}; reconnecting soon")
                await asyncio.sleep(1)

    async def run(self):
        log(f"FOREIGN target: {self.target_host}:{self.target_port}")
        log(f"Connecting reverse pool to Iran: {self.iran_ip}:{self.control_port}")
        log(f"Workers: {self.workers}")
        tasks = [asyncio.create_task(self.worker(i + 1)) for i in range(self.workers)]
        await asyncio.gather(*tasks)

async def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="mode", required=True)

    s = sub.add_parser("server")
    s.add_argument("--public-host", default="0.0.0.0")
    s.add_argument("--public-port", type=int, required=True)
    s.add_argument("--control-host", default="0.0.0.0")
    s.add_argument("--control-port", type=int, required=True)

    c = sub.add_parser("client")
    c.add_argument("--iran-ip", required=True)
    c.add_argument("--control-port", type=int, required=True)
    c.add_argument("--target-host", default="127.0.0.1")
    c.add_argument("--target-port", type=int, required=True)
    c.add_argument("--workers", type=int, default=128)

    args = p.parse_args()

    if args.mode == "server":
        await ReverseServer(
            args.public_host,
            args.public_port,
            args.control_host,
            args.control_port
        ).run()
    else:
        await ReverseClient(
            args.iran_ip,
            args.control_port,
            args.target_host,
            args.target_port,
            args.workers
        ).run()

if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(0)
PYEOF

  chmod +x "$TCP_PY"
}

setup_iran_ssh() {
  blue "=== SSH Reverse Tunnel: Iran setup ==="
  install_packages

  read -rp "Iran public listen port for clients [9090]: " IRAN_PUBLIC_PORT
  IRAN_PUBLIC_PORT="${IRAN_PUBLIC_PORT:-9090}"

  echo
  yellow "Paste the FOREIGN server public key here."
  yellow "Leave empty if you want to add it later."
  read -rp "Foreign public key: " FOREIGN_PUBKEY

  mkdir -p /root/.ssh
  chmod 700 /root/.ssh
  touch /root/.ssh/authorized_keys
  chmod 600 /root/.ssh/authorized_keys

  if [[ -n "${FOREIGN_PUBKEY}" ]]; then
    grep -qxF "${FOREIGN_PUBKEY}" /root/.ssh/authorized_keys || echo "${FOREIGN_PUBKEY}" >> /root/.ssh/authorized_keys
    green "Key added."
  fi

  cp /etc/ssh/sshd_config "/etc/ssh/sshd_config.bak.${SSH_APP}.$(date +%F-%H%M%S)"

  set_sshd_option "PubkeyAuthentication" "yes"
  set_sshd_option "AllowTcpForwarding" "yes"
  set_sshd_option "GatewayPorts" "clientspecified"

  read -rp "Allow root SSH login? Needed if foreign connects as root. [y/N]: " ALLOW_ROOT
  if [[ "${ALLOW_ROOT,,}" == "y" || "${ALLOW_ROOT,,}" == "yes" ]]; then
    set_sshd_option "PermitRootLogin" "yes"
  fi

  SSH_SERVICE_REAL="$(detect_ssh_service)"
  systemctl restart "$SSH_SERVICE_REAL" || systemctl restart sshd || systemctl restart ssh

  open_tcp_port "$IRAN_PUBLIC_PORT"
  green "Iran SSH reverse side ready."
}

setup_foreign_ssh() {
  blue "=== SSH Reverse Tunnel: Foreign setup ==="
  install_packages

  read -rp "Iran IP: " IRAN_IP
  read -rp "Iran SSH user [root]: " IRAN_SSH_USER
  IRAN_SSH_USER="${IRAN_SSH_USER:-root}"

  read -rp "Iran SSH port [8443]: " IRAN_SSH_PORT
  IRAN_SSH_PORT="${IRAN_SSH_PORT:-8443}"

  read -rp "Iran public port clients connect to [9090]: " IRAN_PUBLIC_PORT
  IRAN_PUBLIC_PORT="${IRAN_PUBLIC_PORT:-9090}"

  read -rp "Foreign VLESS inbound host [127.0.0.1]: " FOREIGN_VLESS_HOST
  FOREIGN_VLESS_HOST="${FOREIGN_VLESS_HOST:-127.0.0.1}"

  read -rp "Foreign VLESS inbound port [9090]: " FOREIGN_VLESS_PORT
  FOREIGN_VLESS_PORT="${FOREIGN_VLESS_PORT:-9090}"

  read -rp "Bind on Iran public IP [0.0.0.0]: " IRAN_BIND
  IRAN_BIND="${IRAN_BIND:-0.0.0.0}"

  mkdir -p /root/.ssh
  chmod 700 /root/.ssh

  if [[ ! -f "$SSH_KEY" ]]; then
    ssh-keygen -t ed25519 -f "$SSH_KEY" -N "" -C "${SSH_APP}@$(hostname)" >/dev/null
  fi

  echo
  yellow "COPY THIS PUBLIC KEY and add it on the IRAN server using option 1:"
  cat "${SSH_KEY}.pub"
  echo

  read -rp "Did you already add this key on Iran? [y/N]: " KEY_ADDED

  cat > "$SSH_CONFIG" <<CONF
IRAN_IP="${IRAN_IP}"
IRAN_SSH_USER="${IRAN_SSH_USER}"
IRAN_SSH_PORT="${IRAN_SSH_PORT}"
IRAN_BIND="${IRAN_BIND}"
IRAN_PUBLIC_PORT="${IRAN_PUBLIC_PORT}"
FOREIGN_VLESS_HOST="${FOREIGN_VLESS_HOST}"
FOREIGN_VLESS_PORT="${FOREIGN_VLESS_PORT}"
KEY_FILE="${SSH_KEY}"
CONF

  cat > "$SSH_RUN" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
source /etc/reverse-vless-tunnel.conf

while true; do
  echo "[+] SSH reverse tunnel starting:"
  echo "    ${IRAN_IP}:${IRAN_PUBLIC_PORT} -> ${FOREIGN_VLESS_HOST}:${FOREIGN_VLESS_PORT}"
  ssh \
    -N \
    -T \
    -i "$KEY_FILE" \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=15 \
    -o ServerAliveCountMax=3 \
    -o TCPKeepAlive=yes \
    -o StrictHostKeyChecking=accept-new \
    -p "$IRAN_SSH_PORT" \
    -R "${IRAN_BIND}:${IRAN_PUBLIC_PORT}:${FOREIGN_VLESS_HOST}:${FOREIGN_VLESS_PORT}" \
    "${IRAN_SSH_USER}@${IRAN_IP}"

  echo "[!] SSH tunnel died. Restarting in 3 seconds..."
  sleep 3
done
SCRIPT

  chmod +x "$SSH_RUN"

  cat > "/etc/systemd/system/${SSH_SERVICE}" <<SERVICE
[Unit]
Description=Reverse SSH Tunnel for VLESS
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${SSH_RUN}
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
SERVICE

  systemctl daemon-reload
  systemctl enable --now "$SSH_SERVICE"

  green "SSH reverse tunnel foreign side installed."
  systemctl --no-pager --full status "$SSH_SERVICE" || true
}

ssh_reverse_tunnel() {
  menu_header "SSH Tunnel"
  menu_section "Setup"
  menu_option "1" "Setup IRAN server"
  menu_option "2" "Setup FOREIGN server"
  echo
  menu_option "0" "Back"
  echo
  read -rp "Choose: " schoice

  case "$schoice" in
    1) setup_iran_ssh ;;
    2) setup_foreign_ssh ;;
    0) menu ;;
    *) red "Invalid option." ;;
  esac
}

tcp_reverse_tunnel() {
  menu_header "TCP Reverse Tunnel"
  menu_section "Setup"
  menu_option "1" "Setup IRAN side"
  menu_option "2" "Setup FOREIGN side"
  menu_section "Manage"
  menu_option "3" "Restart TCP tunnel"
  menu_option "4" "Show TCP status"
  echo
  menu_option "0" "Back"
  echo
  read -rp "Choose: " tchoice

  case "$tchoice" in
    1) setup_tcp_iran ;;
    2) setup_tcp_foreign ;;
    3) restart_tcp ;;
    4) status_tcp ;;
    0) menu ;;
    *) red "Invalid option." ;;
  esac
}

setup_tcp_iran() {
  blue "=== TCP Reverse Tunnel: Iran side ==="
  install_packages
  install_tcp_python

  read -rp "Iran public port clients connect to [9090]: " PUBLIC_PORT
  PUBLIC_PORT="${PUBLIC_PORT:-9090}"

  read -rp "Iran reverse control port for foreign to connect [39000]: " CONTROL_PORT
  CONTROL_PORT="${CONTROL_PORT:-39000}"

  read -rp "Public bind IP [0.0.0.0]: " PUBLIC_HOST
  PUBLIC_HOST="${PUBLIC_HOST:-0.0.0.0}"

  read -rp "Control bind IP [0.0.0.0]: " CONTROL_HOST
  CONTROL_HOST="${CONTROL_HOST:-0.0.0.0}"

  cat > "$TCP_IRAN_CONFIG" <<CONF
PUBLIC_HOST="${PUBLIC_HOST}"
PUBLIC_PORT="${PUBLIC_PORT}"
CONTROL_HOST="${CONTROL_HOST}"
CONTROL_PORT="${CONTROL_PORT}"
CONF

  cat > "/etc/systemd/system/${TCP_IRAN_SERVICE}" <<SERVICE
[Unit]
Description=TCP Reverse Tunnel Iran Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${TCP_IRAN_CONFIG}
ExecStart=${TCP_PY} server --public-host \${PUBLIC_HOST} --public-port \${PUBLIC_PORT} --control-host \${CONTROL_HOST} --control-port \${CONTROL_PORT}
Restart=always
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
SERVICE

  open_tcp_port "$PUBLIC_PORT"
  open_tcp_port "$CONTROL_PORT"

  systemctl daemon-reload
  systemctl enable --now "$TCP_IRAN_SERVICE"

  green "TCP reverse Iran side started."
  echo
  echo "Clients connect to: IranIP:${PUBLIC_PORT}"
  echo "Foreign side must connect to control port: IranIP:${CONTROL_PORT}"
  systemctl --no-pager --full status "$TCP_IRAN_SERVICE" || true
}

setup_tcp_foreign() {
  blue "=== TCP Reverse Tunnel: Foreign side ==="
  install_packages
  install_tcp_python

  read -rp "Iran IP: " IRAN_IP

  read -rp "Iran reverse control port [39000]: " CONTROL_PORT
  CONTROL_PORT="${CONTROL_PORT:-39000}"

  read -rp "Foreign VLESS inbound host [127.0.0.1]: " TARGET_HOST
  TARGET_HOST="${TARGET_HOST:-127.0.0.1}"

  read -rp "Foreign VLESS inbound port [9090]: " TARGET_PORT
  TARGET_PORT="${TARGET_PORT:-9090}"

  read -rp "Reverse connection pool / max ready clients [128]: " WORKERS
  WORKERS="${WORKERS:-128}"

  cat > "$TCP_FOREIGN_CONFIG" <<CONF
IRAN_IP="${IRAN_IP}"
CONTROL_PORT="${CONTROL_PORT}"
TARGET_HOST="${TARGET_HOST}"
TARGET_PORT="${TARGET_PORT}"
WORKERS="${WORKERS}"
CONF

  cat > "/etc/systemd/system/${TCP_FOREIGN_SERVICE}" <<SERVICE
[Unit]
Description=TCP Reverse Tunnel Foreign Client
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${TCP_FOREIGN_CONFIG}
ExecStart=${TCP_PY} client --iran-ip \${IRAN_IP} --control-port \${CONTROL_PORT} --target-host \${TARGET_HOST} --target-port \${TARGET_PORT} --workers \${WORKERS}
Restart=always
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
SERVICE

  systemctl daemon-reload
  systemctl enable --now "$TCP_FOREIGN_SERVICE"

  green "TCP reverse foreign side started."
  systemctl --no-pager --full status "$TCP_FOREIGN_SERVICE" || true
}

status_tcp() {
  blue "=== TCP Reverse Tunnel Status ==="

  if systemctl list-unit-files | grep -q "^${TCP_IRAN_SERVICE}"; then
    echo
    echo "IRAN side service:"
    if systemctl is-active --quiet "$TCP_IRAN_SERVICE"; then
      green "ACTIVE"
    else
      red "NOT ACTIVE"
    fi
    systemctl --no-pager --full status "$TCP_IRAN_SERVICE" || true
    echo
    journalctl -u "$TCP_IRAN_SERVICE" -n 20 --no-pager || true
  fi

  if systemctl list-unit-files | grep -q "^${TCP_FOREIGN_SERVICE}"; then
    echo
    echo "FOREIGN side service:"
    if systemctl is-active --quiet "$TCP_FOREIGN_SERVICE"; then
      green "ACTIVE"
    else
      red "NOT ACTIVE"
    fi
    systemctl --no-pager --full status "$TCP_FOREIGN_SERVICE" || true
    echo
    journalctl -u "$TCP_FOREIGN_SERVICE" -n 20 --no-pager || true
  fi

  echo
  echo "Listening ports:"
  ss -lntp | grep -E ':(9090|39000)\b' || true
}

restart_tcp() {
  systemctl restart "$TCP_IRAN_SERVICE" >/dev/null 2>&1 || true
  systemctl restart "$TCP_FOREIGN_SERVICE" >/dev/null 2>&1 || true
  green "TCP reverse tunnel restarted if installed."
  status_tcp
}

restart_tunnel() {
  local restarted=0

  blue "=== Restart Script Tunnels ==="

  if systemctl list-unit-files | grep -q "^${SSH_SERVICE}"; then
    systemctl restart "$SSH_SERVICE" >/dev/null 2>&1 || true
    green "Restarted SSH reverse tunnel."
    restarted=1
  fi

  if systemctl list-unit-files | grep -q "^${TCP_IRAN_SERVICE}"; then
    systemctl restart "$TCP_IRAN_SERVICE" >/dev/null 2>&1 || true
    green "Restarted TCP Iran side."
    restarted=1
  fi

  if systemctl list-unit-files | grep -q "^${TCP_FOREIGN_SERVICE}"; then
    systemctl restart "$TCP_FOREIGN_SERVICE" >/dev/null 2>&1 || true
    green "Restarted TCP Foreign side."
    restarted=1
  fi

  if [[ "$restarted" -eq 0 ]]; then
    yellow "No script-managed tunnel services found."
  fi

  show_status
}

forwarder_valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( "$1" >= 1 && "$1" <= 65535 ))
}

forwarder_default_iface() {
  ip route get 1.1.1.1 2>/dev/null | awk '
    {
      for (i=1; i<=NF; i++) {
        if ($i=="dev") { print $(i+1); exit }
      }
    }'
}

forwarder_default_ip() {
  ip route get 1.1.1.1 2>/dev/null | awk '
    {
      for (i=1; i<=NF; i++) {
        if ($i=="src") { print $(i+1); exit }
      }
    }'
}

forwarder_install_base_packages() {
  if command -v iptables >/dev/null 2>&1; then
    return 0
  fi

  yellow "iptables not found. Trying to install it..."

  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y >/dev/null 2>&1 || true
    apt-get install -y iptables >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y iptables iptables-services >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y iptables iptables-services >/dev/null 2>&1 || true
  fi
}

forwarder_prepare() {
  forwarder_install_base_packages

  if ! command -v iptables >/dev/null 2>&1; then
    red "iptables is required but was not found."
    return 1
  fi

  command -v modprobe >/dev/null 2>&1 && modprobe nf_conntrack >/dev/null 2>&1 || true
}

forwarder_add_rule_once() {
  local table="$1"
  shift

  if ! iptables -t "$table" -C "$@" 2>/dev/null; then
    iptables -t "$table" -A "$@"
  fi
}

forwarder_delete_rule_loop() {
  local table="$1"
  shift

  while iptables -t "$table" -C "$@" 2>/dev/null; do
    iptables -t "$table" -D "$@" || break
  done
}

forwarder_chain_exists() {
  local table="$1"
  local chain="$2"

  iptables -t "$table" -L "$chain" -n >/dev/null 2>&1
}

forwarder_create_chain_once() {
  local table="$1"
  local chain="$2"

  if ! forwarder_chain_exists "$table" "$chain"; then
    iptables -t "$table" -N "$chain"
  fi
}

forwarder_flush_delete_chain() {
  local table="$1"
  local chain="$2"

  if forwarder_chain_exists "$table" "$chain"; then
    iptables -t "$table" -F "$chain" || true
    iptables -t "$table" -X "$chain" || true
  fi
}

forwarder_setup_custom_chains() {
  forwarder_create_chain_once nat "$FWD_NAT_DNAT_CHAIN"
  forwarder_create_chain_once nat "$FWD_NAT_SNAT_CHAIN"
  forwarder_create_chain_once filter "$FWD_FILTER_CHAIN"
  forwarder_create_chain_once mangle "$FWD_MANGLE_CHAIN"

  forwarder_add_rule_once nat PREROUTING -m comment --comment "$FWD_TAG jump dnat" -j "$FWD_NAT_DNAT_CHAIN"
  forwarder_add_rule_once nat POSTROUTING -m comment --comment "$FWD_TAG jump snat" -j "$FWD_NAT_SNAT_CHAIN"
  forwarder_add_rule_once filter FORWARD -m comment --comment "$FWD_TAG jump forward" -j "$FWD_FILTER_CHAIN"
  forwarder_add_rule_once mangle FORWARD -m comment --comment "$FWD_TAG jump mss" -j "$FWD_MANGLE_CHAIN"
}

forwarder_remove_all_custom_rules() {
  yellow "Removing all custom ${FWD_TAG} iptables rules..."

  if command -v iptables >/dev/null 2>&1; then
    forwarder_delete_rule_loop nat PREROUTING -m comment --comment "$FWD_TAG jump dnat" -j "$FWD_NAT_DNAT_CHAIN"
    forwarder_delete_rule_loop nat POSTROUTING -m comment --comment "$FWD_TAG jump snat" -j "$FWD_NAT_SNAT_CHAIN"
    forwarder_delete_rule_loop filter FORWARD -m comment --comment "$FWD_TAG jump forward" -j "$FWD_FILTER_CHAIN"
    forwarder_delete_rule_loop mangle FORWARD -m comment --comment "$FWD_TAG jump mss" -j "$FWD_MANGLE_CHAIN"

    forwarder_flush_delete_chain nat "$FWD_NAT_DNAT_CHAIN"
    forwarder_flush_delete_chain nat "$FWD_NAT_SNAT_CHAIN"
    forwarder_flush_delete_chain filter "$FWD_FILTER_CHAIN"
    forwarder_flush_delete_chain mangle "$FWD_MANGLE_CHAIN"
  else
    yellow "iptables not found; skipping iptables cleanup."
  fi

  if [[ -f "$FWD_SYSCTL_FILE" ]]; then
    rm -f "$FWD_SYSCTL_FILE"
    command -v sysctl >/dev/null 2>&1 && sysctl --system >/dev/null 2>&1 || true
  fi

  green "All custom ${FWD_TAG} rules removed."
}

forwarder_tune_kernel_fast_nat() {
  yellow "Applying fast NAT kernel tuning..."

  cat > "$FWD_SYSCTL_FILE" <<'EOF'
net.ipv4.ip_forward=1

net.core.rmem_max=268435456
net.core.wmem_max=268435456
net.core.rmem_default=1048576
net.core.wmem_default=1048576

net.ipv4.tcp_rmem=4096 87380 268435456
net.ipv4.tcp_wmem=4096 65536 268435456

net.netfilter.nf_conntrack_max=1048576

net.ipv4.tcp_tw_reuse=1
net.ipv4.tcp_mtu_probing=1

net.core.netdev_max_backlog=250000
net.core.somaxconn=65535
net.ipv4.tcp_max_syn_backlog=65535
EOF

  command -v sysctl >/dev/null 2>&1 && sysctl --system >/dev/null 2>&1 || true

  if [[ -w /sys/module/nf_conntrack/parameters/hashsize ]]; then
    echo 262144 > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true
  fi
}

forwarder_remove_duplicate_for_port() {
  local dest_ip="$1"
  local port="$2"
  local proto="$3"
  local mask_ip="$4"

  while iptables -t nat -C "$FWD_NAT_DNAT_CHAIN" -p "$proto" --dport "$port" -m comment --comment "$FWD_TAG dnat $proto $port" -j DNAT --to-destination "$dest_ip:$port" 2>/dev/null; do
    iptables -t nat -D "$FWD_NAT_DNAT_CHAIN" -p "$proto" --dport "$port" -m comment --comment "$FWD_TAG dnat $proto $port" -j DNAT --to-destination "$dest_ip:$port"
  done

  while iptables -t nat -C "$FWD_NAT_SNAT_CHAIN" -p "$proto" -d "$dest_ip" --dport "$port" -m comment --comment "$FWD_TAG masquerade $proto $port" -j MASQUERADE 2>/dev/null; do
    iptables -t nat -D "$FWD_NAT_SNAT_CHAIN" -p "$proto" -d "$dest_ip" --dport "$port" -m comment --comment "$FWD_TAG masquerade $proto $port" -j MASQUERADE
  done

  if [[ -n "$mask_ip" ]]; then
    while iptables -t nat -C "$FWD_NAT_SNAT_CHAIN" -p "$proto" -d "$dest_ip" --dport "$port" -m comment --comment "$FWD_TAG snat $proto $port" -j SNAT --to-source "$mask_ip" 2>/dev/null; do
      iptables -t nat -D "$FWD_NAT_SNAT_CHAIN" -p "$proto" -d "$dest_ip" --dport "$port" -m comment --comment "$FWD_TAG snat $proto $port" -j SNAT --to-source "$mask_ip"
    done
  fi

  while iptables -t filter -C "$FWD_FILTER_CHAIN" -p "$proto" -d "$dest_ip" --dport "$port" -m comment --comment "$FWD_TAG forward in $proto $port" -j ACCEPT 2>/dev/null; do
    iptables -t filter -D "$FWD_FILTER_CHAIN" -p "$proto" -d "$dest_ip" --dport "$port" -m comment --comment "$FWD_TAG forward in $proto $port" -j ACCEPT
  done

  while iptables -t filter -C "$FWD_FILTER_CHAIN" -p "$proto" -s "$dest_ip" --sport "$port" -m comment --comment "$FWD_TAG forward out $proto $port" -j ACCEPT 2>/dev/null; do
    iptables -t filter -D "$FWD_FILTER_CHAIN" -p "$proto" -s "$dest_ip" --sport "$port" -m comment --comment "$FWD_TAG forward out $proto $port" -j ACCEPT
  done
}

forwarder_add_forward_rules() {
  local dest_ip="$1"
  local port="$2"
  local proto="$3"
  local use_snat="$4"
  local mask_ip="$5"

  forwarder_remove_duplicate_for_port "$dest_ip" "$port" "$proto" "$mask_ip"

  iptables -t nat -A "$FWD_NAT_DNAT_CHAIN" \
    -p "$proto" --dport "$port" \
    -m comment --comment "$FWD_TAG dnat $proto $port" \
    -j DNAT --to-destination "$dest_ip:$port"

  if [[ "$use_snat" =~ ^[Yy]$ ]]; then
    iptables -t nat -A "$FWD_NAT_SNAT_CHAIN" \
      -p "$proto" -d "$dest_ip" --dport "$port" \
      -m comment --comment "$FWD_TAG snat $proto $port" \
      -j SNAT --to-source "$mask_ip"
  else
    iptables -t nat -A "$FWD_NAT_SNAT_CHAIN" \
      -p "$proto" -d "$dest_ip" --dport "$port" \
      -m comment --comment "$FWD_TAG masquerade $proto $port" \
      -j MASQUERADE
  fi

  iptables -t filter -A "$FWD_FILTER_CHAIN" \
    -p "$proto" -d "$dest_ip" --dport "$port" \
    -m comment --comment "$FWD_TAG forward in $proto $port" \
    -j ACCEPT

  iptables -t filter -A "$FWD_FILTER_CHAIN" \
    -p "$proto" -s "$dest_ip" --sport "$port" \
    -m comment --comment "$FWD_TAG forward out $proto $port" \
    -j ACCEPT
}

forwarder_setup_mss_rule() {
  local force_mss="$1"

  iptables -t mangle -F "$FWD_MANGLE_CHAIN" || true

  if [[ "$force_mss" =~ ^[Yy]$ ]]; then
    iptables -t mangle -A "$FWD_MANGLE_CHAIN" \
      -p tcp --tcp-flags SYN,RST SYN \
      -m comment --comment "$FWD_TAG tcp mss 1360" \
      -j TCPMSS --set-mss 1360
  else
    iptables -t mangle -A "$FWD_MANGLE_CHAIN" \
      -p tcp --tcp-flags SYN,RST SYN \
      -m comment --comment "$FWD_TAG tcp mss clamp" \
      -j TCPMSS --clamp-mss-to-pmtu
  fi
}

forwarder_save_persistent() {
  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save || true
  elif command -v service >/dev/null 2>&1; then
    service iptables save || true
  else
    yellow "No iptables persistence service found."
  fi
}

forwarder_install_persistent() {
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y iptables-persistent netfilter-persistent
    netfilter-persistent save || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y iptables-services
    service iptables save || true
    systemctl enable iptables || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y iptables-services
    service iptables save || true
    systemctl enable iptables || true
  else
    red "Could not detect package manager. Rules are active but not saved persistently."
  fi
}

forwarder_remove_flow() {
  local save_remove

  forwarder_remove_all_custom_rules
  echo
  read -rp "Save removal persistently? [y/N]: " save_remove
  save_remove="${save_remove:-N}"

  if [[ "$save_remove" =~ ^[Yy]$ ]]; then
    forwarder_save_persistent
  fi

  green "Removal complete."
}

forwarder_show_rules() {
  menu_header "Forwarder Status"

  if ! command -v iptables >/dev/null 2>&1; then
    yellow "iptables not found on this server."
    return 0
  fi

  echo
  yellow "NAT rules:"
  iptables -t nat -S | grep "$FWD_TAG" || yellow "No Forwarder NAT rules found."

  echo
  yellow "Filter rules:"
  iptables -S | grep "$FWD_TAG" || yellow "No Forwarder filter rules found."

  echo
  yellow "Mangle rules:"
  iptables -t mangle -S | grep "$FWD_TAG" || yellow "No Forwarder mangle rules found."

  echo
  yellow "Kernel forwarding:"
  sysctl net.ipv4.ip_forward 2>/dev/null || true
}

forwarder_add_flow() {
  local default_iface
  local default_ip
  local dest_ip
  local port
  local do_tcp
  local do_udp
  local use_snat
  local mask_public_ip=""
  local make_persistent
  local force_mss

  forwarder_prepare

  default_iface="$(forwarder_default_iface || true)"
  default_ip="$(forwarder_default_ip || true)"

  echo
  read -rp "Enter destination server IP, example 1.1.1.1: " dest_ip
  read -rp "Enter inbound port, example 9090: " port

  if [[ -z "$dest_ip" ]]; then
    red "Destination IP cannot be empty."
    return 1
  fi

  if [[ "$dest_ip" =~ [[:space:]] ]]; then
    red "Destination IP cannot contain spaces."
    return 1
  fi

  if ! forwarder_valid_port "$port"; then
    red "Invalid port: $port"
    return 1
  fi

  echo
  read -rp "Include TCP rules? [Y/n]: " do_tcp
  do_tcp="${do_tcp:-Y}"

  read -rp "Include UDP rules? [y/N]: " do_udp
  do_udp="${do_udp:-N}"

  if [[ ! "$do_tcp" =~ ^[Yy]$ && ! "$do_udp" =~ ^[Yy]$ ]]; then
    red "You must enable TCP or UDP."
    return 1
  fi

  echo
  echo "Detected default interface: ${default_iface:-unknown}"
  echo "Detected local/source IP:   ${default_ip:-unknown}"
  echo
  read -rp "Use fixed SNAT source IP? [Y/n]: " use_snat
  use_snat="${use_snat:-Y}"

  if [[ "$use_snat" =~ ^[Yy]$ ]]; then
    read -rp "Enter this mask/front server public IP [${default_ip:-manual}]: " mask_public_ip
    mask_public_ip="${mask_public_ip:-${default_ip:-}}"

    if [[ -z "$mask_public_ip" ]]; then
      red "SNAT source IP cannot be empty. Re-run and enter your mask server public IP."
      return 1
    fi

    if [[ "$mask_public_ip" =~ [[:space:]] ]]; then
      red "SNAT source IP cannot contain spaces."
      return 1
    fi
  else
    yellow "Using MASQUERADE fallback. SNAT is faster if your server has a fixed public IP."
  fi

  echo
  read -rp "Make iptables rules persistent? [y/N]: " make_persistent
  make_persistent="${make_persistent:-N}"

  echo
  read -rp "Force TCP MSS to 1360 instead of auto clamp? [y/N]: " force_mss
  force_mss="${force_mss:-N}"

  forwarder_tune_kernel_fast_nat
  forwarder_setup_custom_chains

  yellow "Adding fast forwarding rules..."

  if [[ "$do_tcp" =~ ^[Yy]$ ]]; then
    forwarder_add_forward_rules "$dest_ip" "$port" tcp "$use_snat" "$mask_public_ip"
    forwarder_setup_mss_rule "$force_mss"
  fi

  if [[ "$do_udp" =~ ^[Yy]$ ]]; then
    forwarder_add_forward_rules "$dest_ip" "$port" udp "$use_snat" "$mask_public_ip"
  fi

  if command -v ufw >/dev/null 2>&1; then
    if ufw status | grep -qi "Status: active"; then
      yellow "UFW is active. Allowing port $port..."
      [[ "$do_tcp" =~ ^[Yy]$ ]] && ufw allow "$port/tcp" || true
      [[ "$do_udp" =~ ^[Yy]$ ]] && ufw allow "$port/udp" || true
    fi
  fi

  if [[ "$make_persistent" =~ ^[Yy]$ ]]; then
    yellow "Installing/saving persistent iptables support..."
    forwarder_install_persistent
  else
    yellow "Persistent rules skipped. Rules will disappear after reboot."
  fi

  echo
  green "Done."
  echo
  echo "Forwarding summary:"
  echo "  Front/mask server port: $port"
  echo "  Destination:            $dest_ip:$port"
  echo "  Default interface:      ${default_iface:-unknown}"

  if [[ "$use_snat" =~ ^[Yy]$ ]]; then
    echo "  NAT mode:               SNAT, faster"
    echo "  SNAT source IP:         $mask_public_ip"
  else
    echo "  NAT mode:               MASQUERADE, slower fallback"
  fi

  [[ "$do_tcp" =~ ^[Yy]$ ]] && echo "  TCP:                    enabled"
  [[ "$do_udp" =~ ^[Yy]$ ]] && echo "  UDP:                    enabled"

  if [[ "$do_tcp" =~ ^[Yy]$ ]]; then
    [[ "$force_mss" =~ ^[Yy]$ ]] && echo "  TCP MSS:                forced 1360" || echo "  TCP MSS:                clamp to PMTU"
  fi

  echo
  echo "Check active custom rules:"
  echo "  iptables -t nat -S | grep '$FWD_TAG'"
  echo "  iptables -S | grep '$FWD_TAG'"
  echo "  iptables -t mangle -S | grep '$FWD_TAG'"
  echo
  echo "Remove everything later:"
  echo "  Open Forwarder and choose option 2"
  echo
  echo "Speed test between mask and destination:"
  echo "  On destination: iperf3 -s"
  echo "  On mask:        iperf3 -c $dest_ip -P 8 -t 30"
  echo
  echo "Live traffic debug:"
  echo "  tcpdump -ni any port $port"
  echo "  watch -n1 'cat /proc/sys/net/netfilter/nf_conntrack_count; cat /proc/sys/net/netfilter/nf_conntrack_max'"
  echo
  echo "Users should connect to this front/mask server IP on port $port."
  echo
  echo "============================================================"
  echo "IMPORTANT NOTES FOR DESTINATION SERVER"
  echo "============================================================"
  echo
  echo "On the destination server, allow this mask/front server IP:"
  echo
  echo "For TCP:"
  echo "  iptables -A INPUT -p tcp -s ${mask_public_ip:-MASK_SERVER_IP} --dport $port -j ACCEPT"
  echo
  echo "For UDP too:"
  echo "  iptables -A INPUT -p udp -s ${mask_public_ip:-MASK_SERVER_IP} --dport $port -j ACCEPT"
  echo
  echo "If you use a firewall/security group, open port $port from the mask server IP."
  echo "============================================================"
}

forwarder_menu() {
  menu_header "Forwarder"
  menu_section "Fast IP Mask / Port Forward Manager"
  menu_option "1" "Add forwarding rules"
  menu_option "2" "Remove ALL Forwarder rules"
  menu_option "3" "Show Forwarder rules"
  echo
  menu_option "0" "Back"
  echo
  read -rp "Choose: " fchoice

  case "$fchoice" in
    1) forwarder_add_flow ;;
    2) forwarder_remove_flow ;;
    3) forwarder_show_rules ;;
    0) menu ;;
    *) red "Invalid option." ;;
  esac
}

new_ssh_port() {
  local sshd_config="/etc/ssh/sshd_config"
  local new_port
  local backup
  local ssh_service_real

  menu_header "New SSH Port"

  read -rp "SSH port to add [8443]: " new_port
  new_port="${new_port:-8443}"

  if ! [[ "$new_port" =~ ^[0-9]+$ ]] || (( new_port < 1 || new_port > 65535 )); then
    red "Invalid port. Enter a number from 1 to 65535."
    return 1
  fi

  if [[ ! -f "$sshd_config" ]]; then
    red "Error: ${sshd_config} not found."
    return 1
  fi

  backup="${sshd_config}.bak.$(date +%F_%H%M%S)"
  cp -a "$sshd_config" "$backup"
  green "Backup created: ${backup}"

  if grep -Eq '^[[:space:]]*#[[:space:]]*Port[[:space:]]+22[[:space:]]*$' "$sshd_config"; then
    sed -Ei 's/^[[:space:]]*#[[:space:]]*Port[[:space:]]+22[[:space:]]*$/Port 22/' "$sshd_config"
  elif ! grep -Eq '^[[:space:]]*Port[[:space:]]+22[[:space:]]*$' "$sshd_config"; then
    echo "Port 22" >> "$sshd_config"
  fi

  if ! grep -Eq "^[[:space:]]*Port[[:space:]]+${new_port}[[:space:]]*$" "$sshd_config"; then
    echo "Port ${new_port}" >> "$sshd_config"
  fi

  if command -v sshd >/dev/null 2>&1; then
    if ! sshd -t -f "$sshd_config"; then
      red "sshd config test failed. Restoring backup..."
      cp -a "$backup" "$sshd_config"
      return 1
    fi
  else
    yellow "Warning: sshd not found in PATH; skipping config validation."
  fi

  if command -v ufw >/dev/null 2>&1; then
    ufw allow "${new_port}/tcp" || true

    if ufw status | grep -qi "Status: inactive"; then
      yellow "Enabling UFW..."
      ufw --force enable || true
    fi
  else
    yellow "Note: ufw not installed; skipping firewall rule."
  fi

  systemctl disable --now ssh.socket >/dev/null 2>&1 || true

  ssh_service_real="$(detect_ssh_service)"
  systemctl enable --now "$ssh_service_real" >/dev/null 2>&1 || \
    systemctl enable --now ssh.service >/dev/null 2>&1 || \
    systemctl enable --now sshd.service >/dev/null 2>&1 || true

  if systemctl restart "$ssh_service_real" || systemctl restart ssh.service || systemctl restart sshd.service; then
    green "Done. Try in a NEW terminal: ssh -p ${new_port} <user>@<server_ip>"
  else
    red "Failed to restart SSH service. Restoring backup..."
    cp -a "$backup" "$sshd_config"
    return 1
  fi
}

enable_root() {
  local sshd_config="/etc/ssh/sshd_config"
  local ssh_service_real

  blue "=== Enable Root ==="

  if [[ ! -f "$sshd_config" ]]; then
    red "Error: ${sshd_config} not found."
    return 1
  fi

  sed -i 's/#PermitRootLogin prohibit-password/PermitRootLogin yes/' "$sshd_config"

  if ! grep -Eq '^[[:space:]]*PermitRootLogin[[:space:]]+yes[[:space:]]*$' "$sshd_config"; then
    echo "PermitRootLogin yes" >> "$sshd_config"
  fi

  ssh_service_real="$(detect_ssh_service)"
  systemctl restart "$ssh_service_real" || systemctl restart ssh || systemctl restart sshd
  passwd
}

show_status() {
  blue "=== Status / Indicator ==="

  echo
  echo "SSH reverse tunnel:"
  if systemctl list-unit-files | grep -q "^${SSH_SERVICE}"; then
    if systemctl is-active --quiet "$SSH_SERVICE"; then green "ACTIVE"; else red "NOT ACTIVE"; fi
    systemctl --no-pager --full status "$SSH_SERVICE" || true
  else
    yellow "Not installed on this server."
  fi

  echo
  echo "TCP reverse tunnel:"
  status_tcp
}

remove_tunnel() {
  blue "=== Remove Script Tunnels ==="

  systemctl disable --now "$SSH_SERVICE" >/dev/null 2>&1 || true
  systemctl disable --now "$TCP_IRAN_SERVICE" >/dev/null 2>&1 || true
  systemctl disable --now "$TCP_FOREIGN_SERVICE" >/dev/null 2>&1 || true

  rm -f "/etc/systemd/system/${SSH_SERVICE}" "$SSH_RUN" "$SSH_CONFIG"
  rm -f "/etc/systemd/system/${TCP_IRAN_SERVICE}" "/etc/systemd/system/${TCP_FOREIGN_SERVICE}"
  rm -f "$TCP_IRAN_CONFIG" "$TCP_FOREIGN_CONFIG" "$TCP_PY"
  rm -f "$SSH_KEY" "${SSH_KEY}.pub"

  systemctl daemon-reload
  systemctl reset-failed "$SSH_SERVICE" "$TCP_IRAN_SERVICE" "$TCP_FOREIGN_SERVICE" >/dev/null 2>&1 || true
  forwarder_remove_all_custom_rules

  green "Removed all script-managed tunnel services, configs, scripts, generated keys, and Forwarder rules."
}

menu() {
  menu_header "Reverse Tunnel Manager"
  menu_section "Tunnel Setup"
  menu_option "1" "SSH tunnel"
  menu_option "2" "TCP reverse tunnel menu"
  menu_option "3" "Forwarder"
  menu_section "Manage"
  menu_option "4" "Show tunnel status"
  menu_option "5" "Restart installed tunnels"
  menu_option "6" "Remove all script tunnels"
  menu_section "More"
  menu_option "7" "New SSH Port"
  menu_option "8" "Enable Root"
  echo
  menu_option "0" "Exit"
  echo
  read -rp "Choose: " choice

  case "$choice" in
    1) ssh_reverse_tunnel ;;
    2) tcp_reverse_tunnel ;;
    3) forwarder_menu ;;
    4) show_status ;;
    5) restart_tunnel ;;
    6) remove_tunnel ;;
    7) new_ssh_port ;;
    8) enable_root ;;
    0) exit 0 ;;
    *) red "Invalid option." ;;
  esac
}

need_root
menu
