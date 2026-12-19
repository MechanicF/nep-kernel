#!/bin/bash
# nep-kernel one-click entry: download install.sh, install it as the
# `nep-kernel` command, then open the interactive menu (or pass args through).
#
#   curl -q -fsSL "https://raw.githubusercontent.com/MechanicF/nep-kernel/main/get.sh" | sudo bash
#   sudo nep-kernel            # menu, afterwards
#   sudo nep-kernel status     # any install.sh subcommand works
#
# Args are passed through to install.sh, e.g.:
#   curl -q -fsSL https://raw.githubusercontent.com/MechanicF/nep-kernel/main/get.sh | sudo bash -s -- status
#
# Env: NEP_KERNEL_REF=main   git ref to fetch install.sh from
#      NEP_KERNEL_BIN=/usr/local/sbin/nep-kernel   install destination
# Inspect before running, as with any curl|bash: this downloads code from
# GitHub over https and runs it as root. Pin NEP_KERNEL_REF to a commit SHA
# if you want an immutable version.
set -euo pipefail

REF="${NEP_KERNEL_REF:-main}"
BIN="${NEP_KERNEL_BIN:-/usr/local/sbin/nep-kernel}"
URL="https://raw.githubusercontent.com/MechanicF/nep-kernel/${REF}/install.sh"

[ "$(id -u)" = 0 ] || { echo "[nep-kernel] ERROR: run as root: curl -fsSL <get.sh URL> | sudo bash" >&2; exit 1; }
command -v curl >/dev/null || { echo "[nep-kernel] ERROR: curl not found" >&2; exit 1; }

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
echo "[nep-kernel] downloading $URL" >&2
curl -q -fsSL --connect-timeout 15 --max-time 300 --retry 3 --retry-all-errors -o "$tmp" "$URL"
# Refuse to install anything that is not recognizably our script and does
# not parse: a truncated/HTML error page must never become a root command.
head -1 "$tmp" | grep -qx '#!/bin/bash' \
  || { echo "[nep-kernel] ERROR: downloaded file is not install.sh (bad first line)" >&2; exit 1; }
grep -q 'nep-kernel installer' "$tmp" \
  || { echo "[nep-kernel] ERROR: downloaded file is not install.sh (marker missing)" >&2; exit 1; }
bash -n "$tmp" || { echo "[nep-kernel] ERROR: downloaded install.sh fails bash -n" >&2; exit 1; }

mkdir -p "$(dirname "$BIN")"
install -m 0755 "$tmp" "$BIN"
echo "[nep-kernel] installed $BIN (run 'sudo nep-kernel' for the menu)" >&2

if [ $# -gt 0 ]; then
  exec "$BIN" "$@"
elif [ -t 0 ]; then
  exec "$BIN" menu
else
  # Piped/non-interactive with no args: show status, never auto-install.
  exec "$BIN" status
fi
