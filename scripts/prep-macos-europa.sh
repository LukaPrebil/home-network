#!/usr/bin/env bash
# Prepare a MacBook Pro 16" 2019 (MacBookPro16,1) for dual-boot Proxmox VE 9.
# Run locally on the Mac or over SSH. This script holds no secret material.
#
# Usage:
#   bash prep-macos-europa.sh [--disk disk0] [--keep-gb 120] [--iso-dir DIR]
#                             [--apply] [--skip-iso]
#
# Without --apply the script only checks the APFS container, downloads the PVE
# ISO and prints the manual Recovery-mode gate. --apply (as root) shrinks the
# APFS container and leaves the trailing free space for the Proxmox manual
# partition installer. Re-running is safe: it skips an ISO with the expected
# checksum and a container already at or below the requested size.
set -euo pipefail

export LC_ALL=C

PVE_ISO_VERSION="9.3-1"
PVE_ISO_URL="https://download.proxmox.com/iso/proxmox-ve_${PVE_ISO_VERSION}.iso"
PVE_ISO_SHA256="cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36"

DISK="disk0"
KEEP_GB=120
MIN_FREE_GB=64
ISO_DIR="/Users/Shared/pve-iso"
APPLY=0
SKIP_ISO=0
GIB=$((1024 * 1024 * 1024))

