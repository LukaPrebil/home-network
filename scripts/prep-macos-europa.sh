#!/usr/bin/env bash
# Prepare Europa (MacBookPro16,1) for a full-disk Proxmox VE 9 install.
# Runs on the operator's control Mac, drives the MacBook checks over SSH and
# prepares the answer file + install ISO on Titan. No secrets live in this script.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

MACBOOK=""
TITAN="ansible_user@192.168.30.128"
TITAN_KEY="$HOME/.ssh/homelab_ansible"
EXPORTS_PATH="/root/europa-exports"
FIRMWARE_PATH="/root/europa-wifi-firmware/firmware.tar"
WORK_DIR="/root/europa-install"
WRITE_USB=0
YES_DESTROY=0
USB_DEVICE=""
USB_DISK=""
PVE_ISO_VERSION="9.3-1"
PVE_ISO_URL="https://download.proxmox.com/iso/proxmox-ve_${PVE_ISO_VERSION}.iso"
PVE_ISO_SHA256="cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36"
FW_SCRIPT_URL="https://raw.githubusercontent.com/t2linux/wiki/0a60cf22516c49a445c5edd1b3910f158dbc92f5/docs/tools/firmware.sh"
FW_SCRIPT_SHA256="f6b84f9a467fe5a0ba7332b3131f947844db480aed1dd4eed8ebbbc7ee04a340"
TMP_DIR=""
REMOTE_ANSWER=""
REMOTE_HOOK=""

usage() {
  cat <<EOF
Prepare Europa for a full-disk Proxmox VE 9 install.

Usage: $(basename "$0") --macbook USER@HOST [options]

Required:
  --macbook USER@HOST  SSH target for the macOS MacBook (uses your SSH config)

Options:
  --titan USER@HOST       SSH target for Titan (default: $TITAN)
  --titan-key PATH        SSH key for Titan (default: $TITAN_KEY)
  --exports-path PATH     staged certificate/password exports on Titan (default: $EXPORTS_PATH)
  --firmware-path PATH    staged Wi-Fi firmware tarball on Titan (default: $FIRMWARE_PATH)
  --work-dir PATH         Titan work directory (default: $WORK_DIR)
  --write-usb             copy the prepared ISO and write the USB drive
  --usb-device DEVICE     external whole disk for --write-usb (for example /dev/diskN)
  --yes-destroy           confirm the USB whole disk will be erased (required with --write-usb)
  --help                  show this help

This script never touches the MacBook disk. The full-disk wipe happens later
when the prepared USB installer boots.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --macbook) MACBOOK="$2"; shift 2 ;;
    --titan) TITAN="$2"; shift 2 ;;
    --titan-key) TITAN_KEY="$2"; shift 2 ;;
    --exports-path) EXPORTS_PATH="$2"; shift 2 ;;
    --firmware-path) FIRMWARE_PATH="$2"; shift 2 ;;
    --work-dir) WORK_DIR="$2"; shift 2 ;;
    --write-usb) WRITE_USB=1; shift ;;
    --usb-device) USB_DEVICE="$2"; shift 2 ;;
    --yes-destroy) YES_DESTROY=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ -z "$MACBOOK" ]; then
  echo "error: --macbook USER@HOST is required" >&2
  usage >&2
  exit 2
fi
if [ "$WRITE_USB" -eq 1 ]; then
  if [ -z "$USB_DEVICE" ]; then
    echo "error: --write-usb requires --usb-device /dev/diskN" >&2
    exit 2
  fi
  if [ "$YES_DESTROY" -ne 1 ]; then
    echo "error: --write-usb also requires --yes-destroy (the whole USB disk will be erased)" >&2
    exit 2
  fi
  USB_DISK="${USB_DEVICE#/dev/}"
  case "$USB_DISK" in
    disk[0-9]|disk[0-9][0-9]) ;;
    *) echo "error: --usb-device must be a whole disk such as /dev/disk4" >&2; exit 2 ;;
  esac
fi
if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: run this script on the macOS control Mac" >&2
  exit 1
fi
for cmd in ssh sops openssl python3 curl shasum; do
  command -v "$cmd" >/dev/null || { echo "error: missing local command: $cmd" >&2; exit 1; }
