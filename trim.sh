#!/bin/bash
# Trim Debian cloud config for 1-2C proxy VM -> config-nep2 baseline.
#
# Usage: trim.sh [kernel-source-dir] [baseline-config]
#   kernel-source-dir  default: $SRC_DIR or ./build-work/linux-source-6.12
#   baseline-config    default: $BASE_CONFIG or <src>/../config-baseline
#                      (Debian cloud config, e.g. /boot/config-*-cloud-amd64)
#
# Aligned with config-nep2 (2026-12-13): LOCALVERSION=-nep2, HTB=m kept
# (tcpfit rate limiting needs it), SCSI trio =y (virtio-scsi root disks),
# PERF_EVENTS=y as in config-nep2, MK8 CPU tuning, AUTOFS_FS=m,
# INET_UDP_DIAG=m. BBRv3/Brutal come from patches/ (see build.sh);
# TCP_CONG_BRUTAL below only sticks if patches/tcp-brutal was integrated.
set -euo pipefail
cd "$(dirname "$0")"

SRC_DIR="${1:-${SRC_DIR:-$PWD/build-work/linux-source-6.12}}"
BASE_CONFIG="${2:-${BASE_CONFIG:-$SRC_DIR/../config-baseline}}"
LOG="${TRIM_LOG:-$SRC_DIR/../trim-olddefconfig.log}"

[ -d "$SRC_DIR" ] || { echo "kernel source dir not found: $SRC_DIR" >&2; exit 1; }
[ -f "$BASE_CONFIG" ] || { echo "baseline config not found: $BASE_CONFIG" >&2; exit 1; }

cd "$SRC_DIR"
cp "$BASE_CONFIG" .config
S="./scripts/config --file .config"

# --- CPU / core ---
$S --set-val NR_CPUS 8
$S --disable NUMA --disable X86_64_ACPI_NUMA --disable ACPI_NUMA
$S --disable DEBUG_INFO --disable DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT --disable DEBUG_INFO_BTF --disable DEBUG_INFO_BTF_MODULES
$S --disable FTRACE --disable FUNCTION_TRACER --disable KPROBES --disable KPROBE_EVENTS --disable UPROBES
# PERF_EVENTS stays =y, matching config-nep2; PROFILING/OPROFILE off
$S --enable PERF_EVENTS --disable PROFILING --disable OPROFILE
$S --disable KALLSYMS_ALL
$S --disable TRANSPARENT_HUGEPAGE
$S --disable HZ_250 --enable HZ_1000 --set-val HZ 1000
# CPU tuning as in config-nep2: MK8, not GENERIC_CPU / MNATIVE_INTEL
$S --disable GENERIC_CPU --enable MK8
# keep PREEMPT_DYNAMIC as-is

# --- drivers: virtio-only VM, BIOS, no physical hw ---
for o in USB_SUPPORT USB SOUND SND MEDIA_SUPPORT \
  DRM_NOUVEAU DRM_AMDGPU DRM_I915 DRM_RADEON DRM_VIRTIO_GPU \
  WLAN CFG80211 MAC80211 BT NFC CAN W1 POWER_SUPPLY HWMON_THERMAL \
  INPUT_JOYSTICK INPUT_TABLET INPUT_TOUCHSCREEN \
  SERIO_RAW GAMEPORT FIREWIRE STAGING COMEDI IIO GPS PPS PTP_1588_CLOCK \
  INFINIBAND RAID_ATTRS DM_MIRROR TARGET_CORE MMC MEMSTICK \
  NET_VENDOR_BROADCOM NET_VENDOR_MELLANOX \
  ETHERNET_VENDOR_NETRONOME WLAN_VENDOR_INTEL WLAN_VENDOR_ATH \
  X86_PLATFORM_DRIVERS_DELL X86_PLATFORM_DRIVERS_HP X86_PLATFORM_DRIVERS_LENOVO \
  INTEL_IDLE INTEL_RAPL_CORE X86_INTEL_LPSS AMD_PMC \
  EFI_RUNTIME_MAP EFI_VARS_PSTORE PSTORE \
  VIRTIO_FS FUSE_FS 9P_FS CEPH_FS NFS_FS NFSD CIFS_FS SMB_SERVER \
  F2FS_FS JFS_FS REISERFS_FS OCFS2_FS GFS2_FS \
  ISO9660_FS UDF_FS SQUASHFS HFS_FS HFSPLUS_FS NTFS3_FS EXFAT_FS \
  MSDOS_FS \
  VSOCKETS VMWARE_VMCI BLK_DEV_SR CHR_DEV_SG CDROM \
  FB_RADEON FB_NVIDIA FB_INTEL FB_UVESA \
  I2C_ALGOBIT SPI GPIO_PLATFORMS PINCTRL \
  CRYPTO_TEST BLK_DEV_LOOP; do $S --disable $o; done
