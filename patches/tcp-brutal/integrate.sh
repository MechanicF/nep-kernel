#!/bin/bash
# Integrate TCP Brutal (apernet/tcp-brutal v2.0.2) into a kernel source tree.
# Usage: integrate.sh <kernel-source-dir>
# Idempotent: safe to re-run. Requires BBRv3 patches already applied
# (BRUTAL_HAVE_TSO_SEGS needs the tso_segs CC API from bbr3/0010).
set -euo pipefail

SRC="${1:?usage: integrate.sh <kernel-source-dir>}"
HERE="$(cd "$(dirname "$0")" && pwd)"
FILES="brutal_cc.c brutal_sockopt.c brutal_rules.c brutal.h"

missing=""
for f in $FILES; do
  [ -f "$HERE/$f" ] || missing="$missing $f"
done
if [ -n "$missing" ]; then
  echo "ERROR: TCP Brutal v2.0.2 source files missing in $HERE:$missing" >&2
  echo "Fetch them from https://github.com/apernet/tcp-brutal/releases/tag/v2.0.2" >&2
  echo "and place brutal_cc.c brutal_sockopt.c brutal_rules.c brutal.h (+ LICENSE) there." >&2
  exit 1
fi

[ -d "$SRC/net/ipv4" ] || { echo "ERROR: $SRC does not look like a kernel source tree" >&2; exit 1; }

# 1) copy sources into net/ipv4/
for f in $FILES; do
  cp "$HERE/$f" "$SRC/net/ipv4/$f"
done

# 2) Kconfig entry (bool: built-in only, config-nep2 has =y)
if ! grep -q '^config TCP_CONG_BRUTAL' "$SRC/net/ipv4/Kconfig"; then
  cat >> "$SRC/net/ipv4/Kconfig" <<'EOF'

config TCP_CONG_BRUTAL
	bool "TCP Brutal congestion control"
	depends on TCP_CONG_ADVANCED
	help
	  TCP Brutal (apernet/tcp-brutal v2.0.2), per-socket rate-based
	  congestion control. Enable per socket via TCP_CONGESTION=brutal
	  plus TCP_BRUTAL_PARAMS; do not use as the system default.
EOF
  echo "integrate.sh: added CONFIG_TCP_CONG_BRUTAL to net/ipv4/Kconfig"
fi

# 3) Makefile composite object + tso_segs define
if ! grep -q 'tcp_brutal\.o' "$SRC/net/ipv4/Makefile"; then
  cat >> "$SRC/net/ipv4/Makefile" <<'EOF'

# TCP Brutal (apernet/tcp-brutal v2.0.2), integrated by nep-kernel
obj-$(CONFIG_TCP_CONG_BRUTAL) += tcp_brutal.o
tcp_brutal-y := brutal_cc.o brutal_sockopt.o brutal_rules.o
CFLAGS_brutal_cc.o += -DBRUTAL_HAVE_TSO_SEGS
CFLAGS_brutal_sockopt.o += -DBRUTAL_HAVE_TSO_SEGS
CFLAGS_brutal_rules.o += -DBRUTAL_HAVE_TSO_SEGS
EOF
  echo "integrate.sh: added tcp_brutal.o to net/ipv4/Makefile"
fi

echo "integrate.sh: TCP Brutal v2.0.2 integrated into $SRC"
