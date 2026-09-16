#!/bin/bash
# risk: explicit-confirmation
set -u

LAYER_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$LAYER_DIR/../common.sh"

LAYER_NAME=npm-globals
LAYER_RISK=explicit-confirmation
MODE=${1:-}
CONFIG_FILE=${MAC_MAINTENANCE_CONFIG:-}
mm_require_layer_mode "$MODE"
STARTED_AT=$(mm_now)
TARGETS=$(mm_targets_for_layer "$LAYER_NAME" "$CONFIG_FILE") || exit $?
mm_items_init
RESULT_STATUS=ok

npm_versions() {
  local package_name=$1
  local installed=not-installed
  local available=unavailable
  local listing=''
  local metadata=''
  local parsed=''
  local command_failed=0
  if command -v npm >/dev/null 2>&1; then
    if listing=$(npm list -g --depth=0 --json "$package_name" 2>/dev/null); then
      if printf '%s\n' "$listing" | jq -e . >/dev/null 2>&1; then
        parsed=$(printf '%s\n' "$listing" | jq -r --arg name "$package_name" '.dependencies[$name].version // "not-installed"' 2>/dev/null) || command_failed=1
        case $parsed in
          ''|*[!A-Za-z0-9._+-]*) command_failed=1 ;;
          *) installed=$parsed ;;
        esac
      else
        command_failed=1
      fi
    else
      command_failed=1
    fi
    if metadata=$(npm view "$package_name" version --json 2>/dev/null); then
      parsed=$(printf '%s\n' "$metadata" | jq -er 'select(type == "string" and length > 0)' 2>/dev/null) || parsed=unavailable
      available=$parsed
    else
      command_failed=1
    fi
  fi
  [ "$command_failed" = 0 ] || available=unavailable
  printf '%s\t%s\n' "$installed" "$available"
}

for PACKAGE_NAME in $TARGETS; do
  VERSION_ROW=$(npm_versions "$PACKAGE_NAME")
  INSTALLED_VERSION=${VERSION_ROW%%"$(printf '\t')"*}
  AVAILABLE_VERSION=${VERSION_ROW#*"$(printf '\t')"}
  ITEM_STATUS=$(mm_status_for_versions "$INSTALLED_VERSION" "$AVAILABLE_VERSION")
  if [ "$MODE" = apply ] && [ "$ITEM_STATUS" = outdated ]; then
    if npm install -g "$PACKAGE_NAME@$AVAILABLE_VERSION" >/dev/null; then
      ITEM_STATUS=applied
    else
      ITEM_STATUS=error
      RESULT_STATUS=error
    fi
  elif [ "$MODE" = apply ] && [ "$ITEM_STATUS" = not-installed ]; then
    ITEM_STATUS=skipped-not-installed
  fi
  mm_item_add "$PACKAGE_NAME" "$INSTALLED_VERSION" "$AVAILABLE_VERSION" "$ITEM_STATUS" || exit 1
done

mm_emit_result "$LAYER_NAME" "$MODE" "$LAYER_RISK" "$STARTED_AT" "$RESULT_STATUS"
