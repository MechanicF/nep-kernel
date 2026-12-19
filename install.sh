#!/bin/bash
# nep-kernel installer + TCP Brutal auto-tune
# 1C1G virtio proxy servers (sing-box / mihomo / xray), Debian amd64.
#
# One-click (menu):
#   curl -q -fsSL "https://raw.githubusercontent.com/MechanicF/nep-kernel/main/get.sh" | sudo bash
#   # get.sh installs this script as /usr/local/sbin/nep-kernel, then opens
#   # the menu. Later just run:  sudo nep-kernel
#   # Or run the menu without installing anything:
#   curl -q -fsSL https://raw.githubusercontent.com/MechanicF/nep-kernel/main/install.sh | sudo bash
#
# Usage:
#   ./install.sh               # interactive menu (terminal only)
#   ./install.sh menu          # interactive menu
#   ./install.sh [kernel.deb|https://.../kernel.deb]   # install kernel
#   ./install.sh install [--reboot] [deb|url]
#   ./install.sh confirm [kernel-version]  # after a successful trial boot:
#                                          # make the running (or given) kernel
#                                          # the permanent grub default
#   ./install.sh brutal [--rounds N] [--size-mb N] [--up-mbps N]
#                       [--down-mbps N] [--apply-sing-box cfg]
#                       # speedtest: 1GB down + 1GB up per round, 3 rounds
#                       # (~6GB traffic total); --size-mb shrinks it
#   ./install.sh zram [--size-percent N] [--algo zstd|lz4|lz4hc|deflate]
#                     [--disable]
#                     # compressed RAM swap, default 50% of RAM, zstd,
#                     # persistent via nep-zram.service; existing disk
#                     # swap is kept at lower priority
#   ./install.sh status
#
# Trial boot: install does NOT make the new kernel the permanent default.
# It sets GRUB_DEFAULT=saved (saved entry = currently running old kernel),
# writes panic=10, and uses grub-reboot so the NEXT boot only tries the new
# kernel once. If it panics, panic=10 reboots back into the old saved
# default. After the new kernel boots fine, run:  ./install.sh confirm
# to make it the permanent default (grub-set-default).
#
# Env: DEB_URL=...          https URL or local path (http:// is refused)
#      DEB_SHA256=<hex>     expected sha256 of the deb (or put a same-name
#                           <deb>.sha256 file next to a local deb)
#      ASSUME_YES=1         auto-yes for ordinary prompts (NOT for unknown /
#                           unverifiable root disk: that needs FORCE=1)
#      FORCE=1              override dangerous checks (unknown root disk,
#                           missing grub, no virtio devices)
#      SAFETY=0.9           brutal rate = measured * SAFETY (manual
#                           --up-mbps/--down-mbps overrides are used as-is)
#      SPEED_BYTES=1000000000  speedtest transfer size per direction/round
#      SPEED_MAX_TIME=180   per-transfer curl cap, seconds (a partial
#                           transfer still yields a usable speed)
#
# Brutal note: NEVER set brutal as system default congestion control.
# Without per-socket TCP_BRUTAL_PARAMS it limits connections to ~1 Mbps
# (upstream apernet/tcp-brutal README). This script keeps default = bbr (v3)
# and writes measured up/down into a sing-box multiplex.brutal snippet,
# which sets the params per connection. Rate is per-connection, so use it
# with multiplex (mux) only.
set -euo pipefail

REPO="MechanicF/nep-kernel"
STATE_DIR="/etc/nep-kernel"
BRUTAL_ENV="$STATE_DIR/brutal.env"
BRUTAL_JSON="$STATE_DIR/brutal-sing-box.json"
SAFETY="${SAFETY:-0.9}"
ROUNDS=3
SPEED_BYTES="${SPEED_BYTES:-1000000000}"
SPEED_MAX_TIME="${SPEED_MAX_TIME:-180}"
DOWN_OVERRIDE=""
UP_OVERRIDE=""
REBOOT=0
SING_BOX_CONFIG=""
ZRAM_PERCENT="${ZRAM_PERCENT:-50}"
ZRAM_ALGO="${ZRAM_ALGO:-zstd}"
ZRAM_DISABLE=0
OLD_KERNEL=""
INSTALL_PKG=""
GRUB_BAK=""

# log MUST go to stderr: find_deb's stdout is captured as the deb path,
# so any stdout logging pollutes $deb and breaks URL/Release installs.
log()  { printf '[nep-kernel] %s\n' "$*" >&2; }
warn() { printf '[nep-kernel] WARN: %s\n' "$*" >&2; }
die()  { printf '[nep-kernel] ERROR: %s\n' "$*" >&2; exit 1; }

need_root() { [ "$(id -u)" = 0 ] || die "run as root (sudo $0 $*)"; }

ask_confirm() {
  [ "${ASSUME_YES:-0}" = 1 ] && return 0
  [ -t 0 ] || die "non-interactive shell; set ASSUME_YES=1 to proceed"
  local ans; read -r -p "$1 [y/N] " ans
  case "$ans" in y|Y|yes|YES) ;; *) die "aborted";; esac
}

# Dangerous paths (unknown root disk etc.) are NOT auto-approved by
# ASSUME_YES: a batch run must not silently brick a box. FORCE=1 is the
# explicit opt-in; interactively the user can still say yes.
confirm_dangerous() {
  if [ "${FORCE:-0}" = 1 ]; then
    warn "FORCE=1: proceeding despite: $1"
    return 0
  fi
  [ "${ASSUME_YES:-0}" = 1 ] && \
    warn "ASSUME_YES does not auto-approve this; set FORCE=1 if you really mean it."
  [ -t 0 ] || die "refusing non-interactively: $1 (set FORCE=1 to override)"
  local ans; read -r -p "$1 [y/N] " ans
  case "$ans" in y|Y|yes|YES) ;; *) die "aborted";; esac
}

is_pos_int() { case "$1" in ''|*[!0-9]*) return 1;; *) [ "$1" -gt 0 ];; esac; }

# ---------- secure boot ----------
# The nep kernel is unsigned (no trusted keys), so with Secure Boot on
# grub/shim will refuse to load it. Detect and stop before touching dpkg.
check_secure_boot() {
  if command -v mokutil >/dev/null 2>&1; then
    if mokutil --sb-state 2>/dev/null | grep -qi 'SecureBoot enabled'; then
      die "Secure Boot is ENABLED and this kernel is unsigned: it will not boot. Disable Secure Boot in firmware, or sign the kernel+modules and enroll the MOK, then rerun."
    fi
    return 0
  fi
  # EFI variable fallback: SecureBoot-<guid>, 4 attr bytes + 1 value byte
  local f v
  for f in /sys/firmware/efi/efivars/SecureBoot-*; do
    [ -e "$f" ] || continue
    v="$(od -An -tu1 -j4 -N1 "$f" 2>/dev/null | tr -d ' ')"
    if [ "$v" = 1 ]; then
      die "Secure Boot is ENABLED (EFI SecureBoot variable) and this kernel is unsigned: it will not boot. Disable Secure Boot in firmware, or sign the kernel+modules and enroll the MOK, then rerun."
    fi
  done
}

# ---------- kernel install ----------
find_deb() {
  local src="${1:-${DEB_URL:-}}"
  if [ -n "$src" ]; then
    case "$src" in
      http://*)
        die "refusing plain http:// deb URL (no integrity, MITM = root RCE): $src -- use https:// or a local file";;
      https://*)
        local tmp; tmp="$(mktemp -d)/kernel.deb"
        log "downloading $src"
        curl -fL --proto '=https' --connect-timeout 10 --max-time 900 --retry 5 --retry-all-errors --retry-delay 2 -o "$tmp" "$src" || die "download failed: $src"
        echo "$tmp"; return;;
      *) [ -f "$src" ] || die "deb not found: $src"; echo "$src"; return;;
    esac
  fi
  # local deb next to the script / cwd (newest by mtime, no word splitting)
  local f best=""
  shopt -s nullglob
  for f in ./linux-image-*-nep*.deb "$(dirname "$0")"/linux-image-*-nep*.deb; do
    if [ -z "$best" ] || [ "$f" -nt "$best" ]; then best="$f"; fi
  done
  shopt -u nullglob
  if [ -n "$best" ]; then echo "$best"; return; fi
  # GitHub Releases latest .deb asset
  log "no local deb, querying GitHub Releases ($REPO)"
  local url
  local api sha_url deb_path
  api="$(curl -fsSL --proto '=https' --connect-timeout 10 --max-time 30 --retry 3 --retry-all-errors "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null || true)"
  url="$(printf '%s' "$api" | grep -o '"browser_download_url": *"[^"]*\.deb"' | head -1 | cut -d'"' -f4 || true)"
  sha_url="$(printf '%s' "$api" | grep -o '"browser_download_url": *"[^"]*\.deb\.sha256"' | head -1 | cut -d'"' -f4 || true)"
  if [ -n "$url" ]; then
    deb_path="$(find_deb "$url")"
    # auto-fetch the release .sha256 asset so verify_deb_checksum is not optional
    if [ -n "$sha_url" ]; then
      curl -fsSL --proto '=https' --connect-timeout 10 --max-time 30 --retry 3 --retry-all-errors -o "$deb_path.sha256" "$sha_url" \
        || warn "could not download $sha_url; checksum verification will ask"
    fi
    echo "$deb_path"; return
  fi
  die "no kernel deb found (GitHub API unreachable/rate-limited, or no Release asset). Download .deb + .deb.sha256 from https://github.com/$REPO/releases/latest on another machine, scp both here, then: $0 install ./linux-image-*-nep3_*.deb  (or pass a URL / set DEB_URL)"
}

# sha256: DEB_SHA256 env wins, else same-name <deb>.sha256 file
# (sha256sum format or a bare hash). No checksum available -> warn+confirm.
verify_deb_checksum() { # deb
  local deb="$1" expected="" actual
  if [ -n "${DEB_SHA256:-}" ]; then
    expected="$(printf '%s' "$DEB_SHA256" | tr 'A-F' 'a-f' | tr -d '[:space:]')"
  elif [ -f "$deb.sha256" ]; then
    expected="$(grep -oiE '[0-9a-f]{64}' "$deb.sha256" | head -1 | tr 'A-F' 'a-f' || true)"
    [ -n "$expected" ] || die "$deb.sha256 exists but contains no sha256 hash"
    log "checksum source: $deb.sha256"
  fi
  if [ -z "$expected" ]; then
    warn "no sha256 for $deb (set DEB_SHA256 or provide $deb.sha256)."
    warn "installing an unverified kernel deb as root: a tampered deb = full compromise."
    confirm_dangerous "Install without checksum verification?"
    return 0
  fi
  case "$expected" in *[!0-9a-f]*|'') die "DEB_SHA256 is not a sha256 hex string: $expected";; esac
  [ "${#expected}" = 64 ] || die "DEB_SHA256 must be 64 hex chars (got ${#expected})"
  command -v sha256sum >/dev/null || die "sha256sum not found; cannot verify deb"
  actual="$(sha256sum "$deb" | awk '{print $1}')"
  [ "$actual" = "$expected" ] || die "sha256 mismatch for $deb: expected $expected, got $actual. Refusing to install."
  log "sha256 OK: $actual"
}

