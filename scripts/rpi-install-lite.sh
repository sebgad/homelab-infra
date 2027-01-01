#!/bin/bash

# Write a headless Raspberry Pi OS Lite (64-bit) to an SD card or USB disk.
#
# The point is a Pi that comes up on the network with a hostname, a user and an
# SSH key already in place, so the very next thing that touches it is Ansible.
# No monitor, no keyboard, no first-boot wizard, no desktop.
#
# It does what rpi-imager's "OS customisation" dialog does, from the command
# line so the settings live in a shell history rather than in a GUI nobody can
# diff: the image is written, then a firstrun.sh is dropped on the boot
# partition and hooked into cmdline.txt with systemd.run=. On the first boot
# that script renames the image's stock uid-1000 user, sets the password hash,
# grants that user passwordless sudo, installs the SSH key, turns password
# authentication off, optionally joins a WLAN, sets the timezone, deletes
# itself and reboots. The second boot is the finished machine, ready for
# Ansible without -K.
#
# The Pi OS helpers it calls through - /usr/lib/userconf-pi/userconf and
# /usr/lib/raspberrypi-sys-mods/imager_custom - are the same ones rpi-imager
# uses. Calling userconf also cancels the interactive "rename user" wizard that
# would otherwise sit on tty1 waiting for a keyboard that isn't there.
#
# Audio is deliberately NOT configured here. config.txt overlays, ALSA and
# the players belong to playbooks/spotify/spotify.yml, which is idempotent and
# can be re-run; a flashing script runs exactly once.
#
# Needs root (it writes to a block device and mounts partitions), so run it
# with sudo. The download cache is resolved against the invoking user's home,
# not root's.
#
# Usage: see --help. The short version:
#
#   sudo ./scripts/rpi-install-lite.sh --device /dev/sdX --hostname spotify \
#        --user pi --ssh-key keys.pub

set -uo pipefail

# ============================================================================
# Defaults
# ============================================================================

# Redirects to the current release, e.g.
# .../raspios_lite_arm64/images/raspios_lite_arm64-2026-06-19/2026-06-18-raspios-trixie-arm64-lite.img.xz
# The .sha256 published next to the resolved file is what the download is
# checked against.
IMAGE_LATEST_URL="https://downloads.raspberrypi.com/raspios_lite_arm64_latest"

# The invoking user, not root - this script is meant to be run under sudo, and
# ~/.cache and ~/.ssh belong to the human.
REAL_USER="${SUDO_USER:-${USER:-root}}"
REAL_HOME="$(getent passwd "${REAL_USER}" | cut -d: -f6)"
[[ -z "${REAL_HOME}" ]] && REAL_HOME="${HOME}"

CACHE_DIR="${REAL_HOME}/.cache/rpi-images"

DEVICE=""
IMAGE_FILE=""           # --image, skips the download
NEW_HOSTNAME=""
NEW_USER="pi"
SSH_KEY_FILE=""
SSH_KEYS=()
PASSWORD=""             # plaintext, only ever leaves here as a SHA-512 hash
NO_PASSWORD=0           # 1: account has no usable password, key login only

WIFI_SSID=""
WIFI_PSK=""
WIFI_COUNTRY="DE"

TIMEZONE="Europe/Berlin"

ASSUME_YES=0
FORCE=0                 # write to a non-removable disk
DRY_RUN=0

MOUNT_DIR=""            # cleaned up by the EXIT trap
cleanup() {
  if [[ -n "${MOUNT_DIR}" && -d "${MOUNT_DIR}" ]]; then
    mountpoint -q "${MOUNT_DIR}" && umount "${MOUNT_DIR}"
    rmdir "${MOUNT_DIR}" 2>/dev/null
  fi
}
trap cleanup EXIT

log() {
  local level="$1"; shift
  printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${level}" "$*"
}

die() {
  log ERROR "$*"
  exit 1
}