done
if [ "$WRITE_USB" -eq 1 ]; then
  for cmd in hdiutil diskutil plutil sudo; do
    command -v "$cmd" >/dev/null || { echo "error: missing local command: $cmd" >&2; exit 1; }
  done
fi
if [ ! -r "$TITAN_KEY" ]; then
  echo "error: Titan SSH key not readable: $TITAN_KEY" >&2
  exit 1
fi
for path in \
  "$ROOT_DIR/scripts/europa-answer.toml" \
  "$ROOT_DIR/scripts/europa-first-boot-hook.sh" \
  "$ROOT_DIR/ansible/group_vars/all/secrets.sops.yml"; do
  [ -r "$path" ] || { echo "error: missing repo file: $path" >&2; exit 1; }
done

TITAN_SSH=(ssh -i "$TITAN_KEY" -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=15)
MACBOOK_SSH=(ssh -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=15)
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/europa-prep.XXXXXX")"
chmod 700 "$TMP_DIR"
umask 077

cleanup() {
  if [ -n "$REMOTE_ANSWER" ]; then
    ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n rm -f $(printf '%q' "$REMOTE_ANSWER")" >/dev/null 2>&1 || true
  fi
  if [ -n "$REMOTE_HOOK" ]; then
    ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n rm -f $(printf '%q' "$REMOTE_HOOK")" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

echo "==> Checking MacBook ($MACBOOK)"
"${MACBOOK_SSH[@]}" "$MACBOOK" 'bash -s' <<'REMOTE'
set -e
sw_vers
df -h /
gw=$(route -n get default 2>/dev/null | awk '/gateway:/ {print $2}')
[ -n "${gw:-}" ] && echo "default gateway: $gw"
if [ -n "${gw:-}" ] && ! ping -c 1 -t 3 "$gw" >/dev/null 2>&1; then
  echo "error: MacBook cannot ping its default gateway $gw" >&2
  exit 1
fi
if ! nc -z -w 4 192.168.30.128 8006 >/dev/null 2>&1; then
  echo "error: MacBook cannot reach Titan pveproxy port at 192.168.30.128:8006" >&2
  exit 1
fi
echo "MacBook network checks passed"
REMOTE

echo "==> Checking Titan exports and work space"
ssh "${TITAN_SSH[@]}" "$TITAN" \
  "sudo -n env WORK_DIR=$(printf '%q' "$WORK_DIR") EXPORTS_PATH=$(printf '%q' "$EXPORTS_PATH") bash -s" <<'REMOTE'
set -euo pipefail
umask 077
mkdir -p "$WORK_DIR"
chmod 700 "$WORK_DIR"
avail_kb=$(df -Pk "$WORK_DIR" | awk 'NR==2 {print $4}')
need_kb=$((5 * 1024 * 1024))
if [ "${avail_kb:-0}" -lt "$need_kb" ]; then
  echo "error: Titan work dir $WORK_DIR has ${avail_kb:-0} KiB free; need at least 5 GiB" >&2
  exit 1
fi
if [ ! -d "$EXPORTS_PATH" ]; then
  echo "error: exports directory missing on Titan: $EXPORTS_PATH" >&2
  exit 1
fi
dir_meta=$(stat -c '%U:%a' "$EXPORTS_PATH")
if [ "$dir_meta" != "root:700" ]; then
  echo "error: $EXPORTS_PATH must be root:700 (got $dir_meta)" >&2
  exit 1
fi
if find "$EXPORTS_PATH" -maxdepth 1 -type l | grep -q .; then
  echo "error: symlinks are not allowed in $EXPORTS_PATH" >&2
  exit 1
fi
bad_meta="$(find "$EXPORTS_PATH" -maxdepth 1 -type f -printf '%u:%m\n')"
if [ -n "$bad_meta" ] && printf '%s\n' "$bad_meta" | grep -Ev '^root:(600|400)$' | grep -q .; then
  echo "error: all files in $EXPORTS_PATH must be root-owned mode 600 or 400" >&2
  exit 1
fi
p12=$(find "$EXPORTS_PATH" -maxdepth 1 -type f -name '*.p12' -size +0c | wc -l | tr -d ' ')
csv=$(find "$EXPORTS_PATH" -maxdepth 1 -type f -iname '*password*.csv' -size +0c | wc -l | tr -d ' ')
if [ "$p12" -lt 2 ] || [ "$csv" -lt 1 ]; then
  echo "error: $EXPORTS_PATH needs at least two non-empty .p12 files and one non-empty *password*.csv (found p12=$p12 csv=$csv)" >&2
  exit 1
fi
echo "Titan exports verified: p12=$p12 csv=$csv; work free=${avail_kb} KiB"
REMOTE

echo "==> Ensuring Titan install tools are present"
ssh "${TITAN_SSH[@]}" "$TITAN" 'sudo -n bash -s' <<'REMOTE'
set -euo pipefail
if ! command -v proxmox-auto-install-assistant >/dev/null 2>&1 || ! command -v xorriso >/dev/null 2>&1; then
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y proxmox-auto-install-assistant xorriso
fi
command -v proxmox-auto-install-assistant >/dev/null
command -v xorriso >/dev/null
echo "Titan install tools ready"
REMOTE

echo "==> Checking Wi-Fi firmware staging on Titan"
if ssh "${TITAN_SSH[@]}" "$TITAN" \
  "sudo -n env FIRMWARE_PATH=$(printf '%q' "$FIRMWARE_PATH") bash -s" <<'REMOTE'
[ -f "$FIRMWARE_PATH" ] && [ ! -L "$FIRMWARE_PATH" ] && [ -s "$FIRMWARE_PATH" ]
REMOTE
then
  echo "Wi-Fi firmware already staged: $FIRMWARE_PATH"
else
  echo "Extracting Wi-Fi firmware from the MacBook (T2 Linux firmware script Method 2)"
  FW_SCRIPT_LOCAL="$TMP_DIR/europa-firmware.sh"
  curl --proto '=https' --fail --location --retry 3 --output "$FW_SCRIPT_LOCAL" "$FW_SCRIPT_URL"
  echo "${FW_SCRIPT_SHA256}  ${FW_SCRIPT_LOCAL}" | shasum -a 256 -c -
  "${MACBOOK_SSH[@]}" "$MACBOOK" 'bash -s' <<'REMOTE'
set -e
if [ ! -x /Library/Developer/CommandLineTools/usr/bin/python3 ] && \
   [ ! -x /Applications/Xcode.app/Contents/Developer/usr/bin/python3 ] && \
   ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 or Xcode command line tools are required for T2 firmware extraction" >&2
  exit 1
fi
REMOTE
  MACBOOK_FW_SCRIPT="$("${MACBOOK_SSH[@]}" "$MACBOOK" 'mktemp /tmp/europa-firmware.XXXXXX')"
  "${MACBOOK_SSH[@]}" "$MACBOOK" "cat > $(printf '%q' "$MACBOOK_FW_SCRIPT") && chmod 700 $(printf '%q' "$MACBOOK_FW_SCRIPT")" < "$FW_SCRIPT_LOCAL"
  if ! "${MACBOOK_SSH[@]}" "$MACBOOK" "bash -s" <<REMOTE
set -e
trap 'rm -f $(printf '%q' "$MACBOOK_FW_SCRIPT")" EXIT INT TERM HUP
rm -f "\$HOME/Downloads/firmware.tar"
log=\$(mktemp /tmp/europa-firmware-log.XXXXXX)
trap 'rm -f $(printf '%q' "$MACBOOK_FW_SCRIPT") "\$log"' EXIT INT TERM HUP
if ! printf '2\n' | /bin/bash $(printf '%q' "$MACBOOK_FW_SCRIPT") >"\$log" 2>&1; then
  cat "\$log" >&2
  exit 1
fi
test -s "\$HOME/Downloads/firmware.tar" || { cat "\$log" >&2; exit 1; }
REMOTE
  then
    "${MACBOOK_SSH[@]}" "$MACBOOK" "rm -f $(printf '%q' "$MACBOOK_FW_SCRIPT")" >/dev/null 2>&1 || true
    echo "error: T2 firmware extraction failed on the MacBook" >&2
    exit 1
  fi
  FW_PART="${FIRMWARE_PATH}.part"
  FW_DIR="$(dirname "$FIRMWARE_PATH")"
  ssh "${TITAN_SSH[@]}" "$TITAN" \
    "sudo -n install -d -m 0700 $(printf '%q' "$FW_DIR") && sudo -n chmod 0700 $(printf '%q' "$FW_DIR") && sudo -n install -m 0600 /dev/null $(printf '%q' "$FW_PART")"
  if ! "${MACBOOK_SSH[@]}" "$MACBOOK" 'cat "$HOME/Downloads/firmware.tar"' | \
    ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n tee -- $(printf '%q' "$FW_PART") >/dev/null"; then
    ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n rm -f $(printf '%q' "$FW_PART")" >/dev/null 2>&1 || true
    echo "error: failed to stream firmware tarball to Titan" >&2
    exit 1
  fi
  ssh "${TITAN_SSH[@]}" "$TITAN" \
    "sudo -n env FW_PART=$(printf '%q' "$FW_PART") FIRMWARE_PATH=$(printf '%q' "$FIRMWARE_PATH") bash -s" <<'REMOTE'
set -euo pipefail
umask 077
if [ ! -f "$FW_PART" ] || [ -L "$FW_PART" ] || [ ! -s "$FW_PART" ]; then
  rm -f "$FW_PART"
  echo "error: extracted firmware tarball is empty or not a regular file" >&2
  exit 1
fi
chmod 0600 "$FW_PART"
mv -f "$FW_PART" "$FIRMWARE_PATH"
sha256sum "$FIRMWARE_PATH" | awk '{print $1}' > "${FIRMWARE_PATH}.sha256"
chmod 0600 "${FIRMWARE_PATH}.sha256"
echo "Wi-Fi firmware staged: $(stat -c '%s' "$FIRMWARE_PATH") bytes"
REMOTE
  ssh "${MACBOOK_SSH[@]}" "$MACBOOK" 'rm -f "$HOME/Downloads/firmware.tar"' >/dev/null 2>&1 || true
fi

echo "==> Downloading and verifying PVE $PVE_ISO_VERSION ISO on Titan"
ssh "${TITAN_SSH[@]}" "$TITAN" \
  "sudo -n env WORK_DIR=$(printf '%q' "$WORK_DIR") VERSION=$(printf '%q' "$PVE_ISO_VERSION") URL=$(printf '%q' "$PVE_ISO_URL") SHA=$(printf '%q' "$PVE_ISO_SHA256") bash -s" <<'REMOTE'
set -euo pipefail
cd "$WORK_DIR"
iso="proxmox-ve_${VERSION}.iso"
if [ -f "$iso" ] && echo "${SHA}  ${iso}" | sha256sum -c - >/dev/null 2>&1; then
  echo "ISO already present and verified: $iso"
else
  echo "Downloading ${URL}"
  if [ -L "${iso}.part" ]; then rm -f "${iso}.part"; fi
  [ -e "${iso}.part" ] || install -m 0600 /dev/null "${iso}.part"
  chmod 0600 "${iso}.part"
  curl --proto '=https' --fail --location --retry 3 --continue-at - --output "${iso}.part" "$URL"
  if ! echo "${SHA}  ${iso}.part" | sha256sum -c -; then
    echo "error: ISO checksum mismatch; removing ${iso}.part" >&2
    rm -f "${iso}.part"
    exit 1
  fi
  mv "${iso}.part" "$iso"
  echo "ISO verified: $iso"
fi
REMOTE

echo "==> Rendering answer file on the control Mac"
SSH_PUBLIC_KEY="$(sops -d --extract '["vault_ansible_ssh_public_key"]' "$ROOT_DIR/ansible/group_vars/all/secrets.sops.yml")"
if [ -z "$(printf '%s' "$SSH_PUBLIC_KEY" | tr -d '\n\r')" ]; then
  echo "error: vault_ansible_ssh_public_key is empty" >&2
  exit 1
fi
ROOT_HASH="$(openssl rand -base64 32 | openssl passwd -6 -stdin)"
if [ -z "$ROOT_HASH" ]; then
  echo "error: failed to generate root password hash" >&2
  exit 1
fi
ANSWER_LOCAL="$TMP_DIR/europa-answer.toml"
printf '%s\n%s\n' "$ROOT_HASH" "$SSH_PUBLIC_KEY" | python3 -c '
import sys
src, dst = sys.argv[1], sys.argv[2]
root_hash = sys.stdin.readline().rstrip("\n")
ssh_key = sys.stdin.read().strip()
if not ssh_key or "\n" in ssh_key or "\r" in ssh_key:
    raise SystemExit("error: SSH public key must be a single non-empty line")
text = open(src).read()
text = text.replace("ROOT_PASSWORD_HASH_PLACEHOLDER", root_hash)
text = text.replace("ANSIBLE_SSH_PUBLIC_KEY_PLACEHOLDER", ssh_key)
open(dst, "w").write(text)
' "$ROOT_DIR/scripts/europa-answer.toml" "$ANSWER_LOCAL"
chmod 600 "$ANSWER_LOCAL"
if grep -q 'PLACEHOLDER' "$ANSWER_LOCAL"; then
  echo "error: rendered answer file still contains a placeholder" >&2
  exit 1
fi

echo "==> Uploading and preparing the ISO on Titan"
ssh "${TITAN_SSH[@]}" "$TITAN" \
  "sudo -n install -d -m 0700 $(printf '%q' "$WORK_DIR") && sudo -n chmod 0700 $(printf '%q' "$WORK_DIR")"
REMOTE_ANSWER="$WORK_DIR/answer.toml"
ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n install -m 0600 /dev/null $(printf '%q' "$REMOTE_ANSWER")"
ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n tee -- $(printf '%q' "$REMOTE_ANSWER") >/dev/null" < "$ANSWER_LOCAL"
ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n install -m 0755 /dev/null $(printf '%q' "$WORK_DIR/europa-first-boot-hook.sh")"
REMOTE_HOOK="$WORK_DIR/europa-first-boot-hook.sh"
ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n tee -- $(printf '%q' "$WORK_DIR/europa-first-boot-hook.sh") >/dev/null" < "$ROOT_DIR/scripts/europa-first-boot-hook.sh"

ssh "${TITAN_SSH[@]}" "$TITAN" \
  "sudo -n proxmox-auto-install-assistant validate-answer $(printf '%q' "$REMOTE_ANSWER")"
ssh "${TITAN_SSH[@]}" "$TITAN" \
  "sudo -n env WORK_DIR=$(printf '%q' "$WORK_DIR") ISO=$(printf '%q' "proxmox-ve_${PVE_ISO_VERSION}.iso") bash -s" <<'REMOTE'
set -euo pipefail
proxmox-auto-install-assistant prepare-iso "$WORK_DIR/$ISO" \
  --fetch-from iso \
  --answer-file "$WORK_DIR/answer.toml" \
  --on-first-boot "$WORK_DIR/europa-first-boot-hook.sh" \
  --output "$WORK_DIR/europa-prepared.iso"
rm -f "$WORK_DIR/answer.toml" "$WORK_DIR/europa-first-boot-hook.sh"
test -s "$WORK_DIR/europa-prepared.iso"
echo "Prepared ISO created: $(stat -c '%s' "$WORK_DIR/europa-prepared.iso") bytes"
REMOTE
REMOTE_ANSWER=""
REMOTE_HOOK=""
PREPARED_SHA="$(ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n sha256sum $(printf '%q' "$WORK_DIR/europa-prepared.iso")" | awk '{print $1}')"
if [ -z "$PREPARED_SHA" ]; then
  echo "error: could not hash prepared ISO on Titan" >&2
  exit 1