check_deb_arch() { # deb
  local arch; arch="$(dpkg-deb -f "$1" Architecture 2>/dev/null || true)"
  [ -n "$arch" ] || die "cannot read Architecture from $1 (not a valid deb?)"
  [ "$arch" = amd64 ] || die "deb architecture is $arch, need amd64: $1"
}

check_boot_space() { # deb [bootdir]
  local deb="$1" bootdir="${2:-/boot}" need_kb avail_kb inst_kb deb_kb
  inst_kb="$(dpkg-deb -f "$deb" Installed-Size 2>/dev/null || true)"
  is_pos_int "${inst_kb:-0}" || inst_kb=0
  deb_kb=$(( ( $(stat -c %s "$deb") + 1023 ) / 1024 ))
  # Only ./boot/* lands on $bootdir (/lib/modules is on /): size that
  # payload from the deb listing + 150MiB initramfs headroom. Using total
  # Installed-Size false-failed small separate /boot partitions.
  local boot_kb
  boot_kb="$(dpkg-deb -c "$deb" 2>/dev/null | awk '$6 ~ /^\.\/boot\// {s+=$3} END{print int(s/1024)}')"
  is_pos_int "${boot_kb:-0}" || boot_kb=$deb_kb
  need_kb=$(( boot_kb + 153600 ))
  avail_kb="$(df -Pk "$bootdir" | awk 'NR==2{print $4}')"
  is_pos_int "${avail_kb:-0}" || die "cannot determine free space on $bootdir"
  log "$bootdir free: $((avail_kb/1024))MiB, need ~$((need_kb/1024))MiB (kernel + initramfs headroom)"
  [ "$avail_kb" -ge "$need_kb" ] || \
    die "not enough space on $bootdir: free $((avail_kb/1024))MiB < need ~$((need_kb/1024))MiB. Remove old kernels first (apt autoremove / dpkg --purge linux-image-<old>)."
}

# ---------- root disk + NIC driver check ----------
# The trimmed kernel only guarantees virtio-blk + virtio-scsi root disks
# and a virtio NIC. Installing a kernel without the root disk driver =
# unbootable box; without the NIC driver = boots but no network (remote
# brick all the same). Verify against the config shipped inside the deb
# (/boot/config-*), not just "some virtio device exists".
root_disk_info() { # echoes "disk fstype driver" e.g. "sda ext4 virtio_scsi"
  local src disk fstype drv=""
  src="$(findmnt -no SOURCE / 2>/dev/null | head -1)"
  fstype="$(findmnt -no FSTYPE / 2>/dev/null | head -1)"
  # strip btrfs subvolume suffix / overlay etc.
  src="${src%%[*}"
  disk="$(lsblk -no PKNAME "$src" 2>/dev/null | head -1)"
  [ -n "$disk" ] || disk="$(basename "$src" | sed -E 's/p?[0-9]+$//')"
  if [ -e "/sys/block/$disk/device/driver" ]; then
    drv="$(basename "$(readlink -f "/sys/block/$disk/device/driver")")"
  fi
  # SCSI disks bind to 'sd'; the transport (virtio_scsi/ahci/...) is the
  # host HBA's proc_name. Without this virtio-scsi was never recognised.
  if [ "$drv" = sd ]; then
    local host_proc
    host_proc="$(readlink -f "/sys/block/$disk/device" 2>/dev/null | sed -n 's|\(.*host[0-9]*\)/target.*|\1/proc_name|p')"
    [ -n "$host_proc" ] && [ -r "$host_proc" ] && drv="$(cat "$host_proc")"
  fi
  echo "$disk $fstype $drv"
}

check_root_disk() { # deb
  local deb="$1" disk fstype drv need="" cfg missing="" o
  read -r disk fstype drv <<EOF
$(root_disk_info)
EOF
  log "root disk: /dev/$disk fstype=${fstype:-?} driver=${drv:-unknown}"
  case "$disk" in
    vd*)  need="VIRTIO_BLK" ;;
    sd*)
      if [ "$drv" = "virtio_scsi" ]; then
        need="SCSI BLK_DEV_SD SCSI_VIRTIO"
      else
        warn "root disk /dev/$disk is SCSI/SATA via '${drv:-unknown}', not virtio-scsi."
        need="SCSI BLK_DEV_SD ATA SATA_AHCI ATA_PIIX"
      fi ;;
    nvme*) need="BLK_DEV_NVME" ;;
    dm-*)  need="BLK_DEV_DM" ;;
    xvd*) need="XEN_BLKDEV_FRONTEND" ;;
    mmcblk*) need="MMC" ;;
    *)
      warn "unrecognised root disk type /dev/$disk; cannot verify driver support."
      confirm_dangerous "Install anyway (you have console/rollback)?" ;;
  esac
  case "$fstype" in
    ext2|ext3|ext4) need="$need EXT4_FS" ;;
    xfs)   need="$need XFS_FS" ;;
    btrfs) need="$need BTRFS_FS" ;;
    f2fs)  need="$need F2FS_FS" ;;
  esac
  # LVM/LUKS/RAID root (source under /dev/mapper or /dev/md*)
  case "$(findmnt -no SOURCE / 2>/dev/null | head -1)" in
    /dev/mapper/*|/dev/dm-*) need="$need BLK_DEV_DM" ;;
    /dev/md*) need="$need MD BLK_DEV_DM" ;;
  esac
  # Boot-critical mounts beyond / (the VFAT incident: /boot/efi vfat
  # mount failure -> systemd emergency mode, panic rollback cannot help)
  local tgt fst
  while read -r tgt fst; do
    case "$tgt" in /|/boot|/boot/efi|/var|/usr) ;; *) continue;; esac
    case "$fst" in
      vfat|fat|fat32) need="$need VFAT_FS NLS_CODEPAGE_437 NLS_ISO8859_1" ;;
      ext2|ext3|ext4) need="$need EXT4_FS" ;;
      xfs) need="$need XFS_FS" ;;
      btrfs) need="$need BTRFS_FS" ;;
    esac
  done <<EOF2
$(findmnt -rn -o TARGET,FSTYPE 2>/dev/null)
EOF2
  # NIC: check the actual NIC drivers, not just VIRTIO_NET
  local nic nd
  for nic in /sys/class/net/*; do
    [ "${nic##*/}" = lo ] && continue
    [ -e "$nic/device/driver" ] || continue
    nd="$(basename "$(readlink -f "$nic/device/driver")")"
    case "$nd" in
      virtio_net) need="$need VIRTIO_NET VIRTIO_PCI PCI" ;;
      e1000) need="$need E1000" ;;
      e1000e) need="$need E1000E" ;;
      8139too) need="$need 8139TOO" ;;
      8139cp) need="$need 8139CP" ;;
      vmxnet3) need="$need VMXNET3" ;;
      xen_netfront) need="$need XEN_NETDEV_FRONTEND" ;;
      *) warn "unknown NIC driver '$nd' on ${nic##*/}; cannot verify it exists in this kernel"
         confirm_dangerous "Install anyway (you have console/rollback)?" ;;
    esac
  done
  cfg="$(dpkg-deb --fsys-tarfile "$deb" 2>/dev/null \
        | tar -xO --wildcards './boot/config-*' 2>/dev/null || true)"
  if [ -z "$cfg" ]; then
    warn "no /boot/config-* inside deb; cannot verify root disk / NIC drivers ($need)."
    confirm_dangerous "Install anyway (you have console/rollback)?"
    return 0
  fi
  for o in $need; do
    # must be built-in (=y): root disk + NIC are needed before/without
    # relying on initramfs module loading.
    # herestring, not printf|grep: grep -q exits on match, printf takes
    # SIGPIPE, and pipefail then reports a false "missing" for early lines.
    grep -qxE "CONFIG_${o}=(y|m)" <<<"$cfg" || missing="$missing CONFIG_${o}"
  done
  if [ -n "$missing" ]; then
    die "kernel in $deb lacks built-in root disk / NIC support:$missing (root=/dev/$disk driver=${drv:-?}). Refusing to install; rebuild with those =y (config-nep2 ships SCSI_VIRTIO+BLK_DEV_SD+VIRTIO_NET+VIRTIO_PCI+PCI) or pick another deb."
  fi
  log "root disk + boot mounts + NIC driver check OK (y/m:$need)"
}

