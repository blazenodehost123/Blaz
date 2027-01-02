#!/usr/bin/env bash
set -Eeuo pipefail

# Blaze Node — single-host Docker VPS bot installer
# Supported: Ubuntu 22.04/24.04 and Debian 12/13
# Upload bot.py and install.sh to the repository root before running this installer.

REPO="https://raw.githubusercontent.com/blazenodehost123/Blaz/main"
APP_DIR="/opt/blaze-node"
DATA_DIR="/var/lib/blaze-node"
ENV_FILE="/etc/blaze-node.env"
SERVICE_FILE="/etc/systemd/system/blaze-node-bot.service"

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
echo "==> Installing system prerequisites..."
apt-get update
apt-get install -y ca-certificates curl gnupg python3 python3-venv python3-pip socat openssh-client

if ! command -v docker >/dev/null 2>&1; then
  echo "==> Installing Docker Engine..."
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  ARCH="$(dpkg --print-architecture)"
  CODENAME="${VERSION_CODENAME:-}"
  if [[ -z "${CODENAME}" ]]; then
    echo "Could not determine OS codename."
    exit 1
  fi
  printf 'Types: deb\nURIs: https://download.docker.com/linux/%s\nSuites: %s\nComponents: stable\nArchitectures: %s\nSigned-By: /etc/apt/keyrings/docker.asc\n' \
    "${ID}" "${CODENAME}" "${ARCH}" > /etc/apt/sources.list.d/docker.sources
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

systemctl enable --now docker
docker info >/dev/null

install -d -m 0755 "${APP_DIR}" "${DATA_DIR}"
echo "==> Downloading local-only Blaze Node bot..."
curl -fsSL "${REPO}/bot.py" -o "${APP_DIR}/bot.py"

python3 -m venv "${APP_DIR}/venv"
"${APP_DIR}/venv/bin/pip" install --upgrade pip wheel
"${APP_DIR}/venv/bin/pip" install discord.py requests
"${APP_DIR}/venv/bin/python" -m py_compile "${APP_DIR}/bot.py"

if [[ ! -f "${ENV_FILE}" ]]; then
  echo
  read -r -s -p "Enter your Discord bot token: " BOT_TOKEN
  echo
  if [[ -z "${BOT_TOKEN}" ]]; then
    echo "A Discord bot token is required."
    exit 1
  fi
  DEFAULT_ADMIN="1002828526967336990"
  read -r -p "Main admin Discord user ID [${DEFAULT_ADMIN}]: " ADMIN_ID
  ADMIN_ID="${ADMIN_ID:-${DEFAULT_ADMIN}}"
  read -r -p "Bot prefix [!]: " PREFIX
  PREFIX="${PREFIX:-!}"
  PUBLIC_IP="$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  PUBLIC_IP="${PUBLIC_IP:-127.0.0.1}"
  cat > "${ENV_FILE}" <<EOF
DISCORD_TOKEN=${BOT_TOKEN}
BOT_NAME=Blaze Node
PREFIX=${PREFIX}
YOUR_SERVER_IP=${PUBLIC_IP}
MAIN_ADMIN_ID=${ADMIN_ID}
VPS_USER_ROLE_ID=1474822261318881341
DEFAULT_STORAGE_POOL=default
BOT_VERSION=Blaze-Docker-Local-1.0
BOT_DEVELOPER=Blaze Node
BLAZE_PORT_STATE=${DATA_DIR}/port-forwards.json
EOF
  chmod 0600 "${ENV_FILE}"
else
  echo "==> Keeping existing ${ENV_FILE} settings."
fi

# Remove the old agent service/file from previous multi-node installs.
systemctl disable --now blaze-node-agent.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/blaze-node-agent.service "${APP_DIR}/nodeagent.py"

cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=Blaze Node Local Docker VPS Discord Bot
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
User=root
WorkingDirectory=${APP_DIR}
EnvironmentFile=${ENV_FILE}
Environment=PYTHONUNBUFFERED=1
Environment=BLAZE_PORT_STATE=${DATA_DIR}/port-forwards.json
ExecStart=${APP_DIR}/venv/bin/python ${APP_DIR}/bot.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable blaze-node-bot.service
systemctl restart blaze-node-bot.service

echo
echo "=================================================="
echo " Blaze Node local Docker installation complete"
echo "=================================================="
echo "Bot file      : ${APP_DIR}/bot.py"
echo "Environment   : ${ENV_FILE}"
echo "Bot service   : systemctl status blaze-node-bot"
echo "Bot logs      : journalctl -u blaze-node-bot -f"
echo "Restart bot   : systemctl restart blaze-node-bot"
echo
echo "This install uses one local Docker host. No nodeagent.py or remote-node service is installed."
echo "Note: Docker containers share the host kernel; they are containers, not full virtual machines."
echo "Disk quotas are not enforced by default; configure host filesystem quotas separately if required."