fi

if [ "$WRITE_USB" -eq 1 ]; then
  echo "==> Copying prepared ISO to the control Mac and writing /dev/$USB_DISK"
  avail_kb="$(df -Pk "$TMP_DIR" | awk 'NR==2 {print $4}')"
  if [ "${avail_kb:-0}" -lt $((4 * 1024 * 1024)) ]; then
    echo "error: control Mac temp space has ${avail_kb:-0} KiB free; need at least 4 GiB" >&2
    exit 1
  fi
  DISK_INFO="$(diskutil info -plist "$USB_DISK")"
  internal="$(plutil -extract Internal raw -o - - <<< "$DISK_INFO" 2>/dev/null || echo true)"
  whole="$(plutil -extract WholeDisk raw -o - - <<< "$DISK_INFO" 2>/dev/null || echo false)"
  ejectable="$(plutil -extract Ejectable raw -o - - <<< "$DISK_INFO" 2>/dev/null || echo false)"
  removable="$(plutil -extract RemovableMedia raw -o - - <<< "$DISK_INFO" 2>/dev/null || echo false)"
  mounted="$(plutil -extract Mounted raw -o - - <<< "$DISK_INFO" 2>/dev/null || echo true)"
  total_size="$(plutil -extract TotalSize raw -o - - <<< "$DISK_INFO" 2>/dev/null || echo 0)"
  media_name="$(plutil -extract MediaName raw -o - - <<< "$DISK_INFO" 2>/dev/null || echo unknown)"
  if [ "$internal" != "false" ] || [ "$whole" != "true" ] || \
     { [ "$ejectable" != "true" ] && [ "$removable" != "true" ]; }; then
    echo "error: /dev/$USB_DISK is not an external removable whole disk (internal=$internal whole=$whole ejectable=$ejectable removable=$removable); refusing to write" >&2
    exit 1
  fi
  echo "Target USB disk: /dev/$USB_DISK ($media_name, $total_size bytes)"
  PREPARED_LOCAL="$TMP_DIR/europa-prepared.iso"
  ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n cat -- $(printf '%q' "$WORK_DIR/europa-prepared.iso")" > "$PREPARED_LOCAL"
  local_size="$(stat -f%z "$PREPARED_LOCAL")"
  remote_size="$(ssh "${TITAN_SSH[@]}" "$TITAN" "sudo -n stat -c%s $(printf '%q' "$WORK_DIR/europa-prepared.iso")")"
  if [ "$local_size" != "$remote_size" ]; then
    echo "error: prepared ISO copy size mismatch (local=$local_size remote=$remote_size)" >&2
    exit 1
  fi
  local_sha="$(shasum -a 256 "$PREPARED_LOCAL" | awk '{print $1}')"
  if [ "$local_sha" != "$PREPARED_SHA" ]; then
    echo "error: prepared ISO checksum mismatch after copy" >&2
    exit 1
  fi
  if [ "$total_size" -lt "$local_size" ]; then
    echo "error: USB disk /dev/$USB_DISK is smaller than the prepared ISO" >&2
    exit 1
  fi
  echo "Writing $(($local_size / 1024 / 1024)) MiB to /dev/$USB_DISK; all data on it will be destroyed"
  DMG_BASE="$TMP_DIR/europa-prepared"
  hdiutil convert "$PREPARED_LOCAL" -format UDRW -o "$DMG_BASE" >/dev/null
  if [ -f "${DMG_BASE}.dmg" ]; then
    DMG="${DMG_BASE}.dmg"
  else
    DMG="$DMG_BASE"
  fi
  if [ "$mounted" = "true" ]; then
    if ! diskutil unmountDisk "/dev/$USB_DISK" >/dev/null 2>&1; then
      echo "error: failed to unmount /dev/$USB_DISK; refusing to write" >&2
      exit 1
    fi
  fi
  sudo dd if="$DMG" of="/dev/r${USB_DISK}" bs=1m
  sync
  diskutil eject "/dev/$USB_DISK" >/dev/null 2>&1 || true
  echo "USB write complete"
