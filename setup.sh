#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Cloud Android — AWS EC2 (m7i-flex.large: 2 vCPU, 8GB RAM)
# OS: Ubuntu 22.04/24.04 | Android 14 via Redroid + noVNC
# One command: sudo bash setup.sh
# ============================================================

PORT_WEB="${PORT_WEB:-6080}"
PORT_ADB="${PORT_ADB:-5555}"
ANDROID_IMAGE="${ANDROID_IMAGE:-redroid/redroid:14.0.0-latest}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[✗]${NC} $*"; exit 1; }

[[ $(id -u) -eq 0 ]] || err "Run as root: sudo bash setup.sh"
[[ $(uname -m) == "x86_64" ]] || err "x86_64 required"

# --- 1GB swap as safety net ---
log "Setting up swap..."
if [[ ! -f /swapfile ]]; then
  fallocate -l 1G /swapfile && chmod 600 /swapfile
  mkswap /swapfile && swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# --- Install deps ---
log "Installing packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq \
  docker.io adb curl \
  linux-modules-extra-$(uname -r) \
  xvfb x11vnc novnc scrcpy >/dev/null 2>&1 || true

# scrcpy fallback via snap if apt didn't have it
command -v scrcpy &>/dev/null || snap install scrcpy 2>/dev/null || true

# --- Kernel modules for Redroid ---
log "Loading kernel modules..."
modprobe binder_linux devices="binder,hwbinder,vndbinder" 2>/dev/null || true
modprobe ashmem_linux 2>/dev/null || true

systemctl enable --now docker

# --- Launch Android ---
log "Starting Android 14..."
docker rm -f android 2>/dev/null || true
docker run -d \
  --name android \
  --privileged \
  --memory=4g \
  -p "${PORT_ADB}:5555" \
  -v redroid-data:/data \
  --restart unless-stopped \
  "$ANDROID_IMAGE" \
  androidboot.redroid_gpu_mode=guest \
  androidboot.redroid_width=1080 \
  androidboot.redroid_height=1920 \
  androidboot.redroid_dpi=480 \
  androidboot.redroid_fps=30

# --- Wait for boot ---
log "Waiting for Android to boot..."
for i in $(seq 1 60); do
  adb connect "127.0.0.1:${PORT_ADB}" &>/dev/null
  BOOT=$(adb -s "127.0.0.1:${PORT_ADB}" shell getprop sys.boot_completed 2>/dev/null || echo "")
  [[ "$BOOT" == "1" ]] && { log "Android booted!"; break; }
  sleep 3
done

# --- Browser access via noVNC ---
log "Starting browser access..."

# Kill any existing instances
pkill -f Xvfb 2>/dev/null || true
pkill -f scrcpy 2>/dev/null || true
pkill -f x11vnc 2>/dev/null || true
pkill -f novnc_proxy 2>/dev/null || true
sleep 1

export DISPLAY=:99
Xvfb :99 -screen 0 1080x1920x24 &>/dev/null &
sleep 2
scrcpy -s "127.0.0.1:${PORT_ADB}" --max-fps=30 --no-audio &>/dev/null &
sleep 3
x11vnc -display :99 -nopw -forever -shared -rfbport 5900 &>/dev/null &
sleep 1
nohup /usr/share/novnc/utils/novnc_proxy --vnc localhost:5900 --listen "${PORT_WEB}" &>/dev/null &

# --- Persist across reboots ---
cat > /etc/systemd/system/android-cloud.service <<EOF
[Unit]
Description=Android Cloud Display Pipeline
After=docker.service
Requires=docker.service

[Service]
Type=forking
Environment=DISPLAY=:99
ExecStartPre=/bin/sleep 15
ExecStart=/bin/bash -c '\
  Xvfb :99 -screen 0 1080x1920x24 & sleep 2 && \
  scrcpy -s 127.0.0.1:${PORT_ADB} --max-fps=30 --no-audio & sleep 3 && \
  x11vnc -display :99 -nopw -forever -shared -rfbport 5900 & sleep 1 && \
  /usr/share/novnc/utils/novnc_proxy --vnc localhost:5900 --listen ${PORT_WEB}'
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable android-cloud.service

# --- Done ---
PUBLIC_IP=$(curl -s --max-time 5 http://checkip.amazonaws.com || echo "<your-ec2-ip>")

echo ""
log "========================================="
log " ✅ Android Cloud is LIVE"
log "========================================="
echo ""
echo -e " 🌐 Open in browser:  ${GREEN}http://${PUBLIC_IP}:${PORT_WEB}/vnc.html${NC}"
echo -e " 🔌 ADB remote:       ${GREEN}adb connect ${PUBLIC_IP}:${PORT_ADB}${NC}"
echo ""
echo -e " ${YELLOW}EC2 Security Group — add these inbound rules:${NC}"
echo -e "   ┌──────────┬───────┬─────────────────┐"
echo -e "   │ Protocol │ Port  │ Source           │"
echo -e "   ├──────────┼───────┼─────────────────┤"
echo -e "   │ TCP      │ ${PORT_WEB}  │ Your IP (or 0.0.0.0/0) │"
echo -e "   │ TCP      │ ${PORT_ADB}  │ Your IP only     │"
echo -e "   └──────────┴───────┴─────────────────┘"
echo ""
echo -e " ${YELLOW}Manage:${NC}"
echo -e "   docker logs -f android           # Android logs"
echo -e "   docker restart android            # Restart Android"
echo -e "   adb -s 127.0.0.1:5555 install app.apk  # Install APKs"
echo -e "   docker compose down               # Stop everything"
echo ""