usage() {
  cat <<EOF
Prepare this MacBook for a Proxmox VE 9 partition.

Usage: $(basename "$0") [options]

  --disk DISK       internal whole disk to shrink (default: disk0)
  --keep-gb N       GiB to keep for the APFS container (default: $KEEP_GB)
  --iso-dir DIR     where to download the Proxmox ISO (default: $ISO_DIR)
  --apply           actually shrink the APFS container (requires root)
  --skip-iso        skip downloading the Proxmox ISO
  --help            show this help

Without --apply the partition map is not changed.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --disk) DISK="$2"; shift 2 ;;
    --keep-gb) KEEP_GB="$2"; shift 2 ;;
    --iso-dir) ISO_DIR="$2"; shift 2 ;;
    --apply) APPLY=1; shift ;;
    --skip-iso) SKIP_ISO=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$DISK" in
  /dev/*) DISK="${DISK#/dev/}" ;;
esac
case "$DISK" in
  disk[0-9]|disk[0-9][0-9]) ;;
  *) echo "error: --disk must be a whole disk identifier such as disk0 (got '$DISK')" >&2; exit 2 ;;
esac
case "$KEEP_GB" in
  ''|*[!0-9]*) echo "error: --keep-gb must be a positive integer (got '$KEEP_GB')" >&2; exit 2 ;;
esac
if [ "$KEEP_GB" -lt 64 ]; then
  echo "error: --keep-gb $KEEP_GB is too small for macOS; use at least 64" >&2
  exit 2
fi

if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: this script only runs on macOS" >&2
  exit 1
fi
for cmd in diskutil plutil df; do
  command -v "$cmd" >/dev/null || { echo "error: missing required command: $cmd" >&2; exit 1; }
done

if ! diskutil info "$DISK" >/dev/null 2>&1; then
  echo "error: disk $DISK not found" >&2
  exit 1
fi
if [ "$(diskutil info -plist "$DISK" | plutil -extract Internal raw -o - - 2>/dev/null || true)" != "true" ]; then
  echo "error: $DISK is not an internal disk; refusing to repartition it" >&2
  exit 1
fi

APFS_PARTITION="$(diskutil list "$DISK" | awk '/Apple_APFS Container/ {print $NF; exit}')"
if [ -z "$APFS_PARTITION" ]; then
  echo "error: no Apple_APFS container found on $DISK" >&2
  diskutil list "$DISK" >&2
  exit 1
fi

TARGET_BYTES=$((KEEP_GB * GIB))
LIMITS="$(diskutil apfs resizeContainer "$APFS_PARTITION" limits -plist)"
CURRENT_SIZE="$(plutil -extract CurrentSize raw -o - - <<< "$LIMITS")"
MIN_SIZE="$(plutil -extract MinimumSizePreferred raw -o - - <<< "$LIMITS" 2>/dev/null || plutil -extract MinimumSize raw -o - - <<< "$LIMITS")"

if [ "$TARGET_BYTES" -lt "$MIN_SIZE" ]; then
  echo "error: keeping ${KEEP_GB} GiB is below the APFS minimum of $((MIN_SIZE / GIB)) GiB" >&2
  echo "       re-run with --keep-gb $(( (MIN_SIZE + GIB - 1) / GIB ))" >&2
  exit 1
fi

echo "Disk:            $DISK (internal)"
echo "APFS partition:  $APFS_PARTITION"
echo "Current size:    $((CURRENT_SIZE / GIB)) GiB"
echo "Minimum size:    $((MIN_SIZE / GIB)) GiB"
echo "Requested keep:  ${KEEP_GB} GiB"
echo "Host volume usage:"
df -h / | sed 's/^/  /'

if [ "$CURRENT_SIZE" -gt "$TARGET_BYTES" ]; then
  FREE_AFTER_GB=$(( (CURRENT_SIZE - TARGET_BYTES) / GIB ))
  echo "Free space after shrink: ${FREE_AFTER_GB} GiB"
  if [ "$FREE_AFTER_GB" -lt "$MIN_FREE_GB" ]; then
    echo "error: shrinking to ${KEEP_GB} GiB leaves only ${FREE_AFTER_GB} GiB for Proxmox (need at least ${MIN_FREE_GB} GiB)" >&2
    exit 1
  fi
else
  FREE_AFTER_GB=0
  echo "APFS container is already at or below ${KEEP_GB} GiB; no shrink needed"
fi

if [ "$APPLY" -eq 1 ]; then
  if [ "$(id -u)" -ne 0 ]; then
    echo "error: --apply needs root; run with sudo" >&2
    exit 1
  fi
  if [ "$CURRENT_SIZE" -gt "$TARGET_BYTES" ]; then
    echo "Shrinking $APFS_PARTITION to ${TARGET_BYTES} bytes (${KEEP_GB} GiB)..."
    diskutil apfs resizeContainer "$APFS_PARTITION" "$TARGET_BYTES"
  fi
  echo "Partition map after resize:"
  diskutil list "$DISK" | sed 's/^/  /'
  if ! diskutil list "$DISK" | grep -qi 'free space'; then
    echo "warning: no '(free space)' entry found on $DISK after resize" >&2
  fi
else
  echo
  echo "Check-only mode: partition map unchanged. Re-run with sudo ... --apply to shrink."
fi

if [ "$SKIP_ISO" -eq 0 ]; then
  for cmd in curl shasum; do
    command -v "$cmd" >/dev/null || { echo "error: missing required command: $cmd" >&2; exit 1; }
  done
  ISO_PATH="$ISO_DIR/proxmox-ve_${PVE_ISO_VERSION}.iso"
  mkdir -p "$ISO_DIR"
  if [ -f "$ISO_PATH" ] && echo "${PVE_ISO_SHA256}  ${ISO_PATH}" | shasum -a 256 -c - >/dev/null 2>&1; then
    echo "ISO already present and verified: $ISO_PATH"
  else
    echo "Downloading $PVE_ISO_URL -> $ISO_PATH"
    curl --fail --location --retry 3 --continue-at - --output "${ISO_PATH}.part" "$PVE_ISO_URL"
    echo "${PVE_ISO_SHA256}  ${ISO_PATH}.part" | shasum -a 256 -c -
    mv "${ISO_PATH}.part" "$ISO_PATH"
    echo "Verified ISO: $ISO_PATH"
  fi
else
  echo "Skipping ISO download (--skip-iso)"
fi

cat <<'EOF'

Manual gate: T2 Secure Boot in macOS Recovery (not reachable over SSH)
1. Shut down the MacBook.
2. Press and hold the Touch ID / power button until the startup options
   appear, then choose Options > Continue. (If that does not appear, boot with
   Command-R held.)
3. Open Utilities > Startup Security Utility.
4. Set Secure Boot to No Security and External Boot to Allow booting from
   external media.
5. Shut down, attach the USB-C Ethernet adapter and a USB keyboard, and boot
   the prepared Proxmox USB installer. The internal keyboard and trackpad may
   not work in the installer.
6. Install Proxmox with the values in scripts/europa-answer.toml: hostname
   europa, 192.168.30.151/24, gateway 192.168.30.1, DNS 192.168.30.145. The
   automated install path claims the whole disk; use the manual partition
   installer over the free space for the dual-boot path. Render the placeholder
   root password and SSH key in the answer file outside the repo first.

After the install, set primary_interface in ansible/host_vars/europa.yml from
`ip -br link` and run the bootstrap converge as root:
  cd ansible && ansible-playbook site.yml --limit europa --tags common -u root
EOF