# ---------- grub: panic=10, saved default, one-time trial boot ----------
# Patch /etc/default/grub (or $1): GRUB_DEFAULT=saved and panic=10 in
# GRUB_CMDLINE_LINUX_DEFAULT. Handles the key being missing, commented
# out, single-quoted, double-quoted or unquoted. Any failure is fatal:
# silently booting without panic=10 / saved default breaks rollback.
patch_grub_defaults() { # [grub-default-file]
  local f="${1:-/etc/default/grub}"
  [ -f "$f" ] || die "no $f: cannot set GRUB_DEFAULT=saved / panic=10 (not a grub system?)"
  if grep -q '^GRUB_DEFAULT=' "$f"; then
    sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' "$f" \
      || die "failed to set GRUB_DEFAULT=saved in $f"
  else
    printf '\nGRUB_DEFAULT=saved\n' >> "$f" \
      || die "failed to append GRUB_DEFAULT=saved to $f"
  fi
  if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$f"; then
    if grep -qE '^GRUB_CMDLINE_LINUX_DEFAULT=.*panic=' "$f"; then
      sed -i -E "/^GRUB_CMDLINE_LINUX_DEFAULT=/s/panic=[^ \"']*/panic=10/" "$f" \
        || die "failed to set panic=10 in $f"
    elif grep -q '^GRUB_CMDLINE_LINUX_DEFAULT="' "$f"; then
      sed -i 's/^\(GRUB_CMDLINE_LINUX_DEFAULT="[^"]*\)"/\1 panic=10"/' "$f" \
        || die "failed to add panic=10 to $f"
    elif grep -q "^GRUB_CMDLINE_LINUX_DEFAULT='" "$f"; then
      sed -i "s/^\\(GRUB_CMDLINE_LINUX_DEFAULT='[^']*\\)'/\\1 panic=10'/" "$f" \
        || die "failed to add panic=10 to $f"
    else
      sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=\([^[:space:]#]*\)/GRUB_CMDLINE_LINUX_DEFAULT="\1 panic=10"/' "$f" \
        || die "failed to add panic=10 to $f"
    fi
  else
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="panic=10"\n' >> "$f" \
      || die "failed to append GRUB_CMDLINE_LINUX_DEFAULT to $f"
  fi
  grep -qx 'GRUB_DEFAULT=saved' "$f" \
    || die "GRUB_DEFAULT=saved not in effect in $f after patching (backup: ${GRUB_BAK:-none}); refusing to continue"
  grep -qE '^GRUB_CMDLINE_LINUX_DEFAULT=.*panic=10' "$f" \
    || die "panic=10 not in effect in $f after patching (backup: ${GRUB_BAK:-none}); refusing to continue"
}

# Echo a grub entry spec for a kernel version, skipping recovery.
# Prefer the title path ("Advanced options...>Debian..., with Linux X"):
# on some grub versions (seen on Acck-NHK 2026-12-13) grub-reboot /
# grub-set-default silently ignore menuentry ids, while the title path
# works everywhere. $2 = grub.cfg path.
grub_entry_for() { # version [grub.cfg]
  local ver="$1" cfg="${2:-/boot/grub/grub.cfg}" line title sub=""
  [ -f "$cfg" ] || return 1
  while IFS= read -r line; do
    if [[ "$line" =~ ^submenu[[:space:]]+\'([^\']+)\' ]]; then
      sub="${BASH_REMATCH[1]}"; continue
    fi
    case "$line" in *menuentry*"$ver"*) ;; *) continue;; esac
    case "$line" in *recovery*) continue;; esac
    title=""
    if [[ "$line" =~ menuentry[[:space:]]+\'([^\']+)\' ]]; then
      title="${BASH_REMATCH[1]}"
    elif [[ "$line" =~ menuentry[[:space:]]+\"([^\"]+)\" ]]; then
      title="${BASH_REMATCH[1]}"
    fi
    [ -n "$title" ] || continue
    # Indented menuentries live inside the last submenu; top-level
    # entries (column 0) are addressed by bare title.
    if [[ "$line" =~ ^[[:space:]] ]] && [ -n "$sub" ]; then
      echo "$sub>$title"
    else
      echo "$title"
    fi
    return 0
  done < "$cfg"
  return 1
}

# grub-set-default/grub-reboot with read-back verification: both exit 0
# even when grub ignores the spec, so check grubenv actually changed.
grub_env_get() { # key
  command -v grub-editenv >/dev/null && [ -f /boot/grub/grubenv ] || return 1
  grub-editenv /boot/grub/grubenv list 2>/dev/null | sed -n "s/^$1=//p" | head -1
}
grub_set_default_verified() { # entry
  grub-set-default "$1" || return 1
  [ "$(grub_env_get saved_entry)" = "$1" ]
}
grub_reboot_verified() { # entry
  grub-reboot "$1" || return 1
  [ "$(grub_env_get next_entry)" = "$1" ]
}

rollback_hint() {
  warn "install failed. Rollback: the old kernel (${OLD_KERNEL:-unknown}) is still the saved grub default and no trial boot was armed, so a reboot returns to it."
  [ -n "$INSTALL_PKG" ] && warn "  remove partial package:  dpkg --remove $INSTALL_PKG ; apt-get -f install"
  [ -n "$GRUB_BAK" ] && warn "  restore grub defaults:   cp -a $GRUB_BAK /etc/default/grub && update-grub"
}

cmd_install() {
  local src=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --reboot) REBOOT=1; shift;;
      --yes) ASSUME_YES=1; shift;;
      --*) die "unknown arg: $1";;
      *) [ -z "$src" ] || die "multiple deb sources given: $src and $1"
         src="$1"; shift;;
    esac
  done
  need_root install
  if command -v systemd-detect-virt >/dev/null && systemd-detect-virt --quiet --container; then
    die "running in a container (LXC/OpenVZ/Docker): containers share the host kernel and cannot install one."
  fi
  [ "$(uname -m)" = x86_64 ] || die "amd64 only (got $(uname -m))"
  command -v dpkg >/dev/null || die "dpkg not found; Debian/Ubuntu only"
  check_secure_boot
  if [ -r /etc/os-release ]; then
    local os_id os_ver
    os_id="$(sed -n 's/^ID=//p' /etc/os-release | tr -d '"' | head -1)"
    os_ver="$(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"' | head -1)"
    if [ "$os_id" != debian ]; then
      warn "distro is ${os_id:-unknown} ${os_ver:-}, nep-kernel is built/tested on Debian 13."
      confirm_dangerous "Install anyway?"
    elif [ -n "$os_ver" ] && [ "$os_ver" -lt 13 ] 2>/dev/null; then
      warn "Debian $os_ver < 13; nep-kernel is built/tested on Debian 13."
      confirm_dangerous "Install anyway?"
    fi
  fi
  OLD_KERNEL="$(uname -r)"
  if ! ls /sys/bus/virtio/devices/ >/dev/null 2>&1 || [ -z "$(ls /sys/bus/virtio/devices/ 2>/dev/null)" ]; then
    warn "no virtio devices detected. This kernel drops physical NIC/storage drivers; on bare metal you may lose network/disk."
    confirm_dangerous "Continue anyway?"
  fi
  if [ ! -f /etc/default/grub ] || ! command -v update-grub >/dev/null; then
    warn "grub not detected (/etc/default/grub or update-grub missing): trial boot, saved default and panic=10 cannot be set; the new kernel may not even become bootable."
    confirm_dangerous "Install anyway and configure the bootloader yourself?"
  fi
  local deb; deb="$(find_deb "$src")"
  local pkg ver kver
  pkg="$(dpkg-deb -f "$deb" Package)" || die "not a valid deb: $deb"
  ver="$(dpkg-deb -f "$deb" Version)"
  check_deb_arch "$deb"
  verify_deb_checksum "$deb"
  check_boot_space "$deb"
  check_root_disk "$deb"
  # kernel release from the deb contents, fallback: package name suffix
  kver="$(dpkg-deb --fsys-tarfile "$deb" 2>/dev/null | tar -tf - 2>/dev/null \
          | sed -n 's|^\./boot/vmlinuz-||p' | head -1 || true)"
  [ -n "$kver" ] || kver="${pkg#linux-image-}"
  log "installing $pkg $ver (kernel $kver) from $deb"
  log "current kernel: $OLD_KERNEL (stays the saved grub default for rollback)"
  ask_confirm "Install $pkg and trial-boot it once on next reboot (grub-reboot)?"
  mkdir -p "$STATE_DIR"
  if [ -f /etc/default/grub ]; then
    GRUB_BAK="$STATE_DIR/grub.bak.$(date +%Y%m%d%H%M%S)"
    cp -a /etc/default/grub "$GRUB_BAK"
    patch_grub_defaults /etc/default/grub
    log "grub: GRUB_DEFAULT=saved, panic=10 (backup: $GRUB_BAK)"
    # Pin saved default to the OLD kernel BEFORE installing anything:
    # if we cannot, abort with the machine untouched. Pinning after
    # dpkg would leave entry 0 = new kernel unanchored on failure.
    local pre_old_entry=""
    pre_old_entry="$(grub_entry_for "$OLD_KERNEL" || true)"
    if ! command -v grub-set-default >/dev/null || [ -z "$pre_old_entry" ] \
       || ! grub_set_default_verified "$pre_old_entry"; then
      cp -a "$GRUB_BAK" /etc/default/grub
      die "cannot pin grub default to old kernel $OLD_KERNEL (not in /boot/grub/grub.cfg?); aborted BEFORE install, nothing changed."
    fi
    log "grub: saved default pinned to old kernel $OLD_KERNEL (rollback anchor)"
  fi
  INSTALL_PKG="$pkg"
  trap rollback_hint ERR
  if ! dpkg -i "$deb"; then
    trap - ERR
    rollback_hint
    die "dpkg -i failed for $deb"
  fi
  if command -v update-grub >/dev/null; then
    if ! update-grub; then
      trap - ERR
      rollback_hint
      die "update-grub failed; new kernel entry may be missing from the menu"
    fi
  fi
  trap - ERR
  [ -s "/boot/initrd.img-$kver" ] || warn "no initramfs generated for $kver (initramfs-tools missing?); relying on built-in drivers only"
  mkdir -p "$STATE_DIR"; printf '%s\n' "$kver" > "$STATE_DIR/last_installed" || true
  # Arm the one-time trial boot. Saved default = old kernel first, so a
  # panic (panic=10) reboots back into the old kernel, not a loop.
  local old_entry="" new_entry=""
  old_entry="$(grub_entry_for "$OLD_KERNEL" || true)"
  new_entry="$(grub_entry_for "$kver" || true)"
  if [ -f /etc/default/grub ]; then
    # Fail closed: without a pinned old-kernel default, panic=10 loops
    # back into the new kernel forever.
    if ! command -v grub-set-default >/dev/null || [ -z "$old_entry" ] \
       || ! grub_set_default_verified "$old_entry"; then
      die "cannot re-pin saved grub default to old kernel $OLD_KERNEL after install; trial boot NOT armed. Do NOT reboot until saved default is verified (grub-editenv list) or pick $OLD_KERNEL manually in the grub menu."
    fi
  fi
  if command -v grub-reboot >/dev/null && [ -n "$new_entry" ]; then
    if grub_reboot_verified "$new_entry"; then
      log "trial boot armed: next boot only -> $kver (entry: $new_entry)"
      log "if it panics, panic=10 reboots into the old kernel $OLD_KERNEL."
      log "if it hangs without panicking (emergency mode etc.), hard-reset from the provider panel: the trial entry is one-shot and the saved default is $OLD_KERNEL."
    else
      warn "grub-reboot '$new_entry' failed: trial boot NOT armed. Next reboot boots the old saved default; pick $kver manually in the grub menu to test it."
    fi
  else
    warn "grub-reboot unavailable or no grub entry found for $kver: trial boot NOT armed."
    warn "next reboot boots the old saved default ($OLD_KERNEL); pick $kver manually in the grub menu to test it, then run: $0 confirm"
  fi
  log "installed. After the new kernel boots successfully, make it permanent:"
  log "  $0 confirm        # grub-set-default $kver"
  log "then: $0 brutal     # speedtest + apply Brutal params"
  log "      $0 zram       # compressed RAM swap (50% RAM, zstd)"
  if [ "$REBOOT" = 1 ]; then
    ask_confirm "Reboot now (trial boot)?"
    reboot
  else
    log "reboot when ready: sudo reboot"
  fi
}

# After a successful trial boot: make the running (or given) kernel the
# permanent saved grub default.
cmd_confirm() {
  local kver="${1:-$(uname -r)}"
  [ $# -le 1 ] || die "usage: $0 confirm [kernel-version]"
  need_root confirm
  if [ -f "$STATE_DIR/last_installed" ] && [ "$(cat "$STATE_DIR/last_installed")" != "$kver" ]; then
    warn "last installed nep kernel is $(cat "$STATE_DIR/last_installed"), you are confirming $kver (not yet rebooted into it?)."
    confirm_dangerous "Confirm $kver as permanent default anyway?"
  fi
  command -v grub-set-default >/dev/null \
    || die "grub-set-default not found; cannot set the permanent default"
  [ -f /etc/default/grub ] || die "no /etc/default/grub; not a grub system?"
  mkdir -p "$STATE_DIR"
  GRUB_BAK="$STATE_DIR/grub.bak.$(date +%Y%m%d%H%M%S)"
  cp -a /etc/default/grub "$GRUB_BAK"
  patch_grub_defaults /etc/default/grub
  if command -v update-grub >/dev/null; then update-grub || die "update-grub failed; default unchanged"; fi
  local entry; entry="$(grub_entry_for "$kver" || true)"
  [ -n "$entry" ] || die "no grub menu entry found for kernel $kver in /boot/grub/grub.cfg; default unchanged"
  grub_set_default_verified "$entry" || die "grub-set-default '$entry' failed"
  # clear any leftover one-time entry so it cannot re-arm
  if command -v grub-editenv >/dev/null && [ -f /boot/grub/grubenv ]; then
    grub-editenv /boot/grub/grubenv unset next_entry 2>/dev/null || true
  fi
  log "confirmed: $kver is now the permanent grub default (entry: $entry, GRUB_DEFAULT=saved, panic=10 kept)"
}

# ---------- speedtest ----------
# Cloudflare speed endpoints; prints Mbps (integer).
# Default transfer is 1GB per direction per round: long enough to get
# past slow-start, burst allowances and short-window throttling, so the
# measured rate is the sustained link rate Brutal should be told about
# (50MB rounds read ~15% high on Ciallo). 3 rounds up+down is ~6GB of
# traffic; --size-mb / SPEED_BYTES shrinks it when the box has a tight
# monthly cap. SPEED_MAX_TIME caps each chunk; a partial chunk still
# reports a valid size/time, so slow links measure fine.
#
# Cloudflare caps single requests (measured 2026-12-13): __down rejects
# >=100MB with 403, __up rejects 1GB with 413 and throttles long single
# uploads (500MB averaged half the 50MB rate). So the 1GB is sent as
# sequential 50MB chunks and aggregated as total bytes / total time.
UA="Mozilla/5.0 (X11; Linux x86_64) nep-kernel-install"
SPEED_CHUNK_BYTES=50000000
mbps_of() { # bytes/sec -> Mbps, empty/invalid/<1Mbps -> fail
  awk -v b="${1:-0}" 'BEGIN{m=int(b*8/1000000); if(m>=1){print m; exit 0} exit 1}'
}
agg_mbps() { # total_bytes total_seconds -> Mbps
  awk -v s="$1" -v t="$2" 'BEGIN{if(s>0 && t>0){m=int(s*8/t/1000000); if(m>=1){print m; exit 0}} exit 1}'
}
speed_down() { # bytes -> Mbps; Cloudflare chunks, parallel OVH fallback
  local total="$1" done=0 size_sum=0 time_sum=0 chunk out code size t
  while [ "$done" -lt "$total" ]; do
    chunk=$(( total - done ))
    [ "$chunk" -gt "$SPEED_CHUNK_BYTES" ] && chunk="$SPEED_CHUNK_BYTES"
    out="$(curl -fsS -A "$UA" -o /dev/null \
          -w '%{http_code} %{size_download} %{time_total}' \
          --max-time "$SPEED_MAX_TIME" \
          "https://speed.cloudflare.com/__down?bytes=$chunk" 2>/dev/null || true)"
    read -r code size t <<<"$out"
    if [ "$code" != 200 ] || [ -z "${size:-}" ] || [ "$size" -le 0 ]; then
      break
    fi
    size_sum=$(( size_sum + size ))
    time_sum="$(awk -v a="$time_sum" -v b="$t" 'BEGIN{print a+b}')"
    done=$(( done + chunk ))
    [ "$size" -lt "$chunk" ] && break  # partial (timeout): aggregate stands
  done
  if [ "$size_sum" -ge "$SPEED_CHUNK_BYTES" ] || [ "$done" -ge "$total" ]; then
    agg_mbps "$size_sum" "$time_sum" && return
  fi
  # Cloudflare unavailable: single far-away flows under-measure, so sum
  # 4 parallel range flows (10Gb.dat is 10 Gbit = 1.25GB, ranges fit)
  local seg=$(( total / 4 )) tmp bps; tmp="$(mktemp -d)"
  local i start
  for i in 0 1 2 3; do
    start=$(( i * seg ))
    curl -fsS -A "$UA" -o /dev/null -w '%{speed_download}' \
      --max-time "$SPEED_MAX_TIME" \
      -r "${start}-$(( start + seg - 1 ))" \
      "https://proof.ovh.net/files/10Gb.dat" > "$tmp/$i" 2>/dev/null || true &
  done
  wait
  bps="$(awk '{s+=$1} END{print s+0}' "$tmp"/*)"
  rm -rf "$tmp"
  mbps_of "$bps" && return
  bps="$(curl -fsS -A "$UA" -o /dev/null -w '%{speed_download}' \
        --max-time "$SPEED_MAX_TIME" \
        -r "0-$(( seg - 1 ))" "https://proof.ovh.net/files/10Gb.dat" \
        2>/dev/null || true)"
  mbps_of "$bps"
}
speed_up() { # bytes -> Mbps; sequential Cloudflare chunks, aggregated
  local total="$1" try
  for try in 1 2 3; do
    local done=0 size_sum=0 time_sum=0 chunk out code size t
    while [ "$done" -lt "$total" ]; do
      chunk=$(( total - done ))
      [ "$chunk" -gt "$SPEED_CHUNK_BYTES" ] && chunk="$SPEED_CHUNK_BYTES"
      out="$(head -c "$chunk" /dev/zero | curl -fsS -A "$UA" -o /dev/null \
            -w '%{http_code} %{size_upload} %{time_total}' \
            --max-time "$SPEED_MAX_TIME" \
            -H 'Content-Type: application/octet-stream' --data-binary @- \
            "https://speed.cloudflare.com/__up" 2>/dev/null || true)"
      read -r code size t <<<"$out"
      if [ "$code" != 200 ] || [ -z "${size:-}" ] || [ "$size" -le 0 ]; then
        break
      fi
      size_sum=$(( size_sum + size ))
      time_sum="$(awk -v a="$time_sum" -v b="$t" 'BEGIN{print a+b}')"
      done=$(( done + chunk ))
      [ "$size" -lt "$chunk" ] && break
    done
    if [ "$size_sum" -ge "$SPEED_CHUNK_BYTES" ] || [ "$done" -ge "$total" ]; then
      agg_mbps "$size_sum" "$time_sum" && return
    fi
    sleep $(( try * 3 ))
  done
  return 1
}
median() { sort -n | awk '{a[NR]=$1} END{print (NR%2)?a[(NR+1)/2]:int((a[NR/2]+a[NR/2+1])/2)}'; }
maxv() { sort -n | tail -1; }

# htb/tbf rate cap on egress, Mbps, empty if none. Brutal must not exceed it.
tc_cap_mbps() {
  command -v tc >/dev/null || return 0
  command -v ip >/dev/null || return 0
  local dev
  # dev is the token after "dev" in `ip route get` output; fixed-column
  # parsing breaks when there is no "via" (directly connected gateway).
  dev="$(ip route get 1.1.1.1 2>/dev/null \
         | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  [ -n "$dev" ] || dev="$(ip route show default 2>/dev/null \
         | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  [ -n "$dev" ] || return 0
  # smallest class rate = the binding cap (parent classes repeat it)
  tc class show dev "$dev" 2>/dev/null \
    | grep -oE 'rate [0-9]+(\.[0-9]+)?[KMG]?bit' \
    | awk '{v=$2; sub(/bit$/,"",v); u=substr(v,length(v),1);
            if(u=="K"){sub(/K$/,"",v); v/=1000}
            else if(u=="G"){sub(/G$/,"",v); v*=1000}
            else if(u=="M"){sub(/M$/,"",v)}
            else v/=1000000;
            if(min=="" || v<min) min=v}
           END{if(min!="") printf "%d", min}'
}

# Echoes "brutal_up brutal_down". Manual overrides are used as-is
# (no SAFETY, no tc cap): the user stated the rate they want.
# Measured up: min(tc cap, measured max) * 0.95 when a cap exists --
# cap alone over-sends when it sits above the real uplink (gouyun:
# cap 1052 vs measured ~688 -> 999 generated, oversend); measured
# median alone under-shoots (Ciallo). Without a cap: max * SAFETY.
compute_brutal_rates() { # cap up_max down_max
  local cap="$1" up_max="$2" down_max="$3" brutal_up brutal_down
  if [ -n "$UP_OVERRIDE" ]; then
    brutal_up="$UP_OVERRIDE"
  elif [ -n "$cap" ] && [ "$cap" -gt 0 ]; then
    brutal_up="$(awk -v c="$cap" -v m="$up_max" \
      'BEGIN{v=(c<m?c:m)*0.95; v=int(v); if(v<1)v=1; print v}')"
  else
    brutal_up="$(awk -v m="$up_max" -v s="$SAFETY" \
      'BEGIN{v=int(m*s); if(v<1)v=1; print v}')"
  fi
  if [ -n "$DOWN_OVERRIDE" ]; then
    brutal_down="$DOWN_OVERRIDE"
  else
    brutal_down="$(awk -v m="$down_max" -v s="$SAFETY" \
      'BEGIN{v=int(m*s); if(v<1)v=1; print v}')"
  fi
  echo "$brutal_up $brutal_down"
}

cmd_brutal() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --rounds)
        [ $# -ge 2 ] || die "--rounds requires a value"
        is_pos_int "$2" || die "--rounds must be a positive integer (got: $2)"
        [ "$2" -le 20 ] || die "--rounds too large (max 20, got: $2)"
        ROUNDS="$2"; shift 2;;
      --size-mb)
        [ $# -ge 2 ] || die "--size-mb requires a value"
        is_pos_int "$2" || die "--size-mb must be a positive integer (got: $2)"
        [ "$2" -le 10000 ] || die "--size-mb too large (max 10000, got: $2)"
        SPEED_BYTES=$(( $2 * 1000000 )); shift 2;;
      --apply-sing-box)
        [ $# -ge 2 ] || die "--apply-sing-box requires a config path"
        SING_BOX_CONFIG="$2"; shift 2;;
      --down-mbps|--down)
        [ $# -ge 2 ] || die "$1 requires a value"
        is_pos_int "$2" || die "$1 must be a positive integer Mbps (got: $2)"
        DOWN_OVERRIDE="$2"; shift 2;;
      --up-mbps|--up)
        [ $# -ge 2 ] || die "$1 requires a value"
        is_pos_int "$2" || die "$1 must be a positive integer Mbps (got: $2)"
        UP_OVERRIDE="$2"; shift 2;;
      --yes) ASSUME_YES=1; shift;;
      *) die "unknown arg: $1";;
    esac
  done
  awk -v s="$SAFETY" 'BEGIN{exit !(s>0 && s<=1)}' \
    || die "SAFETY must be a number in (0,1] (got: $SAFETY)"
  is_pos_int "$SPEED_BYTES" \
    || die "SPEED_BYTES must be a positive integer (got: $SPEED_BYTES)"
  is_pos_int "$SPEED_MAX_TIME" \
    || die "SPEED_MAX_TIME must be a positive integer (got: $SPEED_MAX_TIME)"
  need_root brutal
  local avail; avail="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"
  case " $avail " in
    *" brutal "*) ;;
    *) die "brutal not available (have: $avail). Boot the nep2 kernel first: $0 install <deb> && reboot && $0 confirm";;
  esac
  command -v curl >/dev/null || die "curl required"
  log "kernel $(uname -r), congestion available: $avail"
  log "speedtest: $ROUNDS rounds x $((SPEED_BYTES/1000000))MB down + $((SPEED_BYTES/1000000))MB up (Cloudflare, ~$((ROUNDS*SPEED_BYTES*2/1000000000))GB traffic), safety factor $SAFETY"
  [ -n "$UP_OVERRIDE" ] && log "manual up override: ${UP_OVERRIDE} Mbps (used as-is, no SAFETY/cap)"
  [ -n "$DOWN_OVERRIDE" ] && log "manual down override: ${DOWN_OVERRIDE} Mbps (used as-is, no SAFETY)"

  local downs="" ups="" i d u
  for i in $(seq 1 "$ROUNDS"); do
    if [ -n "$DOWN_OVERRIDE" ]; then d="$DOWN_OVERRIDE";
    else d="$(speed_down "$SPEED_BYTES")" || d=""; fi
    if [ -n "$UP_OVERRIDE" ]; then u="$UP_OVERRIDE";
    else u="$(speed_up "$SPEED_BYTES")" || u=""; fi
    log "round $i: down ${d:-fail} Mbps, up ${u:-fail} Mbps"
    [ -n "$d" ] && [ "$d" -gt 0 ] && downs="$downs$d