usage() {
  cat <<'EOF'
Usage: rpi-install-lite.sh --device /dev/sdX --hostname NAME [options]

Target:
  --device PATH        block device to write, e.g. /dev/sdb or /dev/mmcblk0.
                       EVERYTHING ON IT IS DESTROYED.
  --list               list candidate removable disks and exit
  --force              allow a non-removable disk (external SSDs often report
                       as non-removable over USB-SATA bridges)

Image:
  --image FILE         write this .img/.img.xz instead of downloading the
                       current Raspberry Pi OS Lite (64-bit)
  --cache-dir DIR      where downloads are kept (default ~/.cache/rpi-images)

Identity:
  --hostname NAME      hostname, and the name it answers to as NAME.local
  --user NAME          first user (default pi)
  --ssh-key FILE       public keys to authorise, one per line; for this homelab
                       both admin keys, see docs/admin-access.md.
                       Installing a key turns password authentication off.
  --password PASS      set a login password for the console. Without it the
                       account gets no usable password and only the key works.
  --no-password        do not prompt for a password; key-only, non-interactive

Network (optional - wired is preferred, the 3B's WLAN is 2.4 GHz only):
  --wifi-ssid SSID     join this network on first boot
  --wifi-psk PSK       its passphrase
  --wifi-country CC    regulatory domain (default DE)

Other:
  --timezone TZ        default Europe/Berlin
  --yes                do not ask before overwriting the device
  --dry-run            resolve and verify the image, print the plan, write
                       nothing
  -h, --help           this text

Run it with sudo. Audio, the players and config.txt are not touched here - that
is playbooks/spotify/spotify.yml.
EOF
}

# ============================================================================
# Argument parsing
# ============================================================================
while [[ $# -gt 0 ]]; do
  case "$1" in
    --device)        DEVICE="$2"; shift 2 ;;
    --image)         IMAGE_FILE="$2"; shift 2 ;;
    --cache-dir)     CACHE_DIR="$2"; shift 2 ;;
    --hostname)      NEW_HOSTNAME="$2"; shift 2 ;;
    --user)          NEW_USER="$2"; shift 2 ;;
    --ssh-key)       SSH_KEY_FILE="$2"; shift 2 ;;
    --password)      PASSWORD="$2"; shift 2 ;;
    --no-password)   NO_PASSWORD=1; shift ;;
    --wifi-ssid)     WIFI_SSID="$2"; shift 2 ;;
    --wifi-psk)      WIFI_PSK="$2"; shift 2 ;;
    --wifi-country)  WIFI_COUNTRY="$2"; shift 2 ;;
    --timezone)      TIMEZONE="$2"; shift 2 ;;
    --list)          LIST_ONLY=1; shift ;;
    --force)         FORCE=1; shift ;;
    --yes)           ASSUME_YES=1; shift ;;
    --dry-run)       DRY_RUN=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               usage; die "unknown argument: $1" ;;
  esac
done

# ============================================================================
# Device listing and validation
# ============================================================================

list_devices() {
  echo "Removable disks:"
  lsblk -dno NAME,SIZE,RM,TYPE,TRAN,MODEL \
    | awk '$3 == 1 && $4 == "disk" { $3 = ""; $4 = ""; print "  /dev/" $0 }'
  echo
  echo "All disks (--force is needed for a non-removable one):"
  lsblk -dno NAME,SIZE,RM,TYPE,TRAN,MODEL \
    | awk '$4 == "disk" { $3 = ""; $4 = ""; print "  /dev/" $0 }'
}

if [[ "${LIST_ONLY:-0}" -eq 1 ]]; then
  list_devices
  exit 0
fi

[[ $EUID -eq 0 ]] || die "run this with sudo - it writes to a block device"
[[ -n "${DEVICE}" ]] || { usage; die "--device is required"; }
[[ -n "${NEW_HOSTNAME}" ]] || { usage; die "--hostname is required"; }

