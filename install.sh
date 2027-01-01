#!/usr/bin/env bash
set -Eeuo pipefail

# Blaze Node Docker VPS Bot installer
# Ubuntu 22.04/24.04 and Debian 12/13
# Usage:
#   sudo bash install.sh             # install bot + local Docker node
#   sudo bash install.sh --node-only # install Docker node agent only

REPO="https://raw.githubusercontent.com/blazenodehost123/Blaz/main"
APP_DIR="/opt/blaze-node"
DATA_DIR="/var/lib/blaze-node"
ENV_FILE="/etc/blaze-node.env"
AGENT_PORT="8787"
MODE="all"

[[ "${1:-}" == "--node-only" ]] && MODE="node"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: sudo bash install.sh"
  exit 1
fi

if [[ ! -r /etc/os-release ]]; then
  echo "Cannot identify this Linux distribution."
  exit 1
fi
. /etc/os-release
case "${ID}" in
  ubuntu|debian) ;;
  *) echo "Supported systems: Ubuntu and Debian. Detected: ${ID}"; exit 1 ;;
esac

export DEBIAN_FRONTEND=noninteractive
echo "==> Updating packages and installing prerequisites..."
apt-get update
apt-get install -y ca-certificates curl gnupg git python3 python3-venv python3-pip \
  build-essential openssl ufw socat

install -d -m 0755 /etc/apt/keyrings
if ! command -v docker >/dev/null 2>&1; then
  echo "==> Installing Docker Engine..."
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  ARCH="$(dpkg --print-architecture)"
  CODENAME="${VERSION_CODENAME:-}"
  if [[ -z "$CODENAME" ]]; then
    echo "Could not determine OS codename."
    exit 1
  fi
  printf 'Types: deb\nURIs: https://download.docker.com/linux/%s\nSuites: %s\nComponents: stable\nArchitectures: %s\nSigned-By: /etc/apt/keyrings/docker.asc\n' \
    "$ID" "$CODENAME" "$ARCH" > /etc/apt/sources.list.d/docker.sources
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

systemctl enable --now docker
docker version >/dev/null

install -d -m 0755 "$APP_DIR" "$DATA_DIR"
install -d -m 0755 "$APP_DIR/venv"

echo "==> Downloading the latest repository files..."
curl -fsSL "$REPO/nodeagent.py" -o "$APP_DIR/nodeagent.py"
if [[ "$MODE" == "all" ]]; then
  curl -fsSL "$REPO/bot-1.py" -o "$APP_DIR/bot.py"
fi

python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --upgrade pip wheel
"$APP_DIR/venv/bin/pip" install discord.py requests fastapi "uvicorn[standard]" psutil pydantic

# Validate downloaded Python files before installing services.
"$APP_DIR/venv/bin/python" -m py_compile "$APP_DIR/nodeagent.py"
if [[ "$MODE" == "all" ]]; then
  "$APP_DIR/venv/bin/python" -m py_compile "$APP_DIR/bot.py"
fi

if [[ ! -f "$ENV_FILE" ]]; then
  API_KEY="$(openssl rand -hex 32)"
  BOT_TOKEN=""
  ADMIN_ID="1002828526967336990"
  PREFIX="!"
  PUBLIC_IP="$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  [[ -z "$PUBLIC_IP" ]] && PUBLIC_IP="127.0.0.1"

  if [[ "$MODE" == "all" ]]; then
    echo
    read -r -s -p "Enter your Discord bot token: " BOT_TOKEN
    echo
    if [[ -z "$BOT_TOKEN" ]]; then
      echo "A Discord bot token is required."
      exit 1
    fi
    read -r -p "Main admin Discord user ID [${ADMIN_ID}]: " INPUT
    ADMIN_ID="${INPUT:-$ADMIN_ID}"
    read -r -p "Bot prefix [!]: " INPUT
    PREFIX="${INPUT:-$PREFIX}"
    cat > "$ENV_FILE" <<EOF