"
    [ -n "$u" ] && [ "$u" -gt 0 ] && ups="$ups$u
"
  done
  [ -n "$downs" ] || [ -n "$ups" ] || die "all speedtest rounds failed (retry later or pass --up-mbps/--down-mbps)"
  # Download: 1GB rounds, take MAX. Short CF __down transfers can badly
  # under-measure on some links (Ciallo: 59-134 Mbps at 100MB vs ~780 at
  # 50MB), and a median of throttled rounds would strangle brutal
  # down_mbps. The fastest round is closest to the real link; SAFETY
  # below still leaves headroom.
  local down_max up_med cap
  down_max="$(printf '%s' "$downs" | maxv)"
  up_med="$(printf '%s' "$ups" | median)"
  if [ -z "$downs" ]; then
    warn "download speedtest unavailable; estimating down = up (${up_med} Mbps). Override with --down-mbps if link is asymmetric."
    down_max="$up_med"
  fi
  if [ -z "$ups" ]; then
    warn "upload speedtest unavailable; estimating up = down (${down_max} Mbps). Override with --up-mbps if link is asymmetric."
    up_med="$down_max"
  fi
  cap="$(tc_cap_mbps || true)"
  [ -n "$cap" ] && [ "$cap" -gt 0 ] && log "egress tc rate cap detected: ${cap} Mbps"

  local brutal_up brutal_down up_max
  up_max="$(printf '%s' "$ups" | maxv)"
  [ -n "$up_max" ] && [ "$up_max" -gt 0 ] || up_max="$up_med"
  read -r brutal_up brutal_down <<EOF
