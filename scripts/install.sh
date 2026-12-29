#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════
#  Install TotalRay on any Debian-based Linux box (Raspberry Pi,
#  an old laptop turned home server, or a cloud VPS) - bookworm or
#  newer, 64/32-bit.
#  Run:  sudo bash scripts/install.sh
#
#  Two deployment modes - pick with --mode or $TOTALRAY_MODE:
#    gateway  Becomes the LAN's transparent default gateway (the
#             classic "Raspberry Pi sitting between the router and
#             the network" setup). Devices need zero configuration.
#    proxy    No LAN to sit in front of - e.g. a cloud VPS. Runs
#             the same subscription-testing/pool engine, but
#             clients connect in from the internet to a single
#             stable SOCKS5/HTTP endpoint (`lan_proxy` in
#             config.yaml) instead of installing/rotating their
#             own v2ray-style client configs.
# ══════════════════════════════════════════════════════════════
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "Please run with sudo."; exit 1; }

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FALLBACK_VER="1.13.14"

# ---- mode selection -------------------------------------------------
MODE="${TOTALRAY_MODE:-}"
for arg in "$@"; do
  case "$arg" in
    --mode=*) MODE="${arg#--mode=}" ;;
  esac
done
if [ -z "$MODE" ] && [ -t 0 ]; then
  echo "Deploy TotalRay as:"
  echo "  1) LAN gateway  - this box becomes the network's default gateway"
  echo "                    (Raspberry Pi / home server on your own LAN)"
  echo "  2) Remote proxy - no LAN here (e.g. a cloud VPS); devices connect"
  echo "                    in over the internet to one stable proxy endpoint"
  read -rp "Choice [1/2] (default 1): " CHOICE
  case "$CHOICE" in
    2) MODE="proxy" ;;
    *) MODE="gateway" ;;
  esac
fi
MODE="${MODE:-gateway}"
case "$MODE" in
  gateway|proxy) ;;
  *) echo "Unknown --mode '$MODE' (expected 'gateway' or 'proxy')"; exit 1 ;;
esac
echo "== Mode: $MODE"


# ---- preflight: fail early with a clear message, before touching anything --
echo "== Preflight checks..."
if [ -r /etc/os-release ]; then
  OS_ID="$(. /etc/os-release && echo "${ID:-unknown}")"
  case "$OS_ID" in
    debian|ubuntu|raspbian) echo "   OS: $OS_ID" ;;
    *) echo "Unsupported OS '$OS_ID': TotalRay needs a Debian-based system (Debian, Ubuntu, Raspberry Pi OS)." >&2; exit 1 ;;
  esac
else
  echo "Cannot read /etc/os-release; TotalRay needs a Debian-based system." >&2; exit 1
fi
command -v systemctl >/dev/null 2>&1 || { echo "systemd (systemctl) not found; TotalRay installs systemd services." >&2; exit 1; }
ARCH="$(dpkg --print-architecture 2>/dev/null || echo unknown)"
case "$ARCH" in arm64|armhf|amd64) echo "   arch: $ARCH" ;; *) echo "Unsupported architecture: $ARCH (expected arm64, armhf, or amd64)" >&2; exit 1;; esac
DEF_IFACE="$(ip route show default 2>/dev/null | awk '/default/{print $5; exit}')"
if [ -z "$DEF_IFACE" ]; then
  echo "No default network route found. Connect this box to the network first, then re-run." >&2; exit 1
fi
BOX_IP="$(ip -4 addr show dev "$DEF_IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)"
if [ -z "$BOX_IP" ]; then
  echo "Interface $DEF_IFACE has no IPv4 address yet. Check the network connection, then re-run." >&2; exit 1
fi
echo "   network: $DEF_IFACE ($BOX_IP)"
DISK_FREE_MB="$(df -BM /opt 2>/dev/null | awk 'NR==2{gsub(/M/,"",$4); print $4}')"
if [ -n "$DISK_FREE_MB" ] && [ "$DISK_FREE_MB" -lt 500 ]; then
  echo "Only ${DISK_FREE_MB}MB free on /opt; TotalRay needs roughly 500MB. Free some space, then re-run." >&2; exit 1
fi
# Warn (do not fail) if the ports TotalRay will use are already taken by
# something else; on a re-run they may legitimately be TotalRay itself.
if command -v ss >/dev/null 2>&1; then
  for port in 2081 9090; do
    if ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"; then
      echo "   warning: port $port is already in use (fine if this is a re-run over an existing TotalRay)"
    fi
  done
  if [ "$MODE" = "gateway" ] && ss -uln 2>/dev/null | awk '{print $4}' | grep -qE '[:.]53$'; then
    echo "   warning: UDP port 53 is already in use; dnsmasq may conflict with an existing DNS service (e.g. systemd-resolved)"
  fi