# The image's own validation, applied here so a bad name fails before the card
# is written rather than silently on the Pi.
[[ "${NEW_USER}" =~ ^[a-z][a-z0-9-]*$ ]] || die "invalid username: ${NEW_USER}"
[[ "${NEW_USER}" != "root" ]] || die "the first user cannot be root"
[[ "${NEW_HOSTNAME}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] \
  || die "invalid hostname: ${NEW_HOSTNAME}"

for tool in curl sha256sum lsblk dd xz partprobe openssl; do
  command -v "${tool}" >/dev/null 2>&1 || die "missing required tool: ${tool}"
done

[[ -b "${DEVICE}" ]] || die "not a block device: ${DEVICE}"

DEV_NAME="$(basename "${DEVICE}")"

# lsblk pads its columns; compare on the trimmed value.
lsblk_field() { lsblk -dno "$1" "${DEVICE}" | tr -d '[:space:]'; }

[[ "$(lsblk_field TYPE)" == "disk" ]] \
  || die "${DEVICE} is not a whole disk - give the disk, not a partition"

# Refuse the disk this machine is running from, whatever else is true about it.
ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null)"
ROOT_DISK="$(lsblk -no PKNAME "${ROOT_SRC}" 2>/dev/null | head -1)"
[[ -n "${ROOT_DISK}" && "${ROOT_DISK}" == "${DEV_NAME}" ]] \
  && die "${DEVICE} holds this system's root filesystem"

if [[ "$(lsblk_field RM)" != "1" && "${FORCE}" -ne 1 ]]; then
  die "${DEVICE} is not removable - pass --force if you are sure"
fi

# ============================================================================
# The SSH key and the password hash
# ============================================================================

read_ssh_keys() { # <file>: adds its keys to SSH_KEYS, and refuses anything else
  local line
  [[ -f "$1" ]] || die "no such public key file: $1"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ "${line}" =~ ^[[:space:]]*(#|$) ]] && continue
    ssh-keygen -lf - <<<"${line}" >/dev/null 2>&1 \
      || die "$1 holds a line that is not an OpenSSH public key"
    SSH_KEYS+=("${line}")
  done <"$1"
  [[ ${#SSH_KEYS[@]} -gt 0 ]] || die "$1 holds no public key"
  log INFO "authorising ${#SSH_KEYS[@]} key(s) from $1"
}

if [[ -n "${SSH_KEY_FILE}" ]]; then
  read_ssh_keys "${SSH_KEY_FILE}"
else
  log WARN "no SSH key given - pass --ssh-key"
fi

# A password is optional, but an account with neither a password nor a key is
# a brick, so one of the two has to be there.
if [[ -z "${PASSWORD}" && "${NO_PASSWORD}" -ne 1 && -t 0 ]]; then
  read -rsp "Console password for ${NEW_USER} (empty for key-only login): " PASSWORD
  echo
  if [[ -n "${PASSWORD}" ]]; then
    read -rsp "Repeat: " password_confirm
    echo
    [[ "${PASSWORD}" == "${password_confirm}" ]] || die "passwords did not match"
  fi
fi

if [[ ${#SSH_KEYS[@]} -eq 0 && -z "${PASSWORD}" ]]; then
  die "no SSH key and no password - the machine would be unreachable"
fi

if [[ -n "${PASSWORD}" ]]; then
  PASS_HASH="$(openssl passwd -6 "${PASSWORD}")" || die "could not hash the password"
else
  # Not a hash any password produces: the account exists, console login is
  # refused, key authentication is unaffected.
  PASS_HASH='*'
fi
unset PASSWORD

# ============================================================================
# Image: resolve, download, verify
# ============================================================================

if [[ -n "${IMAGE_FILE}" ]]; then
  [[ -f "${IMAGE_FILE}" ]] || die "no such image: ${IMAGE_FILE}"
  log INFO "using local image ${IMAGE_FILE}"
else
  log INFO "resolving the current Raspberry Pi OS Lite (64-bit)..."
  IMAGE_URL="$(curl -sIL -o /dev/null -w '%{url_effective}' "${IMAGE_LATEST_URL}")"
  [[ "${IMAGE_URL}" == *.img.xz ]] || die "unexpected image URL: ${IMAGE_URL}"

  IMAGE_NAME="$(basename "${IMAGE_URL}")"
  IMAGE_FILE="${CACHE_DIR}/${IMAGE_NAME}"
  log INFO "release: ${IMAGE_NAME}"

  mkdir -p "${CACHE_DIR}" || die "cannot create ${CACHE_DIR}"
  chown "${REAL_USER}" "${CACHE_DIR}" 2>/dev/null

  EXPECTED_SHA="$(curl -sfL "${IMAGE_URL}.sha256" | awk '{print $1}')"
  [[ "${EXPECTED_SHA}" =~ ^[0-9a-f]{64}$ ]] \
    || die "could not fetch the published SHA-256 for ${IMAGE_NAME}"

  if [[ -f "${IMAGE_FILE}" ]]; then
    log INFO "cached copy found, verifying..."
    if [[ "$(sha256sum "${IMAGE_FILE}" | awk '{print $1}')" != "${EXPECTED_SHA}" ]]; then
      log WARN "cached image does not match its checksum, downloading again"
      rm -f "${IMAGE_FILE}"
    fi
  fi

  if [[ ! -f "${IMAGE_FILE}" ]]; then
    log INFO "downloading ${IMAGE_URL}"
    curl -fL --progress-bar -o "${IMAGE_FILE}.part" "${IMAGE_URL}" \
      || die "download failed"
    mv "${IMAGE_FILE}.part" "${IMAGE_FILE}"
    chown "${REAL_USER}" "${IMAGE_FILE}" 2>/dev/null
  fi

  log INFO "verifying SHA-256..."
  [[ "$(sha256sum "${IMAGE_FILE}" | awk '{print $1}')" == "${EXPECTED_SHA}" ]] \
    || die "checksum mismatch on ${IMAGE_FILE}"
  log INFO "checksum OK"
fi

# ============================================================================
# Confirm, then write
# ============================================================================

echo
echo "About to write"
echo "  image     ${IMAGE_FILE}"
echo "  to        ${DEVICE}"
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT "${DEVICE}" | sed 's/^/            /'
echo "  hostname  ${NEW_HOSTNAME}"
echo "  user      ${NEW_USER}"
echo "  ssh keys  ${#SSH_KEYS[@]} ${SSH_KEY_FILE:+from ${SSH_KEY_FILE}}"
echo "  password  $([[ "${PASS_HASH}" == '*' ]] && echo 'none (key-only login)' || echo 'set')"
echo "  wlan      ${WIFI_SSID:-none (wired)}"
echo "  timezone  ${TIMEZONE}"
echo

if [[ "${DRY_RUN}" -eq 1 ]]; then
  log INFO "dry run - nothing written"
  exit 0
fi

if [[ "${ASSUME_YES}" -ne 1 ]]; then
  echo "Everything on ${DEVICE} will be destroyed."
  read -rp "Type the device path to confirm: " confirm
  [[ "${confirm}" == "${DEVICE}" ]] || die "not confirmed"
fi

# Anything automounted from the card would be writing to it mid-dd.
while read -r mnt; do
  [[ -n "${mnt}" ]] || continue
  log INFO "unmounting ${mnt}"
  umount "${mnt}" || die "could not unmount ${mnt}"
done < <(lsblk -nro MOUNTPOINT "${DEVICE}" | grep -v '^$')

log INFO "writing the image - this takes a few minutes"
if [[ "${IMAGE_FILE}" == *.xz ]]; then
  xz -dc "${IMAGE_FILE}" | dd of="${DEVICE}" bs=4M conv=fsync status=progress
  [[ "${PIPESTATUS[0]}" -eq 0 && "${PIPESTATUS[1]}" -eq 0 ]] || die "write failed"
else
  dd if="${IMAGE_FILE}" of="${DEVICE}" bs=4M conv=fsync status=progress || die "write failed"
fi
sync

log INFO "re-reading the partition table"
partprobe "${DEVICE}" 2>/dev/null
command -v udevadm >/dev/null 2>&1 && udevadm settle

# /dev/sdb -> /dev/sdb1, /dev/mmcblk0 -> /dev/mmcblk0p1
part() {
  if [[ "${DEVICE}" =~ [0-9]$ ]]; then echo "${DEVICE}p$1"; else echo "${DEVICE}$1"; fi
}
BOOT_PART="$(part 1)"
ROOT_PART="$(part 2)"

for _ in $(seq 1 20); do
  [[ -b "${BOOT_PART}" && -b "${ROOT_PART}" ]] && break
  sleep 0.5
done
[[ -b "${BOOT_PART}" ]] || die "boot partition ${BOOT_PART} did not appear"

# ============================================================================
# First-boot customisation
# ============================================================================

# Where the FAT partition will be mounted on the running Pi. It moved from
# /boot to /boot/firmware in bookworm, and the systemd.run= path below has to
# match, so ask the image's own fstab rather than assuming.
FW_LOC="/boot/firmware"
if [[ -b "${ROOT_PART}" ]]; then
  MOUNT_DIR="$(mktemp -d)"
  if mount -o ro "${ROOT_PART}" "${MOUNT_DIR}" 2>/dev/null; then
    fstab_loc="$(awk '$3 == "vfat" { print $2 }' "${MOUNT_DIR}/etc/fstab" 2>/dev/null | head -1)"
    [[ -n "${fstab_loc}" ]] && FW_LOC="${fstab_loc}"
    umount "${MOUNT_DIR}"
  fi
  rmdir "${MOUNT_DIR}" 2>/dev/null
  MOUNT_DIR=""
fi
log INFO "the boot partition will be ${FW_LOC} on the Pi"

MOUNT_DIR="$(mktemp -d)"
mount "${BOOT_PART}" "${MOUNT_DIR}" || die "could not mount ${BOOT_PART}"

[[ -f "${MOUNT_DIR}/cmdline.txt" ]] \
  || die "${BOOT_PART} has no cmdline.txt - is this a Raspberry Pi OS image?"

# Values are written as bash assignments (printf %q, declare -p), so a passphrase
# containing quotes or spaces cannot break out into the script's logic.
{
  printf '#!/bin/bash\n'
  printf '#\n# Written by scripts/rpi-install-lite.sh. Runs once, on the first\n'
  printf '# boot, then removes itself and reboots into the finished system.\n#\n'
  printf 'set +e\n\n'
  printf 'NEW_HOSTNAME=%q\n' "${NEW_HOSTNAME}"
  printf 'NEW_USER=%q\n'     "${NEW_USER}"
  printf 'PASS_HASH=%q\n'    "${PASS_HASH}"
  declare -p SSH_KEYS
  printf 'WIFI_SSID=%q\n'    "${WIFI_SSID}"
  printf 'WIFI_PSK=%q\n'     "${WIFI_PSK}"
  printf 'WIFI_COUNTRY=%q\n' "${WIFI_COUNTRY}"
  printf 'TIMEZONE=%q\n'     "${TIMEZONE}"
  printf 'FALLBACK_FW_LOC=%q\n\n' "${FW_LOC}"
  cat <<'FIRSTRUN'
IMAGER_CUSTOM=/usr/lib/raspberrypi-sys-mods/imager_custom
USERCONF=/usr/lib/userconf-pi/userconf

if ! FW_LOC=$(/usr/lib/raspberrypi-sys-mods/get_fw_loc 2>/dev/null); then
  FW_LOC="${FALLBACK_FW_LOC}"
fi

# ---- hostname ----
if [ -x "${IMAGER_CUSTOM}" ]; then
  "${IMAGER_CUSTOM}" set_hostname "${NEW_HOSTNAME}"
else
  CURRENT_HOSTNAME=$(tr -d ' \t\n\r' < /etc/hostname)
  echo "${NEW_HOSTNAME}" > /etc/hostname
  sed -i "s/127.0.1.1.*${CURRENT_HOSTNAME}/127.0.1.1\t${NEW_HOSTNAME}/g" /etc/hosts
fi

# ---- first user ----
# The image ships a stock uid-1000 user; userconf renames it, sets the password
# hash and cancels the interactive first-boot rename wizard.
FIRSTUSER=$(getent passwd 1000 | cut -d: -f1)
if [ -x "${USERCONF}" ]; then
  "${USERCONF}" "${NEW_USER}" "${PASS_HASH}"
else
  echo "${FIRSTUSER}:${PASS_HASH}" | chpasswd -e
  if [ "${FIRSTUSER}" != "${NEW_USER}" ]; then
    usermod -l "${NEW_USER}" "${FIRSTUSER}"
    usermod -m -d "/home/${NEW_USER}" "${NEW_USER}"
    groupmod -n "${NEW_USER}" "${FIRSTUSER}"
    for f in /etc/subuid /etc/subgid; do
      [ -f "$f" ] && sed -i "s/^${FIRSTUSER}:/${NEW_USER}:/" "$f"
    done
    if [ -f /etc/sudoers.d/010_pi-nopasswd ]; then
      sed -i "s/^${FIRSTUSER} /${NEW_USER} /" /etc/sudoers.d/010_pi-nopasswd
    fi
  fi
fi

# ---- passwordless sudo ----
# The image puts the first user in the sudo group, but Pi OS stopped shipping
# /etc/sudoers.d/010_pi-nopasswd when it dropped the stock uid-1000 user in
# bookworm - so both userconf and the fallback above rename a file that is not
# there any more, and sudo ends up prompting. Ansible has no way to answer that
# prompt from the Playbook Runner sidebar, so create the drop-in outright.
NOPASSWD_FILE="/etc/sudoers.d/010_${NEW_USER}-nopasswd"
if [ ! -f "${NOPASSWD_FILE}" ]; then
  printf '%s ALL=(ALL) NOPASSWD:ALL\n' "${NEW_USER}" > "${NOPASSWD_FILE}"
  chmod 0440 "${NOPASSWD_FILE}"
  # A drop-in that does not parse would break sudo for every user, so drop it
  # rather than leave it in place.
  visudo -cf "${NOPASSWD_FILE}" >/dev/null 2>&1 || rm -f "${NOPASSWD_FILE}"
fi

# ---- ssh ----
# Runs after the user exists: imager_custom resolves uid 1000 at startup, so
# the order matters.
if [ "${#SSH_KEYS[@]}" -gt 0 ]; then
  if [ -x "${IMAGER_CUSTOM}" ]; then
    "${IMAGER_CUSTOM}" enable_ssh -k "${SSH_KEYS[@]}"
  else
    USER_HOME=$(getent passwd "${NEW_USER}" | cut -d: -f6)
    install -o "${NEW_USER}" -g "${NEW_USER}" -m 700 -d "${USER_HOME}/.ssh"
    printf '%s\n' "${SSH_KEYS[@]}" >> "${USER_HOME}/.ssh/authorized_keys"
    chmod 600 "${USER_HOME}/.ssh/authorized_keys"
    chown "${NEW_USER}:${NEW_USER}" "${USER_HOME}/.ssh/authorized_keys"
    sed -i 's/^[#[:space:]]*PasswordAuthentication.*/PasswordAuthentication no/' \
      /etc/ssh/sshd_config
    systemctl enable ssh
  fi
else
  if [ -x "${IMAGER_CUSTOM}" ]; then
    "${IMAGER_CUSTOM}" enable_ssh -p
  else
    systemctl enable ssh
  fi
fi

# ---- wlan ----
if [ -n "${WIFI_SSID}" ] && [ -x "${IMAGER_CUSTOM}" ]; then
  "${IMAGER_CUSTOM}" set_wlan "${WIFI_SSID}" "${WIFI_PSK}" "${WIFI_COUNTRY}"
fi

# ---- timezone ----
if [ -n "${TIMEZONE}" ]; then
  if [ -x "${IMAGER_CUSTOM}" ]; then
    "${IMAGER_CUSTOM}" set_timezone "${TIMEZONE}"
  else
    ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
    echo "${TIMEZONE}" > /etc/timezone
  fi
fi

# ---- clean up after ourselves ----
rm -f "${FW_LOC}/firstrun.sh"
sed -i 's| systemd.run.*||g' "${FW_LOC}/cmdline.txt"
exit 0
FIRSTRUN
} > "${MOUNT_DIR}/firstrun.sh" || die "could not write firstrun.sh"
chmod 755 "${MOUNT_DIR}/firstrun.sh"

# Hook it into the kernel command line. init= is left alone: that is the
# filesystem-resize step, which has to keep running.
if ! grep -q 'systemd.run=' "${MOUNT_DIR}/cmdline.txt"; then
  sed -i "1 s|\$| systemd.run=${FW_LOC}/firstrun.sh systemd.run_success_action=reboot systemd.unit=kernel-command-line.target|" \
    "${MOUNT_DIR}/cmdline.txt"
fi

sync
umount "${MOUNT_DIR}"
rmdir "${MOUNT_DIR}" 2>/dev/null
MOUNT_DIR=""

log INFO "done - ${DEVICE} is ready"
cat <<EOF

Put the card in the Pi and power it on. The first boot resizes the filesystem,
applies the settings above and reboots itself; give it two or three minutes.

Then:

  ssh ${NEW_USER}@${NEW_HOSTNAME}.local

and, once it answers, add it to the inventory and run

  ansible-playbook -i inventories/production/hosts.ini playbooks/spotify/spotify.yml

EOF