$(compute_brutal_rates "$cap" "$up_max" "$down_max")
EOF
  log "measured: down max ${down_max} / up max ${up_max} (median ${up_med}) Mbps, tc cap ${cap:-none}"
  log "brutal params:   up_mbps=$brutal_up down_mbps=$brutal_down (per-connection, mux only)"

  mkdir -p "$STATE_DIR"
  cat > "$BRUTAL_ENV" <<EOF
# generated by nep-kernel install.sh $(date -Is)
# measured down_max=${down_max}Mbps up_max=${up_max}Mbps up_median=${up_med}Mbps rounds=$ROUNDS speed_bytes=$SPEED_BYTES safety=$SAFETY tc_cap=${cap:-none} up_override=${UP_OVERRIDE:-none} down_override=${DOWN_OVERRIDE:-none}
# brutal_up = override as-is, else min(tc_cap,up_max)*0.95, else up_max*safety; brutal_down = override as-is, else down_max*safety
BRUTAL_UP_MBPS=$brutal_up
BRUTAL_DOWN_MBPS=$brutal_down
EOF
  cat > "$BRUTAL_JSON" <<EOF
{
  "multiplex": {
    "enabled": true,
    "brutal": {
      "enabled": true,
      "up_mbps": $brutal_up,
      "down_mbps": $brutal_down
    }
  }
}
EOF
  # keep system default on bbr(v3)+fq; brutal is per-socket only
  cat > /etc/sysctl.d/zzzzz-nep-brutal.conf <<'EOF'