fi

cat <<EOF

==> Next steps

Prepared ISO on Titan: $WORK_DIR/europa-prepared.iso

FULL-DISK WIPE WARNING: booting the prepared installer erases macOS and all
data on Europa's internal disk.

1. Shut down the MacBook. Hold Touch ID/power until startup options appear,
   choose Options > Continue, open Startup Security Utility, and set:
     Secure Boot = No Security
     External Boot = Allow booting from external media
   Recovery/Internet Recovery needs working network access.
2. Shut down, attach the UE300C USB-C Ethernet adapter and a USB keyboard,
   insert the prepared USB installer, and boot it. The internal keyboard and
   trackpad may not work in the installer.
3. The answer file installs PVE 9 with hostname europa, 192.168.30.151/24,
   gateway 192.168.30.1, DNS 192.168.30.145 and the first-boot USB-C wait hook.
4. After reboot, remove europa from unprovisioned_hosts, set primary_interface
   in ansible/host_vars/europa.yml from \`ip -br link\`, then run:
     cd ansible && ansible-playbook site.yml --limit europa --tags common -u root
5. The prepared ISO embeds the answer file (root hash + SSH key). After install:
     ssh -i $TITAN_KEY $TITAN 'sudo -n rm -rf $WORK_DIR'
   Reformat the USB stick to remove the installer image.
6. Delete the certificate/password staging after the browser VM imports them:
     ssh -i $TITAN_KEY $TITAN 'sudo -n rm -rf $EXPORTS_PATH'
   Keep $FIRMWARE_PATH for the Wi-Fi fallback slice until it is installed.
EOF
