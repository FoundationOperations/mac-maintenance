#!/bin/bash
# risk: preview-only
set -u
LAYER_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$LAYER_DIR/../common.sh"

LAYER_NAME=app-store
[ "${1:-}" = preview ] || mm_die_usage 'App Store updates require privileges. Use the App Store to update.'
STARTED_AT=$(mm_now)
TARGETS=$(mm_targets_for_layer "$LAYER_NAME" "${MAC_MAINTENANCE_CONFIG:-}") || exit $?
mm_items_init

# mas 7 reports lookup failures on stderr even when its exit status is zero.
# Combine streams so a warning can never be mistaken for an empty success.
store_versions() {
  local id=$1 listing installed updates available
  listing=$(mas list --json "$id" 2>&1) || return 1
  installed=$(jq -esr --arg id "$id" '
    select(length == 1) | .[0] | select((.adamID | tostring) == $id) |
    .version | select(type == "string" and length > 0 and (test("[[:cntrl:]]") | not))
  ' <<< "$listing" 2>/dev/null) || return 1
  updates=$(mas outdated --json --inaccurate --verbose "$id" 2>&1) || return 1
  if [ -z "$updates" ]; then
    printf '%s\t%s\tcurrent\n' "$installed" "$installed"
    return
  fi
  available=$(jq -esr --arg id "$id" --arg installed "$installed" '
    select(length == 1) | .[0] |
    select((.adamID | tostring) == $id and .version == $installed) |
    .newVersion | select(type == "string" and length > 0 and . != $installed and
      (test("[[:cntrl:]]") | not))
  ' <<< "$updates" 2>/dev/null) || return 1
  printf '%s\t%s\toutdated\n' "$installed" "$available"
}

MAS_READY=0
if [ -n "$TARGETS" ] && command -v mas >/dev/null 2>&1 && MAS_VERSION=$(mas version 2>/dev/null); then
  case $MAS_VERSION in 7.*) MAS_READY=1 ;; esac
fi
for APP_ID in $TARGETS; do
  if [ "$MAS_READY" = 1 ] && ROW=$(store_versions "$APP_ID"); then
    IFS=$'\t' read -r INSTALLED AVAILABLE STATUS <<< "$ROW"
    mm_item_add "$APP_ID" "$INSTALLED" "$AVAILABLE" "$STATUS" || exit 1
  else
    mm_item_add "$APP_ID" unavailable unavailable unavailable || exit 1
  fi
done
mm_emit_result "$LAYER_NAME" preview preview-only "$STARTED_AT" ok