fi

# Back up a file once, before TotalRay first overwrites it. The backup is
# never overwritten, so it always holds the pre-TotalRay original.
backup_once() {
  if [ -f "$1" ] && [ ! -f "$1.totalray-backup" ]; then
    cp -a "$1" "$1.totalray-backup"
    echo "   backed up $1 -> $1.totalray-backup"
  fi
}

# ---- embedded core: prebuilt binary, release download, or Go build --------
# Three ways to get singbox-core, in order:
#   1. $TOTALRAY_PREBUILT_CORE pointing at a binary built elsewhere
#   2. the prebuilt binary attached to this version's GitHub Release
#      (downloaded and checksum-verified after prerequisites are installed,
#      so a fresh box needs no Go toolchain at all)
#   3. building from source with Go 1.21+ (the original path)
# Only the Go check happens here; the download needs curl from step 1.
PREBUILT_CORE="${TOTALRAY_PREBUILT_CORE:-}"
HAVE_GO=0
if [ -n "$PREBUILT_CORE" ]; then
  [ -x "$PREBUILT_CORE" ] || { echo "Prebuilt core $PREBUILT_CORE is not executable."; exit 1; }
else
  GO_VER="$(go env GOVERSION 2>/dev/null | sed 's/^go//' || true)"
  if [ -n "$GO_VER" ] && [ "$(printf '%s\n1.21\n' "$GO_VER" | sort -V | sed -n 1p)" = "1.21" ]; then
    HAVE_GO=1
  fi
fi

# Download the prebuilt core for this architecture from the GitHub Release
# matching the VERSION file, verifying it against the release SHA256SUMS.
# Sets PREBUILT_CORE on success; returns non-zero (without exiting) on any
# failure so the caller can fall back to building from source.
try_download_prebuilt_core() {
  local version asset base tmp
  version="${TOTALRAY_VERSION:-}"
  if [ -z "$version" ] && [ -f "$SRC_DIR/VERSION" ]; then
    version="$(tr -d ' \t\r\n' < "$SRC_DIR/VERSION")"
  fi
  [ -n "$version" ] || return 1
  asset="singbox-core-linux-${ARCH}"
  base="https://github.com/GrayHatAli/TotalRay/releases/download/v${version}"
  tmp="$(mktemp -d -t totalray-core.XXXXXX)" || return 1
  echo "   trying prebuilt core from release v${version} (${asset})..."
  if curl -fsSL --retry 3 -o "$tmp/$asset" "$base/$asset" \
     && curl -fsSL --retry 3 -o "$tmp/SHA256SUMS" "$base/SHA256SUMS" \
     && (cd "$tmp" && grep " ${asset}$" SHA256SUMS | sha256sum -c - >/dev/null 2>&1); then
    chmod +x "$tmp/$asset"
    PREBUILT_CORE="$tmp/$asset"
    echo "   prebuilt core downloaded and checksum verified."
    return 0
  fi
  echo "   prebuilt core download/checksum failed; falling back."
  rm -rf "$tmp"
  return 1
}

echo "== [1/8] Installing prerequisites..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
PKGS="curl python3 python3-venv python3-pip sqlite3 nftables jq ca-certificates"
[ "$MODE" = "gateway" ] && PKGS="$PKGS dnsmasq"
apt-get install -y -qq $PKGS

if [ -z "$PREBUILT_CORE" ]; then
  try_download_prebuilt_core || true
fi
if [ -z "$PREBUILT_CORE" ] && [ "$HAVE_GO" -ne 1 ]; then
  cat >&2 <<'MSG'
Could not download a prebuilt singbox-core, and building it from source
needs Go 1.21 or newer (found: none or older). Either:
  - check the network connection to github.com and re-run, or
  - install a current Go from https://go.dev/dl/ and re-run, or
  - build singbox-core elsewhere (make -C cmd/singbox-core build, e.g. with
    GOOS=linux GOARCH=arm64) and re-run with
      TOTALRAY_PREBUILT_CORE=/path/to/singbox-core sudo -E bash scripts/install.sh
MSG
  exit 1
fi

echo "== [2/8] Installing sing-box..."
# The embedded daemon is pinned to this version; keep the validator binary
# and the library on the same sing-box behavior/API surface.
VER="${TOTALRAY_SINGBOX_VERSION:-$FALLBACK_VER}"
echo "   version: $VER - arch: $ARCH"

