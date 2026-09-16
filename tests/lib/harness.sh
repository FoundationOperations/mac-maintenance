#!/bin/bash
# Hermetic test harness for the public CLI. Compatible with Bash 3.2.
set -u

TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# These harness globals are intentionally consumed by the sourcing test script.
# shellcheck disable=SC2034
REPO_ROOT=$(cd "$TESTS_DIR/.." && pwd)
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/mac-maintenance-tests.XXXXXX") || {
  printf '%s\n' 'test harness: could not create test root' >&2
  exit 1
}
ORIGINAL_PATH=$PATH
ORIGINAL_TMPDIR=${TMPDIR-}
ORIGINAL_TMPDIR_WAS_SET=${TMPDIR+x}
REAL_JQ=$(command -v jq) || {
  printf '%s\n' 'test harness: jq is required' >&2
  exit 1
}
TEST_NUMBER=0
TEST_PASSED=0
TEST_FAILED=0

fixture_abort() {
  printf 'test harness: fixture setup failed: %s\n' "$1" >&2
  exit 1
}

cleanup_tests() {
  rm -rf "$TEST_ROOT"
}
trap cleanup_tests EXIT

setup_case() {
  TEST_NUMBER=$((TEST_NUMBER + 1))
  CASE_ROOT="$TEST_ROOT/case-$TEST_NUMBER"
  TEST_HOME="$CASE_ROOT/home"
  TEST_STATE_DIR="$CASE_ROOT/state"
  TEST_PREFIX="$CASE_ROOT/prefix"
  TEST_BIN="$CASE_ROOT/mock-bin"
  TEST_TMP="$CASE_ROOT/tmp"
  TEST_CONFIG="$CASE_ROOT/config.conf"
  TEST_LAUNCH_AGENTS="$TEST_HOME/Library/LaunchAgents"
  TEST_STDOUT="$CASE_ROOT/stdout"
  TEST_STDERR="$CASE_ROOT/stderr"
  TEST_CALLS="$CASE_ROOT/calls"
  mkdir -p "$TEST_HOME" "$TEST_BIN" "$TEST_TMP" || fixture_abort 'case directories'
  ln -s "$REAL_JQ" "$TEST_BIN/jq" || fixture_abort 'jq mock link'
  : > "$TEST_CONFIG" || fixture_abort 'configuration file'
  : > "$TEST_CALLS" || fixture_abort 'provider call log'

  HOME=$TEST_HOME
  MAC_MAINTENANCE_STATE_DIR=$TEST_STATE_DIR
  MAC_MAINTENANCE_INSTALL_PREFIX=$TEST_PREFIX
  MAC_MAINTENANCE_LOCK_DIR="$CASE_ROOT/run.lock"
  MAC_MAINTENANCE_CONFIG=$TEST_CONFIG
  MAC_MAINTENANCE_LAUNCH_AGENTS_DIR=$TEST_LAUNCH_AGENTS
  MAC_MAINTENANCE_TEST_CALLS=$TEST_CALLS
  PATH="$TEST_BIN:/usr/bin:/bin:/usr/sbin:/sbin"
  TMPDIR=$TEST_TMP
  export HOME MAC_MAINTENANCE_STATE_DIR MAC_MAINTENANCE_INSTALL_PREFIX
  export MAC_MAINTENANCE_LOCK_DIR
  export MAC_MAINTENANCE_CONFIG MAC_MAINTENANCE_LAUNCH_AGENTS_DIR
  export MAC_MAINTENANCE_TEST_CALLS PATH
  export TMPDIR
}

teardown_case() {
  PATH=$ORIGINAL_PATH
  export PATH
  if [ -n "$ORIGINAL_TMPDIR_WAS_SET" ]; then
    TMPDIR=$ORIGINAL_TMPDIR
    export TMPDIR
  else
    unset TMPDIR
  fi
}

mock_command() {
  local command_name=$1
  cat > "$TEST_BIN/$command_name" || fixture_abort "mock $command_name"
  chmod +x "$TEST_BIN/$command_name" || fixture_abort "mock permissions for $command_name"
}

run_capture() {
  "$@" > "$TEST_STDOUT" 2> "$TEST_STDERR"
  # shellcheck disable=SC2034
  CAPTURED_STATUS=$?
  CAPTURED_STDOUT=$(cat "$TEST_STDOUT") || fixture_abort 'captured standard output'
  # shellcheck disable=SC2034
  CAPTURED_STDERR=$(cat "$TEST_STDERR") || fixture_abort 'captured standard error'
}

pass() {
  TEST_PASSED=$((TEST_PASSED + 1))
  printf '  ok   %s\n' "$1"
}

fail() {
  TEST_FAILED=$((TEST_FAILED + 1))
  printf '  FAIL %s\n' "$1" >&2
}

assert_eq() {
  if [ "$1" = "$2" ]; then
    pass "$3"
  else
    fail "$3 (expected [$2], got [$1])"
  fi
}

assert_contains() {
  case "$1" in
    *"$2"*) pass "$3" ;;
    *) fail "$3 (missing [$2] in [$1])" ;;
  esac
}

assert_file_exists() {
  if [ -f "$1" ]; then pass "$2"; else fail "$2 (missing $1)"; fi
}

assert_not_exists() {
  if [ ! -e "$1" ]; then pass "$2"; else fail "$2 (unexpected $1)"; fi
}

assert_valid_json() {
  if jq -e . "$1" >/dev/null 2>&1; then
    pass "$2"
  else
    fail "$2 (invalid JSON: $1)"
  fi
}

assert_stdout_json() {
  if printf '%s\n' "$CAPTURED_STDOUT" | jq -e . >/dev/null 2>&1; then
    pass "$1"
  else
    fail "$1 (invalid JSON: $CAPTURED_STDOUT)"
  fi
}

run_case() {
  local case_name=$1
  shift
  printf '%s\n' "$case_name"
  setup_case
  "$@"
  teardown_case
}

finish_tests() {
  printf '%d passed, %d failed\n' "$TEST_PASSED" "$TEST_FAILED"
  [ "$TEST_FAILED" -eq 0 ]
}
