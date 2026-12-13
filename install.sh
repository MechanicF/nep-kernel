#!/bin/bash
# nep-kernel installer + TCP Brutal auto-tune
# 1C1G virtio proxy servers (sing-box / mihomo / xray), Debian amd64.
#
# Usage:
#   ./install.sh [kernel.deb|https://.../kernel.deb]   # install kernel (default)
#   ./install.sh install [--reboot] [deb|url]
#   ./install.sh brutal [--rounds N] [--up-mbps N] [--down-mbps N] [--apply-sing-box cfg]
#   ./install.sh status
#
# Env: DEB_URL=...  ASSUME_YES=1  SAFETY=0.9 (brutal rate = measured * SAFETY)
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
DOWN_OVERRIDE=""
UP_OVERRIDE=""
REBOOT=0
SING_BOX_CONFIG=""

log()  { printf '[nep-kernel] %s\n' "$*"; }
warn() { printf '[nep-kernel] WARN: %s\n' "$*" >&2; }
die()  { printf '[nep-kernel] ERROR: %s\n' "$*" >&2; exit 1; }

need_root() { [ "$(id -u)" = 0 ] || die "run as root (sudo $0 $*)"; }

confirm() {
  [ "${ASSUME_YES:-0}" = 1 ] && return 0
  [ -t 0 ] || die "non-interactive shell; set ASSUME_YES=1 to proceed"
  local ans; read -r -p "$1 [y/N] " ans
  case "$ans" in y|Y|yes|YES) ;; *) die "aborted";; esac
}

# ---------- kernel install ----------
find_deb() {
  local src="${1:-${DEB_URL:-}}"
  if [ -n "$src" ]; then
    case "$src" in
      http://*|https://*)
        local tmp; tmp="$(mktemp -d)/kernel.deb"
        log "downloading $src"
        curl -fL --retry 3 -o "$tmp" "$src" || die "download failed: $src"
        echo "$tmp"; return;;
      *) [ -f "$src" ] || die "deb not found: $src"; echo "$src"; return;;
    esac
  fi
  # local deb next to the script / cwd
  local f
  f="$(ls -t ./linux-image-*-nep*.deb "$(dirname "$0")"/linux-image-*-nep*.deb 2>/dev/null | head -1 || true)"
  if [ -n "$f" ]; then echo "$f"; return; fi
  # GitHub Releases latest .deb asset
  log "no local deb, querying GitHub Releases ($REPO)"
  local url
  url="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null \
        | grep -o '"browser_download_url": *"[^"]*\.deb"' | head -1 | cut -d'"' -f4 || true)"
  if [ -n "$url" ]; then find_deb "$url"; return; fi
  die "no kernel deb found. Build one via GitHub Actions ($REPO -> Actions -> Build kernel), download the artifact, then: $0 ./linux-image-*-nep2_*.deb  (or pass a URL / set DEB_URL)"
}


# ---------- root disk driver check ----------
# The trimmed kernel only guarantees virtio-blk + virtio-scsi root disks.
# Installing a kernel without the root disk driver = unbootable box
# (gouyun lesson: /dev/sda1 via virtio-scsi, old nep2 had SCSI cut).
# Verify against the config shipped inside the deb (/boot/config-*),
# not just "some virtio device exists" (virtio_net alone proves nothing).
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
        warn "this kernel drops physical ATA/SCSI HBA drivers; reboot may not find root."
        confirm "Install anyway (you have console/rollback)?"
        return 0
      fi ;;
    nvme*)
      need="BLK_DEV_NVME"
      warn "root disk is NVMe; nep2 config has BLK_DEV_NVME off by default." ;;
    xvd*) need="XEN_BLKDEV_FRONTEND" ;;
    mmcblk*) need="MMC" ;;
    *)
      warn "unrecognised root disk type /dev/$disk; cannot verify driver support."
      confirm "Install anyway (you have console/rollback)?"
      return 0 ;;
  esac
  case "$fstype" in
    ext2|ext3|ext4) need="$need EXT4_FS" ;;
    xfs)   need="$need XFS_FS" ;;
    btrfs) need="$need BTRFS_FS" ;;
    f2fs)  need="$need F2FS_FS" ;;
  esac
  cfg="$(dpkg-deb --fsys-tarfile "$deb" 2>/dev/null \
        | tar -xO --wildcards './boot/config-*' 2>/dev/null || true)"
  if [ -z "$cfg" ]; then
    warn "no /boot/config-* inside deb; cannot verify root disk driver ($need)."
    confirm "Install anyway (you have console/rollback)?"
    return 0
  fi
  for o in $need; do
    # must be built-in (=y): root disk is needed before modules load,
    # unless initramfs carries it -- do not rely on that.
    printf '%s\n' "$cfg" | grep -qx "CONFIG_${o}=y" || missing="$missing CONFIG_${o}"
  done
  if [ -n "$missing" ]; then
    die "kernel in $deb lacks built-in root disk support:$missing (root=/dev/$disk driver=${drv:-?}). Refusing to install; rebuild with those =y (config-nep2 now ships SCSI_VIRTIO+BLK_DEV_SD) or pick another deb."
  fi
  log "root disk driver check OK (built-in:$need)"
}