# nep-kernel: default stays bbr(v3); brutal is per-socket via sing-box.
# Do NOT set net.ipv4.tcp_congestion_control=brutal (no params => ~1Mbps).
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  sysctl -q -p /etc/sysctl.d/zzzzz-nep-brutal.conf || true
  log "wrote $BRUTAL_ENV and $BRUTAL_JSON; default congestion = $(cat /proc/sys/net/ipv4/tcp_congestion_control)"

  if [ -n "$SING_BOX_CONFIG" ]; then
    apply_sing_box "$SING_BOX_CONFIG" "$brutal_up" "$brutal_down"
  else
    log "apply: merge $BRUTAL_JSON into your sing-box inbound (multiplex.brutal),"
    log "       or rerun: $0 brutal --apply-sing-box /etc/sing-box/config.json"
    log "       client side needs multiplex.brutal too (up/down swapped from client view)."
  fi
  verify_brutal_socket "$brutal_up"
}

apply_sing_box() {
  local cfg="$1" up="$2" down="$3" bak
  [ -f "$cfg" ] || die "sing-box config not found: $cfg"
  command -v python3 >/dev/null || die "python3 required for --apply-sing-box"
  bak="$cfg.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$cfg" "$bak"
  # Only inbound types that support multiplex get patched; tun/direct/
  # mixed/socks/http etc. would make sing-box reject the whole config.
  # Write is atomic (tmp in same dir + rename, mode/owner preserved).
  if ! UP="$up" DOWN="$down" python3 - "$cfg" <<'PY'
import json, os, sys, tempfile
p = sys.argv[1]
MUX_TYPES = {"vless", "vmess", "trojan", "shadowsocks",
             "anytls"}
try:
    with open(p) as fh:
        cfg = json.load(fh)
except Exception as e:
    sys.exit(f"cannot parse {p}: {e}")
up, down = int(os.environ["UP"]), int(os.environ["DOWN"])
patched, skipped = [], []
for ib in cfg.get("inbounds", []):
    t = ib.get("type", "?")
    if t not in MUX_TYPES:
        skipped.append(t)
        continue
    mux = ib.setdefault("multiplex", {})
    mux["enabled"] = True
    mux["brutal"] = {"enabled": True, "up_mbps": up, "down_mbps": down}
    patched.append(t)
if not patched:
    sys.exit("no multiplex-capable inbounds in config "
             f"(found: {skipped or 'none'}); config left unchanged")
st = os.stat(p)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(p)),
                           prefix=".sing-box-", suffix=".tmp")
try:
    with os.fdopen(fd, "w") as fh:
        json.dump(cfg, fh, indent=2, ensure_ascii=False)
        fh.write("\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.chmod(tmp, st.st_mode & 0o7777)
    try:
        os.chown(tmp, st.st_uid, st.st_gid)
    except OSError:
        pass
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
print(f"patched {len(patched)} inbound(s) {patched}, "
      f"skipped {len(skipped)} {skipped}", file=sys.stderr)
PY
  then
    die "failed to patch $cfg; original left unchanged (backup: $bak)"
  fi
  # Validate with the real binary when available; roll back on failure.
  local sb=""
  sb="$(command -v sing-box || true)"
  [ -n "$sb" ] || { [ -x /usr/local/bin/sing-box ] && sb=/usr/local/bin/sing-box; }
  if [ -n "$sb" ]; then
    if "$sb" check -D "$(dirname "$cfg")" -c "$cfg" >&2; then
      log "sing-box check OK: $cfg"
    else
      cp -a "$bak" "$cfg"
      die "sing-box check failed on patched $cfg; restored backup $bak. Fix the config / brutal params and rerun."
    fi
  else
    warn "sing-box binary not found; patched config NOT validated with 'sing-box check' (backup: $bak)"
  fi
  log "patched $cfg (backup: $bak). Restart sing-box to apply: systemctl restart sing-box"
}

verify_brutal_socket() { # up_mbps: prove per-socket brutal + params work
  command -v python3 >/dev/null || { warn "python3 missing, skip socket verify"; return 0; }
  UP="$1" python3 - <<'PY' || warn "brutal socket verify failed"
import os, socket, struct
TCP_CONGESTION, TCP_BRUTAL_PARAMS, TCP_BRUTAL_VERSION = 13, 23301, 23302
rate = int(os.environ["UP"]) * 1000000 // 8  # bytes/s
s = None
for host in ("speed.cloudflare.com", "github.com", "1.1.1.1"):
    try:
        s = socket.create_connection((host, 443), timeout=8)
        break
    except OSError:
        continue
if s is None:
    raise SystemExit("no verify target reachable")
s.setsockopt(socket.IPPROTO_TCP, TCP_CONGESTION, b"brutal")
s.setsockopt(socket.IPPROTO_TCP, TCP_BRUTAL_PARAMS, struct.pack("<QI", rate, 15))
raw = s.getsockopt(socket.IPPROTO_TCP, TCP_BRUTAL_VERSION, 16)
ver = "".join(chr(c) for c in raw if 32 <= c < 127).strip() or "unknown"
print(f"[nep-kernel] brutal socket OK, version {ver}, rate {rate} B/s",
      file=__import__("sys").stderr)
s.close()
PY
}

# ---------- zram ----------
# Compressed RAM swap for small-memory VPS: default 50% of RAM, zstd.
# Idle pages get compressed in RAM instead of evicting page cache or
# hitting disk swap; unused zram costs ~nothing. Existing disk swap is
# kept untouched at its (lower) priority: zram runs at prio 100 so it
# is used first. Persistence is a plain systemd oneshot (no extra
# package): nep-zram.service re-creates the device at boot, sized from
# MemTotal at boot time, so RAM resizes are picked up automatically.
# vm.swappiness=100 + vm.page-cluster=0 are the usual zram tunings
# (swap is cheap RAM, and readahead clustering only wastes CPU).
ZRAM_UNIT="/etc/systemd/system/nep-zram.service"
ZRAM_HELPER="/usr/local/sbin/nep-zram-start"
ZRAM_SYSCTL="/etc/sysctl.d/zzzzz-nep-zram.conf"
ZRAM_ENV="$STATE_DIR/zram.env"

zram_mem_total_kb() { awk '/^MemTotal:/{print $2}' /proc/meminfo; }

zram_active() { # zram0 currently an active swap device?
  awk '$1=="/dev/zram0"{f=1} END{exit !f}' /proc/swaps
}
zram_used_kb() {
  awk '$1=="/dev/zram0"{print $4}' /proc/swaps
}
zram_current_algo() { # selected algorithm, e.g. zstd
  sed -n 's/.*\[\([^]]*\)\].*/\1/p' /sys/block/zram0/comp_algorithm 2>/dev/null
}