INSTALLED_VER=""
if command -v sing-box >/dev/null 2>&1; then
  INSTALLED_VER="$(sing-box version 2>/dev/null | awk 'NR==1{print $3}' | sed 's/^v//')"
fi
if [ -n "$INSTALLED_VER" ] && [ "$INSTALLED_VER" != "$VER" ]; then
  echo "   sing-box $INSTALLED_VER is installed, but TotalRay is pinned to $VER; reinstalling the pinned version..."
fi
if [ "$INSTALLED_VER" != "$VER" ]; then
  DEB_URL="https://github.com/SagerNet/sing-box/releases/download/v${VER}/sing-box_${VER}_linux_${ARCH}.deb"
  curl -fSL --retry 3 -o /tmp/sing-box.deb "$DEB_URL" || \
  curl -fSL --retry 3 -o /tmp/sing-box.deb "https://gh-proxy.com/${DEB_URL}" || true
  if [ -s /tmp/sing-box.deb ]; then
    dpkg -i /tmp/sing-box.deb || apt-get -f install -y
    rm -f /tmp/sing-box.deb
  fi
fi
command -v sing-box >/dev/null 2>&1 || { echo "sing-box install failed; install it manually and re-run."; exit 1; }
sing-box version

echo "== [3/8] Copying files and building the Python environment..."
install -d /opt/totalray /etc/totalray /var/lib/totalray /etc/sing-box/rules
rm -rf /opt/totalray/totalray
cp -r "$SRC_DIR/totalray" /opt/totalray/totalray
cp "$SRC_DIR/requirements.txt" /opt/totalray/requirements.txt
install -d /opt/totalray/cmd
rm -rf /opt/totalray/cmd/singbox-core
cp -r "$SRC_DIR/cmd/singbox-core" /opt/totalray/cmd/singbox-core
python3 -m venv /opt/totalray/venv
/opt/totalray/venv/bin/pip install -q --upgrade pip
/opt/totalray/venv/bin/pip install -q -r /opt/totalray/requirements.txt
install -d /usr/local/libexec/totalray
if [ -n "$PREBUILT_CORE" ]; then
  echo "   installing prebuilt embedded sing-box core..."
  install -m 0755 "$PREBUILT_CORE" /usr/local/libexec/totalray/singbox-core
else
  echo "   building embedded sing-box core..."
  make -C /opt/totalray/cmd/singbox-core build
  install -m 0755 /opt/totalray/cmd/singbox-core/singbox-core \
    /usr/local/libexec/totalray/singbox-core
fi

cat > /usr/local/bin/totalray <<'WRAPEOF'
#!/usr/bin/env bash
# cd into /opt/totalray first: `python -m totalray` resolves the package
# relative to the current working directory, not to this script's path.
# Without this, the command fails with "No module named totalray" whenever
# it's invoked from any other directory.
cd /opt/totalray && exec /opt/totalray/venv/bin/python -m totalray --config /etc/totalray/config.yaml "$@"
WRAPEOF
chmod +x /usr/local/bin/totalray
install -m 0755 "$SRC_DIR/scripts/update.sh" /usr/local/sbin/totalray-update

[ -f /etc/totalray/config.yaml ] || cp "$SRC_DIR/config.yaml" /etc/totalray/config.yaml

echo "== [4/8] Detecting the network..."
GW="$(ip route show default | awk '/default/{print $3; exit}')"
echo "   interface: $DEF_IFACE | box IP: $BOX_IP | default gateway: $GW"

if [ "$MODE" = "gateway" ]; then
  # This box IS the LAN's gateway/DNS from the clients' point of view, so
  # its own "local_server" (used for Iran-direct DNS + direct-first
  # fetching) is the *router* upstream of it.
  [ -n "$GW" ] && sed -i "s|^  local_server:.*|  local_server: \"$GW\"|" /etc/totalray/config.yaml
else
  # No LAN here - keep whatever resolver this box already uses (its own
  # /etc/resolv.conf), rather than pointing at a cloud provider's gateway
  # IP, which usually isn't a DNS server at all.
  UPSTREAM_DNS="$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
  [ -n "$UPSTREAM_DNS" ] && sed -i "s|^  local_server:.*|  local_server: \"$UPSTREAM_DNS\"|" /etc/totalray/config.yaml
fi