cmd_install() {
  need_root install
  local src=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --reboot) REBOOT=1; shift;;
      --yes) ASSUME_YES=1; shift;;
      *) src="$1"; shift;;
    esac
  done
  [ "$(uname -m)" = x86_64 ] || die "amd64 only (got $(uname -m))"
  command -v dpkg >/dev/null || die "dpkg not found; Debian/Ubuntu only"
  if ! ls /sys/bus/virtio/devices/ >/dev/null 2>&1 || [ -z "$(ls /sys/bus/virtio/devices/ 2>/dev/null)" ]; then
    warn "no virtio devices detected. This kernel drops physical NIC/storage drivers; on bare metal you may lose network/disk."
    confirm "Continue anyway?"
  fi
  local deb; deb="$(find_deb "$src")"
  local pkg ver
  pkg="$(dpkg-deb -f "$deb" Package)"; ver="$(dpkg-deb -f "$deb" Version)"
  check_root_disk "$deb"
  log "installing $pkg $ver from $deb"
  log "current kernel: $(uname -r) (kept in grub menu for rollback)"
  confirm "Install $pkg and make it the grub default?"
  mkdir -p "$STATE_DIR"
  [ -f /etc/default/grub ] && cp -a /etc/default/grub "$STATE_DIR/grub.bak.$(date +%Y%m%d%H%M%S)"
  dpkg -i "$deb"
  # default to newest entry, keep old kernels selectable; auto-reboot on panic
  if [ -f /etc/default/grub ]; then
    sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=0/' /etc/default/grub
    grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=.*panic=' /etc/default/grub \
      || sed -i 's/^\(GRUB_CMDLINE_LINUX_DEFAULT="[^"]*\)"/\1 panic=10"/' /etc/default/grub
  fi
  command -v update-grub >/dev/null && update-grub
  log "installed. Old kernels remain in the grub menu (rollback: pick the old entry at boot)."
  log "after reboot run: $0 brutal   # speedtest + apply Brutal params"
  if [ "$REBOOT" = 1 ]; then
    confirm "Reboot now?"
    reboot
  else
    log "reboot when ready: sudo reboot"
  fi
}

# ---------- speedtest ----------
# Cloudflare speed endpoints; prints Mbps (integer)
UA="Mozilla/5.0 (X11; Linux x86_64) nep-kernel-install"
speed_down() { # bytes -> Mbps; Cloudflare first, parallel OVH fallback
  local bps
  if bps="$(curl -fsS -A "$UA" -o /dev/null -w '%{speed_download}' --max-time 25 \
        "https://speed.cloudflare.com/__down?bytes=$1" 2>/dev/null)" && [ "${bps%.*}" -gt 0 ]; then
    awk -v b="$bps" 'BEGIN{printf "%d", b*8/1000000}'; return
  fi
  # single far-away flows under-measure; sum 4 parallel range flows
  local seg=$(( $1 / 4 )) tmp; tmp="$(mktemp -d)"
  local i start
  for i in 0 1 2 3; do
    start=$(( i * seg ))
    curl -fsS -A "$UA" -o /dev/null -w '%{speed_download}' --max-time 25 \
      -r "${start}-$(( start + seg - 1 ))" \
      "https://proof.ovh.net/files/1Gb.dat" > "$tmp/$i" 2>/dev/null || true &
  done
  wait
  bps="$(awk '{s+=$1} END{print s+0}' "$tmp"/*)"
  rm -rf "$tmp"
  if [ "${bps%.*}" -le 0 ]; then
    bps="$(curl -fsS -A "$UA" -o /dev/null -w '%{speed_download}' --max-time 25 \
      -r "0-24999999" "https://proof.ovh.net/files/1Gb.dat" 2>/dev/null)" || return 1
  fi
  [ "${bps%.*}" -gt 0 ] || return 1
  awk -v b="$bps" 'BEGIN{printf "%d", b*8/1000000}'
}
speed_up() { # bytes -> Mbps
  local bps try
  for try in 1 2 3; do
    if bps="$(head -c "$1" /dev/zero | curl -fsS -A "$UA" -o /dev/null -w '%{speed_upload}' --max-time 25 \
          -H 'Content-Type: application/octet-stream' --data-binary @- \
          "https://speed.cloudflare.com/__up" 2>/dev/null)" && [ "${bps%.*}" -gt 0 ]; then
      awk -v b="$bps" 'BEGIN{printf "%d", b*8/1000000}'; return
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
  tc class show dev "$(ip route show default 2>/dev/null | awk '{print $5; exit}')" 2>/dev/null \
    | grep -oE 'rate [0-9]+[KMG]?bit' | head -1 \
    | awk '{v=$2; sub(/bit/,"",v); u=substr(v,length(v),1);
            if(u=="K"){sub(/K/,"",v); v/=1000} else if(u=="G"){sub(/G/,"",v); v*=1000}
            else sub(/M/,"",v); printf "%d", v}'
}