zram_write_persistence() { # percent algo
  local percent="$1" algo="$2"
  mkdir -p "$STATE_DIR"
  # Helper script, NOT inline ExecStart: systemd expands % specifiers in
  # unit files, so awk's "%d" was eaten and nep-zram failed after reboot
  # (seen on Acck-NHK 2026-12-13).
  cat > "$ZRAM_HELPER" <<EOF
#!/bin/sh
# nep-kernel zram start (${percent}% of RAM, ${algo}); generated by install.sh
modprobe zram 2>/dev/null || true
grep -q "^/dev/zram0 " /proc/swaps && exit 0
echo ${algo} > /sys/block/zram0/comp_algorithm
awk -v p=${percent} '/^MemTotal:/{printf "%d", \$2*1024*p/100}' /proc/meminfo > /sys/block/zram0/disksize
mkswap /dev/zram0
swapon -p 100 /dev/zram0
EOF
  chmod 755 "$ZRAM_HELPER"
  cat > "$ZRAM_UNIT" <<EOF
[Unit]
Description=nep-kernel zram swap (${percent}% of RAM, ${algo})
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$ZRAM_HELPER
ExecStop=/bin/sh -c 'swapoff /dev/zram0 2>/dev/null || true; echo 1 > /sys/block/zram0/reset 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF
  cat > "$ZRAM_SYSCTL" <<'EOF'
# nep-kernel zram tuning: swap is compressed RAM, use it earlier and
# without readahead clustering.
vm.swappiness = 100
vm.page-cluster = 0
EOF
  cat > "$ZRAM_ENV" <<EOF
# generated by nep-kernel install.sh $(date -Is)
ZRAM_PERCENT=$percent
ZRAM_ALGO=$algo
ZRAM_PRIORITY=100
EOF
  sysctl -q -p "$ZRAM_SYSCTL" || warn "could not apply $ZRAM_SYSCTL live (applies at boot)"
  if command -v systemctl >/dev/null; then
    systemctl daemon-reload || warn "systemctl daemon-reload failed"
    systemctl enable nep-zram.service >/dev/null 2>&1 \
      || warn "could not enable nep-zram.service; zram will not survive reboot"
  else
    warn "systemctl not found; zram enabled now but NOT persistent across reboot"
  fi
}

cmd_zram() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --size-percent)
        [ $# -ge 2 ] || die "--size-percent requires a value"
        is_pos_int "$2" || die "--size-percent must be a positive integer (got: $2)"
        [ "$2" -le 100 ] || die "--size-percent too large (max 100, got: $2)"
        ZRAM_PERCENT="$2"; shift 2;;
      --algo)
        [ $# -ge 2 ] || die "--algo requires a value"
        case "$2" in zstd|lz4|lz4hc|deflate) ZRAM_ALGO="$2";;
          *) die "--algo must be zstd|lz4|lz4hc|deflate (got: $2)";;
        esac
        shift 2;;
      --disable) ZRAM_DISABLE=1; shift;;
      --yes) ASSUME_YES=1; shift;;
      *) die "unknown arg: $1";;
    esac
  done
  need_root zram

  if [ "$ZRAM_DISABLE" = 1 ]; then
    if zram_active; then
      local used_kb avail_kb
      used_kb="$(zram_used_kb)"; used_kb="${used_kb:-0}"
      avail_kb="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
      if [ "$used_kb" -gt "$avail_kb" ] && [ "${FORCE:-0}" != 1 ]; then
        die "zram holds ${used_kb}KiB but only ${avail_kb}KiB RAM available; swapoff could OOM. Free memory first or set FORCE=1."
      fi
      log "swapoff /dev/zram0 (used ${used_kb}KiB)"
      swapoff /dev/zram0 || die "swapoff /dev/zram0 failed"
    fi
    [ -e /sys/block/zram0/reset ] && { echo 1 > /sys/block/zram0/reset || true; }
    if command -v systemctl >/dev/null; then
      systemctl disable nep-zram.service >/dev/null 2>&1 || true
    fi
    rm -f "$ZRAM_UNIT" "$ZRAM_HELPER" "$ZRAM_SYSCTL" "$ZRAM_ENV"
    command -v systemctl >/dev/null && { systemctl daemon-reload || true; }
    # restore kernel defaults live
    sysctl -q vm.swappiness=60 vm.page-cluster=3 || true
    log "zram disabled and persistence removed (disk swap untouched)"
    swapon --show || true
    return 0
  fi

  is_pos_int "$ZRAM_PERCENT" && [ "$ZRAM_PERCENT" -le 100 ] \
    || die "ZRAM_PERCENT must be 1-100 (got: $ZRAM_PERCENT)"
  case "$ZRAM_ALGO" in zstd|lz4|lz4hc|deflate) ;;
    *) die "ZRAM_ALGO must be zstd|lz4|lz4hc|deflate (got: $ZRAM_ALGO)";;
  esac
  command -v mkswap >/dev/null && command -v swapon >/dev/null \
    || die "mkswap/swapon not found (util-linux)"

  if [ ! -e /sys/block/zram0 ]; then
    modprobe zram 2>/dev/null || true
  fi
  [ -e /sys/block/zram0/comp_algorithm ] \
    || die "no /dev/zram0: kernel lacks CONFIG_ZRAM (nep2 ships it as module; boot the nep2 kernel first)"

  local mem_kb want_bytes cur_bytes cur_algo
  mem_kb="$(zram_mem_total_kb)"
  is_pos_int "${mem_kb:-0}" || die "cannot read MemTotal from /proc/meminfo"
  want_bytes=$(( mem_kb * 1024 * ZRAM_PERCENT / 100 ))
  cur_bytes="$(cat /sys/block/zram0/disksize 2>/dev/null || echo 0)"
  cur_algo="$(zram_current_algo)"

  if zram_active; then
    # already on: only touch it if size/algo actually differ, and
    # never swapoff a zram that holds pages without FORCE.
    local diff=$(( cur_bytes > want_bytes ? cur_bytes - want_bytes : want_bytes - cur_bytes ))
    if [ "$cur_algo" = "$ZRAM_ALGO" ] && [ "$diff" -lt 16777216 ]; then
      log "zram already active: $((cur_bytes/1024/1024))MiB $cur_algo (want ${ZRAM_PERCENT}% of $((mem_kb/1024))MiB RAM); refreshing persistence only"
      zram_write_persistence "$ZRAM_PERCENT" "$ZRAM_ALGO"
      swapon --show || true
      return 0
    fi
    local used_kb; used_kb="$(zram_used_kb)"; used_kb="${used_kb:-0}"
    if [ "$used_kb" -gt 0 ] && [ "${FORCE:-0}" != 1 ]; then
      die "zram active with ${used_kb}KiB in use (size $((cur_bytes/1024/1024))MiB $cur_algo, want $((want_bytes/1024/1024))MiB $ZRAM_ALGO); refusing to swapoff/resize. Set FORCE=1 to force."
    fi
    log "reconfiguring zram: $((cur_bytes/1024/1024))MiB $cur_algo -> $((want_bytes/1024/1024))MiB $ZRAM_ALGO"
    swapoff /dev/zram0 || die "swapoff /dev/zram0 failed"
    echo 1 > /sys/block/zram0/reset || die "zram reset failed"
  elif [ "${cur_bytes:-0}" != 0 ]; then
    # configured but not swapped on: reset so algo/size can be set
    echo 1 > /sys/block/zram0/reset || die "zram reset failed"
  fi

  if ! grep -qw "$ZRAM_ALGO" /sys/block/zram0/comp_algorithm; then
    die "compression algorithm '$ZRAM_ALGO' not available (have: $(cat /sys/block/zram0/comp_algorithm)); rebuild with CONFIG_ZRAM_BACKEND_$(printf '%s' "$ZRAM_ALGO" | tr 'a-z' 'A-Z')=y or pick another --algo"
  fi
  echo "$ZRAM_ALGO" > /sys/block/zram0/comp_algorithm \
    || die "failed to set comp_algorithm=$ZRAM_ALGO"
  echo "$want_bytes" > /sys/block/zram0/disksize \
    || die "failed to set disksize=$want_bytes"
  mkswap /dev/zram0 >/dev/null || die "mkswap /dev/zram0 failed"
  swapon -p 100 /dev/zram0 || die "swapon /dev/zram0 failed"

  zram_write_persistence "$ZRAM_PERCENT" "$ZRAM_ALGO"
  log "zram enabled: $((want_bytes/1024/1024))MiB (${ZRAM_PERCENT}% of $((mem_kb/1024))MiB RAM), $ZRAM_ALGO, priority 100, persistent via nep-zram.service"
  swapon --show || true
  free -m || true
}

