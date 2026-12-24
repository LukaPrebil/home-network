#!/bin/bash
# Install the USB-C uplink wait fix and udev retry service for Europa.
# Used as the PVE answer-file first-boot hook (before network) and by the
# proxmox Ansible role after convergence. Idempotent: it only rewrites changed
# files and reports "updated" when something changed.
set -euo pipefail

INTERFACE=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [--interface IFACE]

Without --interface the uplink is read from vmbr0 bridge-ports in
/etc/network/interfaces, falling back to the first enx* netdev.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --interface) INTERFACE="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

discover_interface() {
  if [ -r /etc/network/interfaces ]; then
    awk '
      /^[[:space:]]*iface[[:space:]]+vmbr0[[:space:]]+inet[[:space:]]+/ { in_vmbr0=1; next }
      /^[[:space:]]*iface[[:space:]]+/ { in_vmbr0=0 }
      in_vmbr0 && /^[[:space:]]*bridge-ports[[:space:]]+/ {
        for (i = 2; i <= NF; i++) {
          if ($i != "none") { print $i; exit }
        }
      }
    ' /etc/network/interfaces
  fi
}

if [ -z "$INTERFACE" ]; then
  INTERFACE="$(discover_interface || true)"
fi
if [ -z "$INTERFACE" ]; then
  for path in /sys/class/net/enx*; do
    if [ -d "$path" ]; then
      INTERFACE="$(basename "$path")"
      break
    fi
  done
fi
if [ -z "$INTERFACE" ]; then
  echo "europa-first-boot-hook: could not determine vmbr0 uplink interface" >&2
  exit 1
fi
case "$INTERFACE" in
  *[!A-Za-z0-9_.:-]*)
    echo "europa-first-boot-hook: unsafe interface name: $INTERFACE" >&2
    exit 1
    ;;
esac

CHANGED=0

ensure_file() {
  local path="$1" mode="$2" tmp
  tmp="$(mktemp /run/europa-first-boot.XXXXXX)"
  cat > "$tmp"
  if [ -f "$path" ] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    if [ "$(stat -c '%a' "$path")" != "${mode#0}" ]; then
      chmod "$mode" "$path"
      CHANGED=1
    fi
    return 0
  fi
  install -d -m 0755 "$(dirname "$path")"
  install -o root -g root -m "$mode" "$tmp" "$path"
  rm -f "$tmp"
  CHANGED=1
}

ensure_file /usr/local/sbin/proxmox-wait-primary-interface.sh 0755 <<'EOF'
#!/bin/bash
# Managed by scripts/europa-first-boot-hook.sh.
# Wait for the uplink NIC to enumerate before ifupdown2 configures vmbr0.
set -euo pipefail

iface="${1:?usage: $0 <interface> [timeout-seconds]}"
timeout="${2:-60}"

for ((waited = 0; waited < timeout; waited++)); do
  if [[ -d "/sys/class/net/${iface}" ]]; then
    exit 0
  fi
  sleep 1
done

msg="interface ${iface} did not appear within ${timeout}s"
logger -t proxmox-wait-primary-interface "${msg}" || true
echo "proxmox-wait-primary-interface: ${msg}" >&2
exit 1
EOF

for unit in ifupdown2-pre.service networking.service; do
  ensure_file "/etc/systemd/system/${unit}.d/10-wait-primary-interface.conf" 0644 <<EOF
# Managed by scripts/europa-first-boot-hook.sh.
[Service]
ExecStartPre=/usr/local/sbin/proxmox-wait-primary-interface.sh ${INTERFACE} 60
EOF
done

ensure_file /usr/local/sbin/proxmox-usbc-net-retry.sh 0755 <<'EOF'
#!/bin/bash
# Managed by scripts/europa-first-boot-hook.sh.
# Restart Proxmox networking if the uplink appears after boot or is replugged
# and vmbr0 still has no IPv4 address.
set -euo pipefail

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

iface="${1:?usage: $0 <interface>}"

for ((i = 0; i < 60; i++)); do
  [[ -d "/sys/class/net/${iface}" ]] && break
  sleep 1
done
if [[ ! -d "/sys/class/net/${iface}" ]]; then
  logger -t proxmox-usbc-net-retry "interface ${iface} still absent after 60s" || true
  exit 0
fi

if ip -4 addr show dev vmbr0 2>/dev/null | grep -q 'inet '; then
  exit 0
fi

for ((i = 0; i < 60; i++)); do
  state="$(systemctl show -p ActiveState --value networking.service 2>/dev/null || echo unknown)"
  [[ "$state" != "activating" ]] && break
  sleep 1
done

if ip -4 addr show dev vmbr0 2>/dev/null | grep -q 'inet '; then
  exit 0
fi

logger -t proxmox-usbc-net-retry "vmbr0 has no IPv4 after ${iface} appeared; restarting networking" || true
systemctl restart ifupdown2-pre.service || true
systemctl restart networking.service || true
EOF

ensure_file /etc/systemd/system/proxmox-usbc-net-retry.service 0644 <<EOF
# Managed by scripts/europa-first-boot-hook.sh.
[Unit]
Description=Retry Proxmox networking when the USB-C uplink appears
After=networking.service
Wants=networking.service
StartLimitIntervalSec=60
StartLimitBurst=3

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/proxmox-usbc-net-retry.sh ${INTERFACE}
NoNewPrivileges=yes
ProtectHome=yes
PrivateTmp=yes
ProtectSystem=full
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes

[Install]
WantedBy=multi-user.target
EOF

ensure_file /etc/udev/rules.d/90-proxmox-usbc-net-retry.rules 0644 <<EOF
# Managed by scripts/europa-first-boot-hook.sh.
ACTION=="add", SUBSYSTEM=="net", KERNEL=="${INTERFACE}", TAG+="systemd", ENV{SYSTEMD_WANTS}+="proxmox-usbc-net-retry.service"
EOF

if [ -f /etc/ssh/sshd_config ] && \
   grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf[[:space:]]*$' /etc/ssh/sshd_config; then
  ensure_file /etc/ssh/sshd_config.d/10-europa-hardening.conf 0644 <<'EOF'
# Managed by scripts/europa-first-boot-hook.sh.
# Keep key-only SSH before the first common-role converge. PermitRootLogin is
# left to the common role so its per-host setting is not overridden here.
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
EOF
else
  rm -f /etc/ssh/sshd_config.d/10-europa-hardening.conf
  echo "europa-first-boot-hook: warning: sshd_config does not include sshd_config.d; leaving SSH hardening to the common role" >&2
fi

# No sshd reload here: the first-boot hook runs before network, so sshd reads
# this drop-in on startup; the common role's handler reloads ssh after converge.
if [ "$CHANGED" -eq 1 ]; then
  systemctl daemon-reload || true
  if command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules || true
  fi
fi
if ! systemctl enable proxmox-usbc-net-retry.service >/dev/null 2>&1; then
  echo "europa-first-boot-hook: error: could not enable proxmox-usbc-net-retry.service" >&2
  exit 1
fi

if [ "$CHANGED" -eq 1 ]; then
  echo "europa-first-boot-hook: updated for ${INTERFACE}"
else
  echo "europa-first-boot-hook: no change for ${INTERFACE}"
fi