cmd_brutal() {
  need_root brutal
  while [ $# -gt 0 ]; do
    case "$1" in
      --rounds) ROUNDS="$2"; shift 2;;
      --apply-sing-box) SING_BOX_CONFIG="$2"; shift 2;;
      --down-mbps) DOWN_OVERRIDE="$2"; shift 2;;
      --up-mbps) UP_OVERRIDE="$2"; shift 2;;
      --yes) ASSUME_YES=1; shift;;
      *) die "unknown arg: $1";;
    esac
  done
  local avail; avail="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"
  case " $avail " in
    *" brutal "*) ;;
    *) die "brutal not available (have: $avail). Boot the nep2 kernel first: $0 install <deb> && reboot";;
  esac
  command -v curl >/dev/null || die "curl required"
  log "kernel $(uname -r), congestion available: $avail"
  log "speedtest: $ROUNDS rounds (Cloudflare), safety factor $SAFETY"

  local downs="" ups="" i d u
  for i in $(seq 1 "$ROUNDS"); do
    if [ -n "$DOWN_OVERRIDE" ]; then d="$DOWN_OVERRIDE";
    else d="$(speed_down 50000000)" || d=""; fi
    if [ -n "$UP_OVERRIDE" ]; then u="$UP_OVERRIDE";
    else u="$(speed_up 50000000)" || u=""; fi
    log "round $i: down ${d:-fail} Mbps, up ${u:-fail} Mbps"
    [ -n "$d" ] && [ "$d" -gt 0 ] && downs="$downs$d
"
    [ -n "$u" ] && [ "$u" -gt 0 ] && ups="$ups$u
"
  done
  [ -n "$downs" ] || [ -n "$ups" ] || die "all speedtest rounds failed (retry later or pass --up-mbps/--down-mbps)"
  # Download: 50MB rounds, take MAX. CF __down at 100MB badly under-measures
  # on some links (Ciallo: 59-134 Mbps at 100MB vs ~780 at 50MB), and a
  # median of throttled rounds would strangle brutal down_mbps. The fastest
  # round is closest to the real link; SAFETY below still leaves headroom.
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

  # brutal up_mbps = server send rate (upload), down_mbps = server receive.
  # brutal_up = min(tc cap, measured) * 0.95. Neither alone is safe:
  # cap alone over-sends when the cap sits above the real uplink
  # (gouyun: cap 1052 vs measured ~688 -> 999 generated, oversend);
  # measured median alone under-shoots (Ciallo: median 271 -> 253, ~30%
  # slow vs cap 360). So measured = MAX round (like download), and the
  # cap only ever lowers it. Without a cap: measured max * SAFETY.
  local brutal_up brutal_down up_max
  up_max="$(printf '%s' "$ups" | maxv)"
  [ -n "$up_max" ] && [ "$up_max" -gt 0 ] || up_max="$up_med"
  if [ -n "$UP_OVERRIDE" ]; then
    brutal_up="$(awk -v m="$up_max" -v s="$SAFETY" \
      'BEGIN{v=int(m*s); if(v<1)v=1; print v}')"
  elif [ -n "$cap" ] && [ "$cap" -gt 0 ]; then
    brutal_up="$(awk -v c="$cap" -v m="$up_max" \
      'BEGIN{v=(c<m?c:m)*0.95; v=int(v); if(v<1)v=1; print v}')"
  else
    brutal_up="$(awk -v m="$up_max" -v s="$SAFETY" \
      'BEGIN{v=int(m*s); if(v<1)v=1; print v}')"
  fi
  brutal_down="$(awk -v m="$down_max" -v s="$SAFETY" \
    'BEGIN{v=int(m*s); if(v<1)v=1; print v}')"
  log "measured: down max ${down_max} / up max ${up_max} (median ${up_med}) Mbps, tc cap ${cap:-none}"
  log "brutal params:   up_mbps=$brutal_up down_mbps=$brutal_down (per-connection, mux only)"

  mkdir -p "$STATE_DIR"
  cat > "$BRUTAL_ENV" <<EOF