cmd_status() {
  echo "kernel:      $(uname -r)"
  echo "available:   $(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"
  echo "default:     $(cat /proc/sys/net/ipv4/tcp_congestion_control) / $(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo n/a)"
  # grub default / trial-boot state
  if [ -f /etc/default/grub ]; then
    echo "grub:        $(grep -E '^GRUB_DEFAULT=' /etc/default/grub | tail -1 || echo 'GRUB_DEFAULT unset')"
    echo "grub cmdline:$(grep -E '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub | tail -1 | sed 's/^GRUB_CMDLINE_LINUX_DEFAULT=//' || echo ' unset')"
  else
    echo "grub:        no /etc/default/grub"
  fi
  if command -v grub-editenv >/dev/null && [ -f /boot/grub/grubenv ]; then
    local env_out
    env_out="$(grub-editenv /boot/grub/grubenv list 2>/dev/null || true)"
    echo "grub saved:  $(printf '%s\n' "$env_out" | sed -n 's/^saved_entry=//p' | head -1 || true)"
    local next_entry
    next_entry="$(printf '%s\n' "$env_out" | sed -n 's/^next_entry=//p' | head -1 || true)"
    [ -n "$next_entry" ] && echo "grub trial:  next boot only -> $next_entry (run '$0 confirm' after it boots OK)"
  fi
  # brutal params + whether they are applied to sing-box
  if [ -f "$BRUTAL_ENV" ]; then
    echo "brutal env:"; cat "$BRUTAL_ENV"
  else
    echo "brutal env:  not generated yet ($0 brutal)"
  fi
  [ -f /etc/sysctl.d/zzzzz-nep-brutal.conf ] \
    && echo "brutal sysctl: /etc/sysctl.d/zzzzz-nep-brutal.conf present (bbr+fq default)" \
    || echo "brutal sysctl: not written yet"
  local cfg found=""
  for cfg in ${SING_BOX_CONFIG:+"$SING_BOX_CONFIG"} \
             /etc/sing-box/config.json /usr/local/etc/sing-box/config.json; do
    [ -f "$cfg" ] || continue
    found="$cfg"; break
  done
  if [ -z "$found" ]; then
    echo "sing-box:    no config found in usual paths; brutal applied state unknown"
  elif command -v python3 >/dev/null; then
    CFG="$found" python3 - <<'PY'
import json, os
p = os.environ["CFG"]
try:
    cfg = json.load(open(p))
except Exception as e:
    print(f"sing-box:    {p} unparsable: {e}")
    raise SystemExit
rows = []
for ib in cfg.get("inbounds", []):
    b = (ib.get("multiplex") or {}).get("brutal") or {}
    if b.get("enabled"):
        rows.append(f"{ib.get('type','?')} up={b.get('up_mbps')} down={b.get('down_mbps')}")
print(f"sing-box:    {p}: " + ("brutal applied to " + ", ".join(rows)
                              if rows else "brutal NOT applied to any inbound"))
PY
  else
    grep -q '"brutal"' "$found" \
      && echo "sing-box:    $found mentions brutal (install python3 for detail)" \
      || echo "sing-box:    $found: brutal NOT applied"
  fi
  if awk '$1=="/dev/zram0"{f=1} END{exit !f}' /proc/swaps; then
    echo "zram:        $(awk '$1=="/dev/zram0"{printf "%sKiB used %sKiB prio %s", $3, $4, $5}' /proc/swaps) algo=$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' /sys/block/zram0/comp_algorithm 2>/dev/null) disksize=$(cat /sys/block/zram0/disksize 2>/dev/null)"
    [ -f /sys/block/zram0/mm_stat ] && echo "zram mm_stat: $(cat /sys/block/zram0/mm_stat)  # orig compr mem_used limit max_used same_pages pages_compacted huge_pages"
  else
    echo "zram:        not active ($0 zram)"
  fi
  ls /boot/vmlinuz-* 2>/dev/null | sed 's/^/boot image:  /' || true
}

usage() {
  cat <<'EOF'
nep-kernel installer + TCP Brutal auto-tune (Debian amd64, virtio VPS)

One-click menu:
  curl -q -fsSL "https://raw.githubusercontent.com/MechanicF/nep-kernel/main/get.sh" | sudo bash
  # installs /usr/local/sbin/nep-kernel and opens the menu; later: sudo nep-kernel

Usage:
  install.sh                 interactive menu (terminal only)
  install.sh menu            interactive menu
  install.sh install [--reboot] [kernel.deb|https://.../kernel.deb]
                             install kernel (trial boot; old kernel kept)
  install.sh confirm [ver]   after trial boot OK: permanent grub default
  install.sh brutal [--rounds N] [--size-mb N] [--up-mbps N]
                    [--down-mbps N] [--apply-sing-box cfg]
                             speedtest (default 1GB up + 1GB down x3,
                             ~6GB traffic) and write Brutal params
  install.sh zram [--size-percent N] [--algo zstd|lz4|lz4hc|deflate]
                  [--disable]  compressed RAM swap (default 50% RAM, zstd)
  install.sh status          kernel / congestion / grub / brutal / zram
  install.sh help            this text

Env: DEB_URL, DEB_SHA256, ASSUME_YES=1, FORCE=1, SAFETY, SPEED_BYTES,
     SPEED_MAX_TIME (see header comments in the script for details).
Brutal is per-socket only; never set it as system default congestion.
EOF
}

# ---------- interactive menu ----------
# Eric-style numbered menu for humans; every entry just calls the same
# cmd_* functions the CLI uses, in a subshell so a die/failure in one
# action returns to the menu instead of killing it.
menu_prompt() { # $1=label $2=default -> echoes answer (default if empty)
  local ans
  read -r -p "$1 [$2]: " ans || ans=""
  printf '%s' "${ans:-$2}"
}

cmd_menu() {
  [ -t 0 ] || die "menu needs an interactive terminal (stdin is not a tty); use subcommands: install|confirm|brutal|zram|status"
  local choice deb reboot size rounds cfg percent algo
  while true; do
    cat >&2 <<EOF

================ nep-kernel ================
 kernel : $(uname -r)
 default: $(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo '?') / $(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo '?')   available: $(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || echo '?')
 zram   : $(awk '$1=="/dev/zram0"{printf "%sKiB prio %s", $3, $5; f=1} END{if(!f) printf "off"}' /proc/swaps 2>/dev/null || echo '?')
 brutal : $([ -f "$BRUTAL_ENV" ] && grep -E '^BRUTAL_(UP|DOWN)_MBPS=' "$BRUTAL_ENV" | tr '\n' ' ' || echo 'params not generated yet')
--------------------------------------------
  1) status            查看状态
  2) install kernel    装特化内核 (trial boot, 旧内核保留回滚)
  3) confirm           试启动成功后设为永久默认
  4) brutal            测速生成 Brutal 参数 (默认约 6GB 流量)
  5) zram on           开 zram 压缩内存 swap
  6) zram off          关 zram
  7) help              帮助
  0) exit              退出
============================================
EOF
    read -r -p "请选择 [0-7]: " choice || { echo >&2; return 0; }
    case "$choice" in
      1) ( cmd_status ) || warn "status failed";;
      2)
        deb="$(menu_prompt 'deb 路径或 https URL (空=GitHub Release 自动找)' '')"
        reboot="$(menu_prompt '装完立即重启试启动? y/N' 'N')"
        case "$reboot" in
          y|Y|yes|YES)
            if [ -n "$deb" ]; then ( cmd_install --reboot "$deb" ) || warn "install failed"
            else ( cmd_install --reboot ) || warn "install failed"; fi;;
          *)
            if [ -n "$deb" ]; then ( cmd_install "$deb" ) || warn "install failed"
            else ( cmd_install ) || warn "install failed"; fi;;
        esac;;
      3) ( cmd_confirm ) || warn "confirm failed";;
      4)
        size="$(menu_prompt '每轮每方向测速 MB (1000=约6GB总流量)' '1000')"
        rounds="$(menu_prompt '轮数' '3')"
        cfg="$(menu_prompt 'sing-box 配置路径 (空=只写参数文件)' '')"
        if ! is_pos_int "$size" || ! is_pos_int "$rounds"; then
          warn "size/rounds must be positive integers"
        elif [ -n "$cfg" ]; then
          ( cmd_brutal --size-mb "$size" --rounds "$rounds" --apply-sing-box "$cfg" ) || warn "brutal failed"
        else
          ( cmd_brutal --size-mb "$size" --rounds "$rounds" ) || warn "brutal failed"
        fi;;
      5)
        percent="$(menu_prompt 'zram 占内存 %' '50')"
        algo="$(menu_prompt '压缩算法 zstd|lz4|lz4hc|deflate' 'zstd')"
        case "$algo" in
          zstd|lz4|lz4hc|deflate)
            if is_pos_int "$percent"; then
              ( cmd_zram --size-percent "$percent" --algo "$algo" ) || warn "zram failed"
            else warn "percent must be a positive integer"; fi;;
          *) warn "unknown algo: $algo";;
        esac;;
      6) ( cmd_zram --disable ) || warn "zram --disable failed";;
      7) usage;;
      0|q|quit|exit) return 0;;
      '') ;;
      *) warn "unknown choice: $choice";;
    esac
  done
}

main() {
  if [ $# -eq 0 ]; then
    # No args: humans get the menu. Non-interactive no-arg runs used to
    # mean "install"; keep that only when the caller explicitly opted in
    # (ASSUME_YES=1 or DEB_URL set) so `curl ... | bash` can never
    # silently install a kernel.
    if [ -t 0 ]; then cmd_menu
    elif [ "${ASSUME_YES:-0}" = 1 ] || [ -n "${DEB_URL:-}" ]; then cmd_install
    else usage >&2; die "no command given (non-interactive); use install|confirm|brutal|zram|status|menu"
    fi
    return
  fi
  case "$1" in
    menu)    cmd_menu;;
    install) shift; cmd_install "$@";;
    confirm) shift; cmd_confirm "$@";;
    brutal)  shift; cmd_brutal "$@";;
    zram)    shift; cmd_zram "$@";;
    status)  cmd_status;;
    -h|--help|help) usage;;
    http://*) die "refusing plain http:// deb URL (no integrity, MITM = root RCE): $1 -- use https:// or a local file";;
    *.deb|https://*) cmd_install "$@";;
    *) die "unknown command: $1 (menu|install|confirm|brutal|zram|status)";;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
