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
  local metadata_installed=''
  local metadata_outdated=unknown
  local item_status=unavailable
  local command_failed=0
  if command -v brew >/dev/null 2>&1; then
    if listing=$(brew list --versions --formula "$package_name" 2>/dev/null); then
      parsed=$(printf '%s\n' "$listing" | awk 'NR == 1 && NF >= 2 { print $2 }')
      if [ -n "$listing" ] && [ -z "$parsed" ]; then
        command_failed=1
      elif [ -n "$parsed" ]; then
        installed=$parsed
      fi
    fi
    if metadata=$(brew info --json=v2 --formula "$package_name" 2>/dev/null); then
      parsed=$(printf '%s\n' "$metadata" | jq -er '
        .formulae[0] as $formula
        | ($formula.versions.stable | select(type == "string" and length > 0)) as $stable
        | ($formula.revision // 0 | select(type == "number" and . >= 0)) as $revision
        | if $revision > 0 then "\($stable)_\($revision)" else $stable end
      ' 2>/dev/null) || parsed=unavailable
      available=$parsed
      metadata_installed=$(printf '%s\n' "$metadata" | jq -er '.formulae[0].installed[0].version | select(type == "string" and length > 0)' 2>/dev/null) || metadata_installed=''
      [ -z "$metadata_installed" ] || installed=$metadata_installed
      metadata_outdated=$(printf '%s\n' "$metadata" | jq -er '.formulae[0].outdated | select(type == "boolean") | if . then "true" else "false" end' 2>/dev/null) || metadata_outdated=unknown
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
  INSTALLED_VERSION=${VERSION_ROW%%"$(printf '\t')"*}
  VERSION_REMAINDER=${VERSION_ROW#*"$(printf '\t')"}
  AVAILABLE_VERSION=${VERSION_REMAINDER%%"$(printf '\t')"*}
  ITEM_STATUS=${VERSION_REMAINDER#*"$(printf '\t')"}
  if [ "$MODE" = apply ] && [ "$ITEM_STATUS" = outdated ]; then
    if brew upgrade --formula "$PACKAGE_NAME" >/dev/null; then
      VERSION_ROW=$(formula_versions "$PACKAGE_NAME")
      INSTALLED_VERSION=${VERSION_ROW%%"$(printf '\t')"*}
      VERSION_REMAINDER=${VERSION_ROW#*"$(printf '\t')"}
      AVAILABLE_VERSION=${VERSION_REMAINDER%%"$(printf '\t')"*}
      ITEM_STATUS=${VERSION_REMAINDER#*"$(printf '\t')"}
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
  mm_item_add "$PACKAGE_NAME" "$INSTALLED_VERSION" "$AVAILABLE_VERSION" "$ITEM_STATUS" || exit 1
done

mm_emit_result "$LAYER_NAME" "$MODE" "$LAYER_RISK" "$STARTED_AT" "$RESULT_STATUS"
