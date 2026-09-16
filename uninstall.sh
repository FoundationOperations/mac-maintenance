#!/bin/bash
# Thin wrapper around the manifest-bounded uninstall command.
set -u

SOURCE_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PREFIX=${MAC_MAINTENANCE_INSTALL_PREFIX:-/usr/local}
LAUNCH_AGENTS=${MAC_MAINTENANCE_LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}
MODE=--preview

while [ $# -gt 0 ]; do
  case $1 in
    --prefix)
      [ $# -ge 2 ] || { printf '%s\n' 'uninstall.sh: --prefix requires a path' >&2; exit 64; }
      PREFIX=$2
      shift 2
      ;;
    --launch-agents)
      [ $# -ge 2 ] || { printf '%s\n' 'uninstall.sh: --launch-agents requires a path' >&2; exit 64; }
      LAUNCH_AGENTS=$2
      shift 2
      ;;
    --preview|--confirm) MODE=$1; shift ;;
    *) printf 'uninstall.sh: unknown argument: %s\n' "$1" >&2; exit 64 ;;
  esac
done

if [ -x "$SOURCE_ROOT/bin/mac-maintenance" ]; then
  CLI="$SOURCE_ROOT/bin/mac-maintenance"
elif [ -x "$PREFIX/bin/mac-maintenance" ]; then
  CLI="$PREFIX/bin/mac-maintenance"
else
  printf '%s\n' 'uninstall.sh: mac-maintenance CLI not found' >&2
  exit 64
fi

MAC_MAINTENANCE_INSTALL_PREFIX=$PREFIX \
MAC_MAINTENANCE_LAUNCH_AGENTS_DIR=$LAUNCH_AGENTS \
exec "$CLI" uninstall "$MODE"