DISCORD_TOKEN=${BOT_TOKEN}
BOT_NAME=Blaze Node
PREFIX=${PREFIX}
YOUR_SERVER_IP=${PUBLIC_IP}
MAIN_ADMIN_ID=${ADMIN_ID}
VPS_USER_ROLE_ID=1474822261318881341
DEFAULT_STORAGE_POOL=default
BOT_VERSION=4.0
BOT_DEVELOPER=Blaze Node
NODE_AGENT_API_KEY=${API_KEY}
LOCAL_NODE_AGENT_URL=http://127.0.0.1:${AGENT_PORT}
EOF
  else
    echo "This is a remote node-only installation."
    read -r -p "Bot/controller public IPv4 (for firewall allowlist; blank to skip UFW rule): " CONTROLLER_IP
    cat > "$ENV_FILE" <<EOF
NODE_AGENT_API_KEY=${API_KEY}
EOF
    if [[ -n "$CONTROLLER_IP" ]]; then
      if [[ "$CONTROLLER_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        ufw allow from "$CONTROLLER_IP" to any port "$AGENT_PORT" proto tcp
      else
        echo "Invalid IPv4 address; no UFW allow rule was added."
      fi
    fi
  fi
  chmod 0600 "$ENV_FILE"
else
  echo "==> Existing ${ENV_FILE} found; keeping your current settings."
fi

# Agent listens only on localhost for combined bot+node mode.
# Remote node mode listens on all interfaces; access should be firewall-restricted.
if [[ "$MODE" == "all" ]]; then
  AGENT_BIND="127.0.0.1"
else
  AGENT_BIND="0.0.0.0"
fi

cat > /etc/systemd/system/blaze-node-agent.service <<EOF
[Unit]
Description=Blaze Node Docker Node Agent
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
User=root
WorkingDirectory=${APP_DIR}
EnvironmentFile=${ENV_FILE}
Environment=BLAZE_AGENT_STATE=${DATA_DIR}/agent
ExecStart=${APP_DIR}/venv/bin/uvicorn nodeagent:app --host ${AGENT_BIND} --port ${AGENT_PORT}
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

if [[ "$MODE" == "all" ]]; then
cat > /etc/systemd/system/blaze-node-bot.service <<EOF
[Unit]
Description=Blaze Node Discord VPS Bot
After=network-online.target blaze-node-agent.service
Wants=network-online.target
Requires=blaze-node-agent.service

[Service]
Type=simple
User=root
WorkingDirectory=${APP_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=${APP_DIR}/venv/bin/python ${APP_DIR}/bot.py
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
fi

systemctl daemon-reload
systemctl enable --now blaze-node-agent.service
if [[ "$MODE" == "all" ]]; then
  systemctl enable --now blaze-node-bot.service
fi

echo
echo "=================================================="
echo " Blaze Node Docker installation finished"
echo "=================================================="
echo "App directory : ${APP_DIR}"
echo "Environment   : ${ENV_FILE} (permissions 600)"
echo "Agent service : systemctl status blaze-node-agent"
if [[ "$MODE" == "all" ]]; then
  echo "Bot service   : systemctl status blaze-node-bot"
  echo "Bot logs      : journalctl -u blaze-node-bot -f"
  echo "Agent URL     : http://127.0.0.1:${AGENT_PORT}"
else
  echo "Agent URL     : http://<THIS_NODE_PUBLIC_IP>:${AGENT_PORT}"
  echo "API key       : stored in ${ENV_FILE}; use it when adding this node in the bot."
  echo "IMPORTANT     : restrict TCP ${AGENT_PORT} to the controller IP in your provider firewall."
fi
echo
echo "Useful commands:"
echo "  systemctl restart blaze-node-agent"
[[ "$MODE" == "all" ]] && echo "  systemctl restart blaze-node-bot"
echo "  journalctl -u blaze-node-agent -f"
echo
echo "Health check:"
if [[ "$MODE" == "all" ]]; then
  curl -fsS "http://127.0.0.1:${AGENT_PORT}/health" || true
else
  echo "curl http://127.0.0.1:${AGENT_PORT}/health"
fi
echo
echo "Note: Docker containers share the host kernel. This is not a full LXC/VM."
