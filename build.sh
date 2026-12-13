#!/bin/bash
# Build nep1c specialized kernel deb from Debian linux-source-6.12
set -euo pipefail
cd "$(dirname "$0")"

SRC_TARBALL="${SRC_TARBALL:-/usr/src/linux-source-6.12.tar.xz}"
WORK="${WORK:-$PWD/build-work}"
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
cp ../../config-nep1c .config
make olddefconfig
make -j"$(nproc)" bindeb-pkg LOCALVERSION=-nep1c KDEB_PKGVERSION="$(make kernelversion)-nep1c-1"

ls -lh ../*.deb
echo "Done. Install: sudo dpkg -i ../linux-image-*-nep1c_*.deb"
