#!/usr/bin/env bash
# Uninstall TotalRay - database and configs are kept unless --purge is given
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Please run with sudo."; exit 1; }

systemctl disable --now totalray 2>/dev/null || true
systemctl disable --now sing-box 2>/dev/null || true
rm -f /etc/systemd/system/totalray.service /etc/systemd/system/sing-box.service
rm -f /usr/local/bin/totalray /usr/local/sbin/totalray-update
rm -rf /usr/local/libexec/totalray
rm -f /etc/dnsmasq.d/pi-gateway.conf /etc/sysctl.d/99-totalray.conf
# Restore files install.sh backed up before overwriting them.
if [ -f /etc/dnsmasq.d/pi-gateway.conf.totalray-backup ]; then
  mv /etc/dnsmasq.d/pi-gateway.conf.totalray-backup /etc/dnsmasq.d/pi-gateway.conf
  echo "Restored the pre-TotalRay /etc/dnsmasq.d/pi-gateway.conf"
fi
if [ -f /etc/resolv.conf.totalray-backup ]; then
  chattr -i /etc/resolv.conf 2>/dev/null || true
  cp -a /etc/resolv.conf.totalray-backup /etc/resolv.conf
  rm -f /etc/resolv.conf.totalray-backup
  echo "Restored the pre-TotalRay /etc/resolv.conf"
fi
systemctl daemon-reload
systemctl restart dnsmasq 2>/dev/null || true

if [ "${1:-}" = "--purge" ]; then
  rm -rf /opt/totalray /etc/totalray /var/lib/totalray /etc/sing-box
  echo "Fully removed (including data)."
else
  rm -rf /opt/totalray
  echo "Removed. Data under /etc/totalray and /var/lib/totalray was kept."
fi
echo "Note: if you had turned off the router's DHCP, turn it back on."
echo "Note: IP forwarding (set by TotalRay) stays on until the next reboot."