echo "== [5/8] Generating a random proxy password..."
if grep -q '^  password: "CHANGE_ME"' /etc/totalray/config.yaml; then
  # (not `tr ... </dev/urandom | head`: under pipefail that pipe exits 141)
  RANDPASS="$(python3 -c 'import secrets; print(secrets.token_hex(10))')"
  sed -i "s|^  password: \"CHANGE_ME\"|  password: \"$RANDPASS\"|" /etc/totalray/config.yaml
fi

if [ "$MODE" = "gateway" ]; then
  echo "== [6/8] Enabling IP forwarding and dnsmasq..."
  cat > /etc/sysctl.d/99-totalray.conf <<'EOF2'
net.ipv4.ip_forward=1
EOF2
  sysctl -q --system >/dev/null || true

  SUBNET="${BOX_IP%.*}"
  backup_once /etc/dnsmasq.d/pi-gateway.conf
  sed -e "s|__PI_IP__|$BOX_IP|g" \
      -e "s|__RANGE_START__|${SUBNET}.100|g" \
      -e "s|__RANGE_END__|${SUBNET}.200|g" \
      "$SRC_DIR/dnsmasq/pi-gateway.conf" > /etc/dnsmasq.d/pi-gateway.conf
  # This box's own resolver goes straight to the router, not dnsmasq (avoids a loop)
  if [ -n "$GW" ]; then
    backup_once /etc/resolv.conf
    chattr -i /etc/resolv.conf 2>/dev/null || true
    printf 'nameserver %s\n' "$GW" > /etc/resolv.conf
  fi
  systemctl enable --now dnsmasq >/dev/null 2>&1 || true
  systemctl restart dnsmasq
else
  echo "== [6/8] Proxy mode: skipping DHCP/dnsmasq (no LAN to serve)."
fi

echo "== [7/8] Installing services..."
install -m 0644 "$SRC_DIR/systemd/totalray.service" /etc/systemd/system/totalray.service
install -m 0644 "$SRC_DIR/systemd/sing-box.service" /etc/systemd/system/sing-box.service
systemctl daemon-reload
systemctl enable sing-box
systemctl enable totalray
systemctl cat totalray >/dev/null

echo "== [8/8] Downloading the Iran rule-sets..."
totalray update-rules || true

PROXY_PORT="$(awk '/^lan_proxy:/{f=1} f && /port:/{print $2; exit}' /etc/totalray/config.yaml)"
PROXY_USER="$(awk '/^lan_proxy:/{f=1} f && /username:/{gsub(/"/,"",$2); print $2; exit}' /etc/totalray/config.yaml)"
PROXY_PASS="$(awk '/^lan_proxy:/{f=1} f && /password:/{gsub(/"/,"",$2); print $2; exit}' /etc/totalray/config.yaml)"

cat <<DONE

╔══════════════════════════════════════════════════════════════╗
║  Install complete  (mode: $MODE)
╚══════════════════════════════════════════════════════════════╝

Next steps:
  1) Add your subscriptions to the end of /etc/totalray/config.yaml:
       subscriptions:
         - "https://..."
  2) Or with:   sudo totalray add-sub "https://..."
  3) Start the service:   sudo systemctl start totalray
  4) Check status:        sudo totalray status
  5) Future updates:       sudo totalray-update

DONE

if [ "$MODE" = "gateway" ]; then
cat <<DONE
Network (important - pick one):
  a) Turn off the router's DHCP so dnsmasq on this box ($BOX_IP)
     hands out addresses and every device is routed through this
     gateway automatically, or
  b) Keep the router's DHCP, but change its "Default Gateway" field
     (not the router's own LAN IP) to $BOX_IP.
DONE
else
PUB_IP="$(curl -fsSL --max-time 5 https://api.ipify.org || echo "$BOX_IP")"
cat <<DONE
Remote proxy mode - point your devices at this server instead of
installing v2ray-style client configs:

  Server:    $PUB_IP
  Port:      ${PROXY_PORT:-2081}   (SOCKS5 and HTTP on the same port)
  Username:  ${PROXY_USER:-totalray}
  Password:  ${PROXY_PASS:-<see lan_proxy.password in /etc/totalray/config.yaml>}

Set this as the system (or per-app) SOCKS5/HTTP proxy on each device.
Reminders:
  - Open/allow port ${PROXY_PORT:-2081} in this VPS's cloud firewall /
    security group (this script only configures the box itself).
  - The proxy always exits through whichever server is currently in
    pool B (verified) - devices never need to touch a config again.
DONE
fi

cat <<DONE

Logs:  journalctl -u totalray -f   |   journalctl -u sing-box -f
DONE
