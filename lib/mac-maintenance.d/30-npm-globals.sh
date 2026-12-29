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

npm_installed() {
  local listing
  listing=$(npm list -g --depth=0 --json "$1" 2>/dev/null) || return 1
  jq -ers --arg name "$1" '
    select(length == 1) | .[0].dependencies[$name].version // "not-installed"
    | select(type == "string" and test("\\A[A-Za-z0-9._+-]+\\z"))
  ' <<< "$listing" 2>/dev/null
}

npm_versions() {
  local package_name=$1
  local installed=not-installed
  local available=unavailable
  local metadata=''
  if command -v npm >/dev/null 2>&1; then
    installed=$(npm_installed "$package_name") || installed=unavailable
    if metadata=$(npm view "$package_name" version --json 2>/dev/null); then
      available=$(jq -ers 'select(length == 1) | .[0] | select(type == "string" and length > 0)' <<< "$metadata" 2>/dev/null) || available=unavailable
    fi
  fi
  printf '%s\t%s\n' "$installed" "$available"
}

for PACKAGE_NAME in $TARGETS; do
  VERSION_ROW=$(npm_versions "$PACKAGE_NAME")
  INSTALLED_VERSION=${VERSION_ROW%%"$(printf '\t')"*}
  AVAILABLE_VERSION=${VERSION_ROW#*"$(printf '\t')"}
  ITEM_STATUS=$(mm_release_status "$LAYER_NAME" "$INSTALLED_VERSION" "$AVAILABLE_VERSION") || exit 1
  BEFORE_VERSION=$INSTALLED_VERSION
  if [ "$MODE" = apply ] && ! mm_review_matches "$PACKAGE_NAME" "$INSTALLED_VERSION" "$AVAILABLE_VERSION"; then
    ITEM_STATUS=error
    RESULT_STATUS=error
  elif [ "$MODE" = apply ] && [ "$ITEM_STATUS" = outdated ]; then
    if npm install -g "$PACKAGE_NAME@$AVAILABLE_VERSION" >/dev/null; then
      INSTALLED_VERSION=$(npm_installed "$PACKAGE_NAME") || INSTALLED_VERSION=unavailable
      if [ "$INSTALLED_VERSION" = "$AVAILABLE_VERSION" ]; then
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
