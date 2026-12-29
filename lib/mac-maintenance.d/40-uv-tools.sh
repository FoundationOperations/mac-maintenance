#!/bin/bash
# risk: explicit-confirmation
set -u

LAYER_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$LAYER_DIR/../common.sh"

LAYER_NAME=uv-tools
LAYER_RISK=explicit-confirmation
MODE=${1:-}
CONFIG_FILE=${MAC_MAINTENANCE_CONFIG:-}
mm_require_layer_mode "$MODE"
STARTED_AT=$(mm_now)
TARGETS=$(mm_targets_for_layer "$LAYER_NAME" "$CONFIG_FILE") || exit $?
mm_items_init
RESULT_STATUS=ok
UV_TOOL_LIST=''
UV_TOOL_LIST_STATUS=unavailable
if [ -n "$TARGETS" ] && command -v uv >/dev/null 2>&1; then
  if UV_TOOL_LIST=$(uv tool list 2>/dev/null); then
    UV_TOOL_LIST_STATUS=ok
  else
    UV_TOOL_LIST=''
  fi
fi

uv_installed() {
  local package_name=$1 installed=not-installed
  if [ "$UV_TOOL_LIST_STATUS" = ok ] && [ -n "$UV_TOOL_LIST" ]; then
    installed=$(printf '%s\n' "$UV_TOOL_LIST" | awk -v wanted="$package_name" '$1 == wanted { sub(/^v/, "", $2); print $2; exit }')
    [ -n "$installed" ] || installed=not-installed
  elif [ "$UV_TOOL_LIST_STATUS" != ok ]; then
    installed=unavailable
  fi
  printf '%s\n' "$installed"
}

uv_versions() {
  local package_name=$1
  local installed=not-installed
  local available=unavailable
  local metadata=''
  local parsed=''
  installed=$(uv_installed "$package_name")
  if command -v curl >/dev/null 2>&1; then
    if metadata=$(curl -q -fsS --max-time 10 "https://pypi.org/pypi/$package_name/json" 2>/dev/null); then
      parsed=$(printf '%s\n' "$metadata" | jq -er '.info.version | select(type == "string" and length > 0)' 2>/dev/null) || parsed=unavailable
      available=$parsed
    fi
  fi
  printf '%s\t%s\n' "$installed" "$available"
}

for PACKAGE_NAME in $TARGETS; do
  VERSION_ROW=$(uv_versions "$PACKAGE_NAME")
  INSTALLED_VERSION=${VERSION_ROW%%"$(printf '\t')"*}
  AVAILABLE_VERSION=${VERSION_ROW#*"$(printf '\t')"}
  ITEM_STATUS=$(mm_release_status "$LAYER_NAME" "$INSTALLED_VERSION" "$AVAILABLE_VERSION") || exit 1
  BEFORE_VERSION=$INSTALLED_VERSION
  if [ "$MODE" = apply ] && ! mm_review_matches "$PACKAGE_NAME" "$INSTALLED_VERSION" "$AVAILABLE_VERSION"; then
    ITEM_STATUS=error
    RESULT_STATUS=error
  elif [ "$MODE" = apply ] && [ "$ITEM_STATUS" = outdated ]; then
    if uv tool upgrade "$PACKAGE_NAME" >/dev/null; then
      if UV_TOOL_LIST=$(uv tool list 2>/dev/null); then
        UV_TOOL_LIST_STATUS=ok
      else
        UV_TOOL_LIST_STATUS=unavailable
      fi
      INSTALLED_VERSION=$(uv_installed "$PACKAGE_NAME")
      if [ "$(mm_release_status "$LAYER_NAME" "$BEFORE_VERSION" "$INSTALLED_VERSION")" = outdated ]; then
        ITEM_STATUS=applied
      else
        ITEM_STATUS=error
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