# loop/fuse/autofs as modules, matching config-nep2 (=m)
# VFAT_FS=m is required: UEFI machines mount /boot/efi (vfat); without it
# systemd drops to emergency mode (M machine incident 2026-12-19).
$S --module VFAT_FS
# Insurance modules (2026-12-19 review): VNC keyboard, e1000/8139 NICs,
# SATA/NVMe disks, xfs/btrfs/dm roots, tunnels. Unused = never loaded.
$S --enable INPUT_KEYBOARD --enable KEYBOARD_ATKBD --enable INPUT_MOUSE --module MOUSE_PS2
$S --enable NET_VENDOR_INTEL --module E1000 --module E1000E
$S --enable NET_VENDOR_REALTEK --module 8139TOO --module 8139CP
$S --module ATA --module SATA_AHCI --module ATA_PIIX --module BLK_DEV_NVME
# MD is a bool menu switch: =m is invalid and olddefconfig drops it,
# taking BLK_DEV_DM/DM_CRYPT with it (Actions run #3 failure 2026-12-19).
$S --module XFS_FS --module BTRFS_FS --enable MD --module BLK_DEV_DM --module DM_CRYPT
$S --module IPV6_SIT --module NET_IPIP --module NET_IPGRE
$S --module BLK_DEV_LOOP
$S --module FUSE_FS
$S --module AUTOFS_FS

# --- net protocols exotic ---
# NOTE: NET_SCH_HTB is NOT disabled: tcpfit rate limiting needs HTB=m
# (config-nep2). Disabling it here broke shaping when trim was re-run.
for o in DCCP SCTP RDS TIPC AX25 IPX DECNET LLC2 PHONET IEEE802154 6LOWPAN \
  NET_9P ATM L2TP PPPOE PPPOL2TP SLIP CSLIP NETCONSOLE OPENVSWITCH \
  NET_SCH_CBQ NET_SCH_SFQ NET_SCH_TBF NET_SCH_INGRESS \
  IP_VS NETFILTER_XT_TARGET_CLUSTERIP; do $S --disable $o; done
$S --module NET_SCH_HTB

# --- proxy core builtin ---
$S --enable TCP_CONG_BBR --enable TCP_CONG_BRUTAL --enable NET_SCH_FQ --enable TUN --module WIREGUARD
$S --module INET_UDP_DIAG
$S --enable VIRTIO --enable VIRTIO_PCI --enable VIRTIO_BLK --enable VIRTIO_NET --enable VIRTIO_BALLOON
# virtio-scsi root disks (e.g. /dev/sda1) need these built-in, not cut
$S --enable SCSI --enable BLK_DEV_SD --enable SCSI_VIRTIO
$S --enable EXT4_FS --enable OVERLAY_FS
$S --enable NF_CONNTRACK --enable NF_TABLES --enable NFT_COMPAT
$S --enable IP_NF_IPTABLES --enable IP6_NF_IPTABLES
$S --module ZRAM --enable ZSMALLOC
$S --enable CRYPTO_AES_NI_INTEL --enable CRYPTO_SHA256_SSSE3 --enable CRYPTO_SHA512_SSSE3 --enable CRYPTO_GHASH_CLMUL_NI_INTEL
$S --set-str LOCALVERSION "-nep2"
$S --disable LOCALVERSION_AUTO

make olddefconfig >"$LOG" 2>&1
echo "=== after trim (log: $LOG) ==="
grep -c '=y' .config; grep -c '=m' .config
grep -E '^(CONFIG_NR_CPUS|CONFIG_HZ=|CONFIG_NUMA|CONFIG_DEBUG_INFO=|CONFIG_FTRACE=|CONFIG_PERF_EVENTS|CONFIG_TCP_CONG_BBR|CONFIG_TCP_CONG_BRUTAL|CONFIG_NET_SCH_FQ|CONFIG_NET_SCH_HTB|CONFIG_VIRTIO_NET|CONFIG_VIRTIO_BLK|CONFIG_EXT4_FS|CONFIG_TUN=|CONFIG_LOCALVERSION=)' .config
grep -E '^CONFIG_(SCSI|BLK_DEV_SD|SCSI_VIRTIO)=' .config
grep -E '^CONFIG_(ATA|USB_SUPPORT|SOUND|DRM_NOUVEAU|BTRFS_FS)=' .config || echo "ata/usb/sound/nouveau/btrfs: off"
grep -qx 'CONFIG_TCP_CONG_BRUTAL=y' .config || \
  echo "WARNING: CONFIG_TCP_CONG_BRUTAL=y not in .config — integrate patches/tcp-brutal first (build.sh does this)" >&2
