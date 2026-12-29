#!/usr/bin/env bash
# Update an installed TotalRay instance from the latest origin/main.
# Run: sudo /usr/local/sbin/totalray-update
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "Please run with sudo." >&2; exit 1; }

REPO_URL="${TOTALRAY_REPO_URL:-https://github.com/GrayHatAli/TotalRay.git}"
REPO_BASE="${REPO_URL%.git}"
INSTALL_DIR="/opt/totalray"
SERVICE="totalray.service"
SINGBOX_SERVICE="sing-box.service"
TMP_DIR="$(mktemp -d -t totalray-update.XXXXXX)"
SERVICE_WAS_ACTIVE=0
SINGBOX_WAS_ACTIVE=0

cleanup() {
  rc=$?
  if [ "$SERVICE_WAS_ACTIVE" -eq 1 ] && ! systemctl is-active --quiet "$SERVICE"; then
    systemctl start "$SERVICE" >/dev/null 2>&1 || true
  fi
  if [ "$SINGBOX_WAS_ACTIVE" -eq 1 ] && ! systemctl is-active --quiet "$SINGBOX_SERVICE"; then
    systemctl start "$SINGBOX_SERVICE" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
  exit "$rc"
}
trap cleanup EXIT

# Offline mode (GitHub unreachable from the Pi): point TOTALRAY_SRC_DIR at an
# already-extracted source tree, and TOTALRAY_PREBUILT_CORE at a singbox-core
# binary cross-compiled elsewhere (the Pi has no Go toolchain).
if [ -n "${TOTALRAY_SRC_DIR:-}" ]; then
  echo "== Using local source tree $TOTALRAY_SRC_DIR"
  SRC_DIR="$TOTALRAY_SRC_DIR"
  [ -d "$SRC_DIR/totalray" ] || { echo "$SRC_DIR is not a TotalRay tree." >&2; exit 1; }
else
  echo "== Downloading latest TotalRay from main..."
  curl -fsSL --retry 3 \
    "${REPO_BASE%/}/archive/refs/heads/main.tar.gz" \
    -o "$TMP_DIR/totalray.tar.gz"
  tar -xzf "$TMP_DIR/totalray.tar.gz" -C "$TMP_DIR"
  SRC_DIR="$(find "$TMP_DIR" -mindepth 1 -maxdepth 1 -type d -name 'TotalRay-*' -print -quit)"
  [ -n "$SRC_DIR" ] || { echo "Could not unpack the TotalRay source." >&2; exit 1; }
fi

# Check every prerequisite BEFORE stopping any service, so a missing
# toolchain can never cause an avoidable outage.
PREBUILT_CORE="${TOTALRAY_PREBUILT_CORE:-}"
if [ -n "$PREBUILT_CORE" ]; then
  [ -x "$PREBUILT_CORE" ] || { echo "Prebuilt core $PREBUILT_CORE is not executable." >&2; exit 1; }
elif ! command -v go >/dev/null 2>&1; then
  # No Go on this box: try the prebuilt core from the release matching the
  # downloaded source's VERSION file, checksum-verified, before giving up.
  ARCH="$(dpkg --print-architecture 2>/dev/null || echo unknown)"
  VERSION=""
  [ -f "$SRC_DIR/VERSION" ] && VERSION="$(tr -d ' \t\r\n' < "$SRC_DIR/VERSION")"
  ASSET="singbox-core-linux-${ARCH}"
  BASE="https://github.com/GrayHatAli/TotalRay/releases/download/v${VERSION}"
  if [ -n "$VERSION" ] \
     && curl -fsSL --retry 3 -o "$TMP_DIR/$ASSET" "$BASE/$ASSET" \
     && curl -fsSL --retry 3 -o "$TMP_DIR/SHA256SUMS" "$BASE/SHA256SUMS" \
     && (cd "$TMP_DIR" && grep " ${ASSET}$" SHA256SUMS | sha256sum -c - >/dev/null 2>&1); then
    chmod +x "$TMP_DIR/$ASSET"
    PREBUILT_CORE="$TMP_DIR/$ASSET"
    echo "== Using prebuilt core from release v${VERSION} (checksum verified)"
  else
    echo "Go is required to build the embedded sing-box core, and the prebuilt download failed (or set TOTALRAY_PREBUILT_CORE)." >&2
    exit 1
  fi
fi

[ -d "$INSTALL_DIR/venv" ] || {
  echo "Missing $INSTALL_DIR/venv; run scripts/install.sh first." >&2
  exit 1
}

# Build the core BEFORE stopping anything: compiling on a Pi takes minutes,
# and the LAN has no internet while the gateway services are stopped. A
# failed build now exits here, with the running install untouched.
if [ -n "$PREBUILT_CORE" ]; then
  CORE_BIN="$PREBUILT_CORE"
else
  echo "== Building the embedded sing-box core (the gateway keeps running)..."
  make -C "$SRC_DIR/cmd/singbox-core" build
  CORE_BIN="$SRC_DIR/cmd/singbox-core/singbox-core"
fi

echo "== Stopping TotalRay..."
if systemctl is-active --quiet "$SERVICE"; then
  SERVICE_WAS_ACTIVE=1
  systemctl stop "$SERVICE"
fi
if systemctl is-active --quiet "$SINGBOX_SERVICE"; then
  SINGBOX_WAS_ACTIVE=1
  systemctl stop "$SINGBOX_SERVICE"
fi

echo "== Installing application files..."
rm -rf "$INSTALL_DIR/totalray"
cp -a "$SRC_DIR/totalray" "$INSTALL_DIR/totalray"
cp "$SRC_DIR/requirements.txt" "$INSTALL_DIR/requirements.txt"
rm -rf "$INSTALL_DIR/cmd/singbox-core"
mkdir -p "$INSTALL_DIR/cmd"
cp -a "$SRC_DIR/cmd/singbox-core" "$INSTALL_DIR/cmd/singbox-core"

# Keep the existing configuration, database, rule-sets, and sing-box files.
echo "== Updating Python dependencies..."
"$INSTALL_DIR/venv/bin/pip" install -q -r "$INSTALL_DIR/requirements.txt"
install -d /usr/local/libexec/totalray
install -m 0755 "$CORE_BIN" /usr/local/libexec/totalray/singbox-core

install -m 0644 "$SRC_DIR/systemd/totalray.service" \
  /etc/systemd/system/totalray.service
install -m 0644 "$SRC_DIR/systemd/sing-box.service" \
  /etc/systemd/system/sing-box.service
systemctl daemon-reload
systemctl enable "$SERVICE" >/dev/null
systemctl enable "$SINGBOX_SERVICE" >/dev/null

echo "== Starting TotalRay..."
systemctl start "$SERVICE"
systemctl --no-pager --full status "$SERVICE" | sed -n '1,12p'
echo "Update complete. Configuration and runtime data were preserved."
