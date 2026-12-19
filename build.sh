#!/bin/bash
# Build nep2 specialized kernel deb from Debian linux-source-6.12.
#
# v2 = config-nep2 + BBRv3 patches (patches/bbr3/, XanMod) +
#      TCP Brutal v2.0.2 built-in (patches/tcp-brutal/).
# Fails loudly if BBR/Brutal do not survive olddefconfig, so a vanilla
# (v1-like) kernel can never be produced silently.
#
# Env overrides:
#   SRC_TARBALL   linux-source tarball (default /usr/src/linux-source-6.12.tar.xz)
#   WORK          build directory       (default ./build-work)
#   LOCALVERSION  kernel localversion   (default -nep3)
#   KCFLAGS       extra C flags         (default "-O3 -mtune=znver3")
#   JOBS          parallel jobs         (default nproc)
set -euo pipefail
cd "$(dirname "$0")"
REPO="$PWD"

SRC_TARBALL="${SRC_TARBALL:-/usr/src/linux-source-6.12.tar.xz}"
WORK="${WORK:-$REPO/build-work}"
LOCALVERSION="${LOCALVERSION:--nep3}"
KCFLAGS="${KCFLAGS:--O3 -mtune=znver3}"
JOBS="${JOBS:-$(nproc)}"
export KCFLAGS

mkdir -p "$WORK"
cd "$WORK"

if [ ! -d linux-source-6.12 ]; then
  if [ -f "$SRC_TARBALL" ]; then
    tar -xf "$SRC_TARBALL"
  else
    echo "linux-source tarball not found: $SRC_TARBALL" >&2
    echo "Install: sudo apt install linux-source-6.12" >&2
    exit 1
  fi
fi

cd linux-source-6.12

# --- patches (once per source tree; delete $WORK to redo from scratch) ---
if [ ! -f .nep-patched ]; then
  echo "Applying BBRv3 patches (patches/bbr3/)..."
  for p in "$REPO"/patches/bbr3/*.patch; do
    echo "  $(basename "$p")"
    patch -p1 --forward --batch --fuzz=0 < "$p"
  done
  if find . -name '*.rej' -print -quit | grep -q .; then
    echo "ERROR: patch rejects present:" >&2
    find . -name '*.rej' >&2
    exit 1
  fi
  echo "Integrating TCP Brutal (patches/tcp-brutal/)..."
  bash "$REPO/patches/tcp-brutal/integrate.sh" "$PWD"
  touch .nep-patched
else
  echo "Source tree already patched (.nep-patched); rm -rf \"$WORK\" to redo."
fi

# --- config ---
cp "$REPO/config-nep2" .config
# config-nep2 already carries CONFIG_LOCALVERSION="-nep2"; set it here as the
# single source of truth and do NOT also pass LOCALVERSION= to make, or the
# release becomes e.g. 6.12.121-nep2-nep2.
./scripts/config --file .config --set-str LOCALVERSION "$LOCALVERSION"
make olddefconfig

# --- assertions: v2 features must survive olddefconfig ---
fail=0
for want in CONFIG_TCP_CONG_BRUTAL=y CONFIG_TCP_CONG_BBR=y CONFIG_VFAT_FS=m CONFIG_KEYBOARD_ATKBD=y CONFIG_E1000=m CONFIG_E1000E=m CONFIG_8139TOO=m CONFIG_8139CP=m CONFIG_SATA_AHCI=m CONFIG_ATA_PIIX=m CONFIG_MOUSE_PS2=m CONFIG_BTRFS_FS=m CONFIG_BLK_DEV_NVME=m CONFIG_XFS_FS=m CONFIG_MD=y CONFIG_BLK_DEV_DM=m CONFIG_DM_CRYPT=m CONFIG_SCSI_VIRTIO=y CONFIG_BLK_DEV_SD=y CONFIG_VIRTIO_BLK=y CONFIG_VIRTIO_NET=y CONFIG_EXT4_FS=y CONFIG_TUN=y CONFIG_NET_SCH_FQ=y CONFIG_NF_TABLES=y CONFIG_OVERLAY_FS=y 'CONFIG_DEFAULT_TCP_CONG="bbr"'; do
  if ! grep -qx "$want" .config; then
    echo "ERROR: $want missing after olddefconfig (got: $(grep -E "^#? ?${want%%=*}[= ]" .config || echo 'not present'))" >&2
    fail=1
  fi
done
if [ "$fail" -ne 0 ]; then
  echo "Refusing to build: BBRv3/Brutal patches not effective. Check patches/ and config-nep2." >&2
  exit 1
fi
echo "Config OK: $(grep -E '^CONFIG_TCP_CONG_(BBR|BRUTAL)=' .config | tr '\n' ' ')LOCALVERSION=$LOCALVERSION KCFLAGS=$KCFLAGS"

# --- build deb ---
unset LOCALVERSION
rm -f ../*.deb ../SHA256SUMS
make -j"$JOBS" bindeb-pkg KDEB_PKGVERSION="${KDEB_PKGVERSION:-$(make -s kernelversion)-1}"

cd ..
# Keep only the image deb: bindeb-pkg also emits headers/libc-dev, and a
# stray `dpkg -i *.deb` would overwrite the distro linux-libc-dev.
rm -f ./linux-headers-*.deb ./linux-libc-dev_*.deb
ls -lh ./*.deb
sha256sum ./*.deb | tee SHA256SUMS
echo "Done."