# generated by nep-kernel install.sh $(date -Is)
# measured down_max=${down_max}Mbps up_max=${up_max}Mbps up_median=${up_med}Mbps safety=$SAFETY tc_cap=${cap:-none} brutal_up=min(cap,up_max)*0.95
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
  local cfg="$1" up="$2" down="$3"
  [ -f "$cfg" ] || die "sing-box config not found: $cfg"
  command -v python3 >/dev/null || die "python3 required for --apply-sing-box"
  cp -a "$cfg" "$cfg.bak.$(date +%Y%m%d%H%M%S)"
  UP="$up" DOWN="$down" python3 - "$cfg" <<'PY'
import json, os, sys
p = sys.argv[1]
cfg = json.load(open(p))
up, down = int(os.environ["UP"]), int(os.environ["DOWN"])
n = 0
for ib in cfg.get("inbounds", []):
    mux = ib.setdefault("multiplex", {})
    mux["enabled"] = True
    mux["brutal"] = {"enabled": True, "up_mbps": up, "down_mbps": down}
    n += 1
if not n:
    sys.exit("no inbounds in config")
json.dump(cfg, open(p, "w"), indent=2, ensure_ascii=False)
print(f"patched {n} inbound(s)")
PY
  log "patched $cfg (backup kept). Restart sing-box to apply: systemctl restart sing-box"
}

verify_brutal_socket() { # up_mbps: prove per-socket brutal + params work
  command -v python3 >/dev/null || { warn "python3 missing, skip socket verify"; return 0; }
  UP="$1" python3 - <<'PY' || warn "brutal socket verify failed"
import os, socket, struct
TCP_CONGESTION, TCP_BRUTAL_PARAMS, TCP_BRUTAL_VERSION = 13, 23301, 23302
rate = int(os.environ["UP"]) * 1000000 // 8  # bytes/s
s = socket.create_connection(("1.1.1.1", 443), timeout=10)
s.setsockopt(socket.IPPROTO_TCP, TCP_CONGESTION, b"brutal")
s.setsockopt(socket.IPPROTO_TCP, TCP_BRUTAL_PARAMS, struct.pack("<QI", rate, 15))
raw = s.getsockopt(socket.IPPROTO_TCP, TCP_BRUTAL_VERSION, 16)
ver = "".join(chr(c) for c in raw if 32 <= c < 127).strip() or "unknown"
print(f"[nep-kernel] brutal socket OK, version {ver}, rate {rate} B/s")
s.close()
PY
}

cmd_status() {
  echo "kernel:      $(uname -r)"
  echo "available:   $(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"
  echo "default:     $(cat /proc/sys/net/ipv4/tcp_congestion_control) / $(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo n/a)"
  [ -f "$BRUTAL_ENV" ] && { echo "brutal env:"; cat "$BRUTAL_ENV"; } || echo "brutal env:  not generated yet ($0 brutal)"
  ls /boot/vmlinuz-* 2>/dev/null | sed 's/^/boot image:  /'
}

case "${1:-install}" in
  install) shift || true; cmd_install "$@";;
  brutal)  shift; cmd_brutal "$@";;
  status)  cmd_status;;
  -h|--help|help) sed -n '2,19p' "$0";;
  *.deb|http://*|https://*) cmd_install "$@";;
  *) die "unknown command: $1 (install|brutal|status)";;
esac
