#!/bin/bash
# risk: explicit-confirmation
set -u

LAYER_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$LAYER_DIR/../common.sh"

LAYER_NAME=homebrew-formulae
LAYER_RISK=explicit-confirmation
MODE=${1:-}
CONFIG_FILE=${MAC_MAINTENANCE_CONFIG:-}
mm_require_layer_mode "$MODE"
STARTED_AT=$(mm_now)
TARGETS=$(mm_targets_for_layer "$LAYER_NAME" "$CONFIG_FILE") || exit $?
mm_items_init
RESULT_STATUS=ok

formula_versions() {
  local package_name=$1
  local installed=not-installed
  local available=unavailable
  local listing=''
  local metadata=''
  local parsed=''
  local metadata_outdated=unknown
  local item_status=unavailable
  local command_failed=0
  if command -v brew >/dev/null 2>&1; then
    if listing=$(brew list --versions --formula "$package_name" 2>/dev/null); then
      read -r _ parsed _ <<< "$listing"
      if [ -n "$listing" ] && [ -z "$parsed" ]; then
        command_failed=1
      elif [ -n "$parsed" ]; then
        installed=$parsed
      fi
    fi
    if metadata=$(brew info --json=v2 --formula "$package_name" 2>/dev/null); then
      if parsed=$(mm_brew_metadata formula "$installed" <<< "$metadata" 2>/dev/null); then
        IFS=$'\t' read -r installed available metadata_outdated <<< "$parsed"
      else
        command_failed=1
      fi
    else
      command_failed=1
    fi
  fi
  if [ "$command_failed" != 0 ] || [ "$available" = unavailable ]; then
    available=unavailable
    item_status=unavailable
  elif [ "$installed" = not-installed ]; then
    item_status=not-installed
  elif [ "$metadata_outdated" = true ]; then
    item_status=outdated
  elif [ "$metadata_outdated" = false ]; then
    item_status=current
  else
    item_status=$(mm_status_for_versions "$installed" "$available")
  fi
  printf '%s\t%s\t%s\n' "$installed" "$available" "$item_status"
}

for PACKAGE_NAME in $TARGETS; do
  VERSION_ROW=$(formula_versions "$PACKAGE_NAME")
  IFS=$'\t' read -r INSTALLED_VERSION AVAILABLE_VERSION ITEM_STATUS <<< "$VERSION_ROW"
  BEFORE_VERSION=$INSTALLED_VERSION
  if [ "$MODE" = apply ] && ! mm_review_matches "$PACKAGE_NAME" "$INSTALLED_VERSION" "$AVAILABLE_VERSION"; then
    ITEM_STATUS=error
    RESULT_STATUS=error
  elif [ "$MODE" = apply ] && [ "$ITEM_STATUS" = outdated ]; then
    if brew upgrade --formula "$PACKAGE_NAME" >/dev/null; then
      VERSION_ROW=$(formula_versions "$PACKAGE_NAME")
      IFS=$'\t' read -r INSTALLED_VERSION AVAILABLE_VERSION ITEM_STATUS <<< "$VERSION_ROW"
      if [ "$ITEM_STATUS" = current ]; then
        ITEM_STATUS=applied
      else
        RESULT_STATUS=error
      fi
    else
      ITEM_STATUS=error
      RESULT_STATUS=error
    fi
  elif [ "$MODE" = apply ] && [ "$ITEM_STATUS" = not-installed ]; then
    ITEM_STATUS=skipped-not-installed
  fi
  mm_item_add "$PACKAGE_NAME" "$INSTALLED_VERSION" "$AVAILABLE_VERSION" "$ITEM_STATUS" "$BEFORE_VERSION" || exit 1
done

mm_emit_result "$LAYER_NAME" "$MODE" "$LAYER_RISK" "$STARTED_AT" "$RESULT_STATUS"
