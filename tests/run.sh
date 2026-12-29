#!/bin/bash
set -u

TEST_HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=tests/lib/harness.sh
. "$TEST_HERE/lib/harness.sh"

CLI="$REPO_ROOT/bin/mac-maintenance"
INSTALLER="$REPO_ROOT/install.sh"
UNINSTALLER="$REPO_ROOT/uninstall.sh"
PLIST="$REPO_ROOT/launchd/com.foundationoperations.mac-maintenance.weekly.plist"
WORKFLOW="$REPO_ROOT/.github/workflows/test.yml"

write_formula_config() {
  printf '%s\n' 'FORMULAE=jq' > "$TEST_CONFIG"
}

mock_brew_for_jq() {
  mock_command brew <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case "$*" in
  'list --versions --formula jq')
    if [ -e "$MAC_MAINTENANCE_TEST_CALLS.upgraded" ]; then printf '%s\n' 'jq 1.7.1'; else printf '%s\n' 'jq 1.7.0'; fi
    ;;
  'info --json=v2 --formula jq')
    if [ -e "$MAC_MAINTENANCE_TEST_CALLS.upgraded" ]; then
      printf '%s\n' '{"formulae":[{"name":"jq","versions":{"stable":"1.7.1"},"revision":0,"installed":[{"version":"1.7.1"}],"outdated":false}]}'
    else
      printf '%s\n' '{"formulae":[{"name":"jq","versions":{"stable":"1.7.1"},"revision":0,"installed":[{"version":"1.7.0"}],"outdated":true}]}'
    fi
    ;;
  'upgrade --formula jq') : > "$MAC_MAINTENANCE_TEST_CALLS.upgraded" ;;
  *) printf 'unexpected brew call: %s\n' "$*" >&2; exit 97 ;;
esac
MOCK
}

case_exclusions() {
  printf '%s\n' 'FORMULAE=jq shellcheck bats' > "$TEST_CONFIG"
  mock_brew_for_jq
  run_capture "$CLI" preview --exclude jq
  assert_eq "$CAPTURED_STATUS" 64 'exclusions need a layer'
  run_capture "$CLI" apply --layer homebrew-formulae --exclude unknown --confirm
  assert_eq "$CAPTURED_STATUS" 64 'unknown exclusion blocks apply'
  run_capture "$CLI" preview --layer homebrew-formulae --exclude jq --exclude jq
  assert_eq "$CAPTURED_STATUS" 64 'duplicate exclusion rejected'
  run_capture "$CLI" preview --layer homebrew-formulae --exclude jq --only bats
  assert_eq "$CAPTURED_STATUS" 64 'conflicting selectors rejected'
  run_capture "$CLI" apply --layer homebrew-formulae --exclude jq --exclude shellcheck --exclude bats --confirm
  assert_eq "$CAPTURED_STATUS" 64 'cannot accidentally apply everything when nothing remains'
  assert_eq "$(cat "$TEST_CALLS")" '' 'invalid exclusions never reach provider'
  run_capture "$CLI" preview --layer homebrew-formulae --exclude shellcheck --exclude bats --summary --check
  assert_eq "$CAPTURED_STATUS" 2 'only included packages count'
  assert_contains "$CAPTURED_STDOUT" '1.7.0 -> 1.7.1 [patch]' 'summary shows patch'
  run_capture "$CLI" apply --layer homebrew-formulae --exclude shellcheck --exclude bats --interactive --confirm <<< $'1\nAPPLY'
  assert_eq "$CAPTURED_STATUS" 0 'review after exclusions'
  assert_contains "$CAPTURED_STDERR" '[patch]' 'review shows change size'
  assert_eq "$(grep -Ec 'shellcheck|bats' "$TEST_CALLS")" 0 'excluded targets never checked'
  assert_eq "$(grep -c '^upgrade --formula jq$' "$TEST_CALLS")" 1 'included target upgraded once'
}

case_retry_failed() {
  local latest
  printf '%s\n' 'NPM_GLOBALS=one two three' > "$TEST_CONFIG"
  mock_command npm <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case $1 in
  list)
    if [ -e "$MAC_MAINTENANCE_TEST_CALLS.done" ]; then echo '{"dependencies":{"two":{"version":"2.0.0"}}}'
    else echo '{"dependencies":{"one":{"version":"1.0.0"},"two":{"version":"1.0.0"},"three":{"version":"0.4.1"}}}'; fi ;;
  view) case $2 in one) echo '"1.0.0"' ;; two) echo '"2.0.0"' ;; three) echo '"0.5.1"' ;; esac ;;
  install) [ -e "$MAC_MAINTENANCE_TEST_CALLS.ready" ] || exit 1
    : > "$MAC_MAINTENANCE_TEST_CALLS.done" ;;
esac
MOCK
  run_capture "$CLI" preview --layer npm-globals --retry-failed
  assert_eq "$CAPTURED_STATUS" 64 'no result cannot expand to all targets'
  run_capture "$CLI" apply --layer npm-globals --retry-failed --confirm
  assert_eq "$CAPTURED_STATUS" 64 'retry requires interactive review'
  run_capture "$CLI" preview --layer npm-globals --retry-failed --only two
  assert_eq "$CAPTURED_STATUS" 64 'retry conflicts with selectors'
  assert_eq "$(cat "$TEST_CALLS")" '' 'invalid retries do no provider work'
  run_capture "$CLI" apply --layer npm-globals --confirm
  assert_eq "$CAPTURED_STATUS" 1 'two simulated provider failures'
  latest="$TEST_STATE_DIR/results/npm-globals.json"
  cp "$latest" "$CASE_ROOT/failed"
  : > "$TEST_CALLS"
  printf 'invalid' > "$latest"
  run_capture "$CLI" preview --layer npm-globals --retry-failed
  assert_eq "$CAPTURED_STATUS" 1 'malformed result blocks retry'
  cp "$CASE_ROOT/failed" "$latest"
  printf '%s\n' 'NPM_GLOBALS=one two' > "$TEST_CONFIG"
  run_capture "$CLI" preview --layer npm-globals --retry-failed
  assert_eq "$CAPTURED_STATUS" 64 'removed target blocks entire retry'
  assert_eq "$(cat "$TEST_CALLS")" '' 'stale retry never reaches provider'
  printf '%s\n' 'NPM_GLOBALS=one two three' > "$TEST_CONFIG"
  run_capture "$CLI" preview --layer npm-globals --retry-failed --summary
  assert_contains "$CAPTURED_STDOUT" '1.0.0 -> 2.0.0 [major]' 'major jump labeled'
  assert_contains "$CAPTURED_STDOUT" '0.4.1 -> 0.5.1 [minor]' 'minor jump labeled'
  : > "$TEST_CALLS.ready"
  run_capture "$CLI" apply --layer npm-globals --retry-failed --interactive --confirm </dev/null
  assert_eq "$(cat "$latest")" "$(cat "$CASE_ROOT/failed")" 'cancel preserves failed result'
  run_capture "$CLI" apply --layer npm-globals --retry-failed --interactive --confirm <<< $'1\nAPPLY'
  assert_eq "$CAPTURED_STATUS" 0 'retry succeeds after fresh confirmation'
  assert_eq "$(grep -Ec ' one($| )' "$TEST_CALLS")" 0 'successful targets never retried'
  assert_eq "$(grep '^install' "$TEST_CALLS")" 'install -g two@2.0.0' 'only approved failure retried'
  run_capture "$CLI" preview --layer npm-globals --retry-failed
  assert_eq "$CAPTURED_STATUS" 64 'successful latest result supersedes older failures'
}

case_interactive_apply() {
  write_formula_config
  mock_brew_for_jq
  run_capture "$CLI" apply --layer homebrew-formulae --interactive
  assert_eq "$CAPTURED_STATUS" 64 'review still requires explicit --confirm'
  run_capture "$CLI" apply --layer homebrew-formulae --interactive --confirm </dev/null
  assert_eq "$CAPTURED_STATUS" 0 'end of input cancels review'
  run_capture "$CLI" apply --layer homebrew-formulae --interactive --confirm <<< $'1\nno'
  assert_eq "$CAPTURED_STATUS" 0 'declining final approval cancels'
  assert_not_exists "$TEST_STATE_DIR" 'cancelled review writes no state'
  assert_not_exists "$TEST_CALLS.upgraded" 'cancelled review performs no upgrades'
  run_capture "$CLI" apply --layer homebrew-formulae --interactive --confirm <<< $'2\nAPPLY'
  assert_eq "$CAPTURED_STATUS" 64 'unknown selection rejected'
  assert_not_exists "$TEST_CALLS.upgraded" 'invalid selection cannot apply'
  run_capture "$CLI" apply --layer homebrew-formulae --interactive --confirm <<< $'1\nAPPLY'
  assert_eq "$CAPTURED_STATUS" 0 'reviewed upgrade succeeds'
  assert_contains "$CAPTURED_STDERR" '1.7.0 -> 1.7.1' 'review presents installed and proposed versions'
  assert_eq "$(jq -r '.items[0].status' "$TEST_STDOUT")" applied 'interactive output is still JSON'
  run_capture "$CLI" apply --layer homebrew-formulae --interactive --confirm </dev/null
  assert_contains "$CAPTURED_STDERR" 'No outdated' 'nothing to approve exits without prompting'
  assert_eq "$(grep -c '^upgrade' "$TEST_CALLS")" 1 'only one approved update'
}

case_review_drift() {
  printf '%s\n' 'NPM_GLOBALS=one two' > "$TEST_CONFIG"
  mock_command npm <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case $1 in
  list) echo '{"dependencies":{"one":{"version":"1.0.0"},"two":{"version":"1.0.0"}}}' ;;
  view)
    if [ -e "$MAC_MAINTENANCE_TEST_CALLS.$2" ]; then echo '"3.0.0"'; else echo '"2.0.0"'; fi
    : > "$MAC_MAINTENANCE_TEST_CALLS.$2" ;;
  *) exit 97 ;;
esac
MOCK
  run_capture "$CLI" apply --layer npm-globals --interactive --confirm <<< $'2\nAPPLY'
  assert_eq "$CAPTURED_STATUS" 1 'changed proposal fails'
  assert_contains "$CAPTURED_STDERR" 'changed' 'explains drift'
  assert_eq "$(jq -r '.[0].status' "$TEST_STATE_DIR/history.json")" error 'failed apply stored in history'
  assert_eq "$(grep -c '^view one ' "$TEST_CALLS")" 1 'unselected package only previewed'
  if grep -q '^install' "$TEST_CALLS"; then fail 'changed version reached install'; else pass 'changed version never installed'; fi
}

case_history() {
  write_formula_config
  mock_brew_for_jq
  run_capture "$CLI" report --history --json
  assert_eq "$CAPTURED_STDOUT" '[]' 'empty history'
  assert_not_exists "$TEST_STATE_DIR" 'history reads are offline'
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  run_capture "$CLI" report --history --json
  assert_eq "$(jq -r '[.[].items[0].status] | join(",")' "$TEST_STDOUT")" current,applied 'prior results survive newer runs newest first'
  assert_eq "$(jq -r '.[1].items[0].previous' "$TEST_STDOUT")" 1.7.0 'history preserves previous version'
  run_capture "$CLI" report --history
  assert_contains "$CAPTURED_STDOUT" '1.7.0 -> 1.7.1' 'history shows actual version change'
  run_capture "$CLI" report --history --layer uv-tools --json
  assert_eq "$CAPTURED_STDOUT" '[]' 'history layer filter'
  jq '[range(30) as $i | .[0]]' "$TEST_STATE_DIR/history.json" > "$CASE_ROOT/seed"
  cp "$CASE_ROOT/seed" "$TEST_STATE_DIR/history.json"
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$(jq length "$TEST_STATE_DIR/history.json")" 30 'retention bounded to 30'
  printf 'invalid' > "$TEST_STATE_DIR/history.json"
  : > "$TEST_CALLS"
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 1 'unreadable history blocks apply'
  assert_eq "$(cat "$TEST_CALLS")" '' 'history checked before provider mutation'
  assert_eq "$(cat "$TEST_STATE_DIR/history.json")" invalid 'bad history preserved'
  mv "$TEST_STATE_DIR/history.json" "$CASE_ROOT/corrupt"
  ln -s "$CASE_ROOT/seed" "$TEST_STATE_DIR/history.json"
  run_capture "$CLI" report --history
  assert_eq "$CAPTURED_STATUS" 1 'history rejects symlink'
}

case_app_store() {
  printf '%s\n' 'APP_STORE=123456 987654' > "$TEST_CONFIG"
  mock_command mas <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case "$*" in
  version) echo 7.0.0 ;;
  'list --json 123456') echo '{"adamID":123456,"version":"1.0","name":"Example"}' ;;
  'outdated --json --inaccurate --verbose 123456') echo '{"adamID":123456,"version":"1.0","newVersion":"2.0"}' ;;
  'list --json 987654') echo '{"adamID":987654,"version":"3.1"}' ;;
  'outdated --json --inaccurate --verbose 987654') exit 0 ;;
  *) exit 97 ;;
esac
MOCK
  run_capture "$CLI" preview --layer app-store --check
  assert_eq "$CAPTURED_STATUS" 2 'App Store reports available update'
  assert_eq "$(jq -r '[.items[].status]|join(",")' "$TEST_STDOUT")" outdated,current 'numeric IDs are checked separately'
  assert_eq "$(jq -r '.items[0].available' "$TEST_STDOUT")" 2.0 'App Store version reported'
  : > "$TEST_CALLS"
  run_capture "$CLI" apply --layer app-store --only 123456 --confirm
  assert_eq "$CAPTURED_STATUS" 64 'root-requiring App Store update rejected'
  assert_eq "$(cat "$TEST_CALLS")" '' 'no privileged command attempted'
  printf '%s\n' 'APP_STORE=0' > "$TEST_CONFIG"
  run_capture "$CLI" config
  assert_eq "$CAPTURED_STATUS" 64 'zero app ID rejected'
  printf '%s\n' 'APP_STORE=some.app' > "$TEST_CONFIG"
  run_capture "$CLI" config
  assert_eq "$CAPTURED_STATUS" 64 'only numeric IDs accepted'
  printf '%s\n' 'APP_STORE=123456' > "$TEST_CONFIG"
  mock_command mas <<'MOCK'
#!/bin/bash
case $1 in
  version) echo 7.0.0 ;;
  list) echo '{"adamID":123456,"version":"1.0"}' ;;
  outdated) echo 'lookup failed' >&2 ;;
esac
MOCK
  run_capture "$CLI" preview --layer app-store --check
  assert_eq "$CAPTURED_STATUS" 3 'provider diagnostics cannot look current'
  mock_command mas <<'MOCK'
#!/bin/bash
case $1 in
  version) echo 7.0.0 ;;
  list) echo '{"adamID":999,"version":"1.0"}' ;;
esac
MOCK
  run_capture "$CLI" preview --layer app-store --check
  assert_eq "$CAPTURED_STATUS" 3 'foreign app ignored'
  mock_command mas <<'MOCK'
#!/bin/bash
case $1 in
  version) echo 6.0.0 ;;
  *) echo unexpected >> "$MAC_MAINTENANCE_TEST_CALLS" ;;
esac
MOCK
  run_capture "$CLI" preview --layer app-store --check
  assert_eq "$CAPTURED_STATUS" 3 'unsupported mas version unavailable'
  assert_eq "$(cat "$TEST_CALLS")" '' 'incompatible client receives no app queries'
}

case_scheduled_reporting() {
  write_formula_config
  mock_brew_for_jq
  mock_command osascript <<'MOCK'
#!/bin/bash
echo "$*" >> "$MAC_MAINTENANCE_TEST_CALLS.alerts"
MOCK
  run_capture "$CLI" scheduled-report
  assert_eq "$CAPTURED_STATUS" 0 'explicit scheduled check succeeds'
  assert_not_exists "$TEST_CALLS.alerts" 'notifications off by default'
  run_capture "$CLI" report --scheduled --json
  assert_eq "$(jq -r '.[0].items[0].name' "$TEST_STDOUT")" jq 'read saved scheduled result offline'
  run_capture "$CLI" scheduled-report --notify
  assert_eq "$CAPTURED_STATUS" 0 'notification opt-in'
  assert_contains "$(cat "$TEST_CALLS.alerts")" '1 outdated' 'alert summarizes findings'
  if grep -q 'jq' "$TEST_CALLS.alerts"; then fail 'alert leaked package'; else pass 'alerts omit names'; fi
  : > "$TEST_CALLS.upgraded"
  run_capture "$CLI" scheduled-report --notify
  assert_eq "$(wc -l < "$TEST_CALLS.alerts" | tr -d ' ')" 1 'clean runs stay quiet'
  run_capture "$CLI" report --scheduled
  assert_contains "$CAPTURED_STDOUT" '1 current' 'text report shows current totals'
  assert_not_exists "$TEST_STATE_DIR/history.json" 'scheduled preview cannot enter apply history'
  MAC_MAINTENANCE_CONFIG='' run_capture "$CLI" scheduled-report --notify
  assert_eq "$CAPTURED_STATUS" 64 'scheduled reports require own config'
  run_capture "$CLI" install-schedule --notify
  assert_eq "$CAPTURED_STATUS" 64 'alerts require report mode'
  run_capture "$CLI" install-schedule --report --notify --preview
  assert_contains "$CAPTURED_STDOUT" 'scheduled-report --notify' 'schedule preview states the planned command'
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --report --notify --confirm
  assert_eq "$CAPTURED_STATUS" 64 'schedule needs an installed configuration independent of shell overrides'
  mkdir -p "$TEST_PREFIX/etc"
  cp "$TEST_CONFIG" "$TEST_PREFIX/etc/mac-maintenance.conf"
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --report --notify --confirm
  assert_eq "$CAPTURED_STATUS" 0 'installs opt-in schedule inside fixture'
  local plist="$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist"
  assert_contains "$(cat "$plist")" '<string>scheduled-report</string>' 'scheduled job selects report mode'
  assert_contains "$(cat "$plist")" '<string>--notify</string>' 'opt-in installed as separate argument'
  mock_command osascript <<'MOCK'
#!/bin/bash
exit 1
MOCK
  printf '%s\n' 'FORMULAE=other' > "$TEST_CONFIG"
  run_capture "$CLI" scheduled-report --notify
  assert_eq "$CAPTURED_STATUS" 1 'notification failure reported'
  run_capture "$CLI" report --scheduled --layer homebrew-formulae --json
  assert_eq "$(jq -r '.[0].items[0].status' "$TEST_STDOUT")" unavailable 'alert failure preserves report'
  mv "$TEST_STATE_DIR/scheduled.json" "$CASE_ROOT/previous.json"
  ln -s "$CASE_ROOT/previous.json" "$TEST_STATE_DIR/scheduled.json"
  run_capture "$CLI" scheduled-report
  assert_eq "$CAPTURED_STATUS" 64 'scheduled write refuses symlink'
  run_capture "$CLI" report --scheduled
  assert_eq "$CAPTURED_STATUS" 1 'scheduled read refuses symlink'
  if grep -q 'upgrade' "$TEST_CALLS"; then fail 'scheduled command mutated packages'; else pass 'schedule only previews'; fi
}

case_target_selection() {
  printf '%s\n' 'FORMULAE=jq shellcheck' 'NPM_GLOBALS=@scope/tool prettier' > "$TEST_CONFIG"
  mock_brew_for_jq
  mkdir "$MAC_MAINTENANCE_LOCK_DIR"
  run_capture "$CLI" preview --only jq
  assert_eq "$CAPTURED_STATUS" 64 'package selection requires a layer'
  run_capture "$CLI" preview --layer homebrew-formulae --only jq --only jq
  assert_eq "$CAPTURED_STATUS" 64 'duplicate selection rejected before the lock'
  run_capture "$CLI" apply --layer homebrew-formulae --only jq --only prettier --confirm
  assert_eq "$CAPTURED_STATUS" 64 'wrong-layer selection rejects the entire apply'
  run_capture "$CLI" apply --layer homebrew-formulae --only jq --only --confirm
  assert_eq "$CAPTURED_STATUS" 64 'option cannot stand in for a selector'
  run_capture "$CLI" preview --attention --attention
  assert_eq "$CAPTURED_STATUS" 64 'duplicate attention flag rejected'
  run_capture "$CLI" apply --layer homebrew-formulae --only 'j*' --confirm
  assert_eq "$CAPTURED_STATUS" 64 'selectors never expand globs'
  run_capture "$CLI" apply --layer homebrew-formulae --only '' --confirm
  assert_eq "$CAPTURED_STATUS" 64 'empty selection cannot expand to whole layer'
  run_capture "$CLI" apply --layer homebrew-formulae --only jq
  assert_eq "$CAPTURED_STATUS" 64 'narrow apply still requires confirmation'
  run_capture "$CLI" apply --layer homebrew-formulae --attention --confirm
  assert_eq "$CAPTURED_STATUS" 64 'display filter is preview only'
  MAC_MAINTENANCE_CONFIG='' run_capture "$CLI" apply --layer homebrew-formulae --only jq --confirm
  assert_eq "$CAPTURED_STATUS" 64 'selection cannot authorize bundled example'
  rmdir "$MAC_MAINTENANCE_LOCK_DIR"
  assert_not_exists "$TEST_STATE_DIR" 'bad selections never create state'
  run_capture "$CLI" preview --only jq --layer homebrew-formulae --check
  assert_eq "$CAPTURED_STATUS" 2 'check considers selected targets only'
  assert_eq "$(jq -r '[.items[].name] | join(",")' "$TEST_STDOUT")" jq 'preview contains only requested name'
  run_capture "$CLI" apply --layer homebrew-formulae --only jq --confirm
  assert_eq "$CAPTURED_STATUS" 0 'selected update succeeds'
  assert_eq "$(jq -r '.items[0].status' "$TEST_STDOUT")" applied 'update verified'
  if grep -q shellcheck "$TEST_CALLS"; then fail 'unselected provider call'; else pass 'unselected targets never queried'; fi
  assert_eq "$(grep -c '^upgrade --formula jq$' "$TEST_CALLS")" 1 'one selected upgrade'
  mock_command npm <<'MOCK'
#!/bin/bash
exit 1
MOCK
  run_capture "$CLI" preview --layer npm-globals --only prettier --only @scope/tool
  assert_eq "$(jq -r '[.items[].name] | join(",")' "$TEST_STDOUT")" '@scope/tool,prettier' 'multiple selections preserve config order'
}

case_attention_preview() {
  printf '%s\n' 'FORMULAE=jq shellcheck' > "$TEST_CONFIG"
  mock_brew_for_jq
  run_capture "$CLI" preview --attention --check
  assert_eq "$CAPTURED_STATUS" 3 'unavailable metadata wins over known updates'
  assert_eq "$(jq -r '[.[].items[].status] | join(",")' "$TEST_STDOUT")" outdated,unavailable 'attention JSON retains both problems'
  : > "$TEST_CALLS.upgraded"
  run_capture "$CLI" preview --attention --layer homebrew-formulae
  assert_eq "$(jq -r '[.items[].name] | join(",")' "$TEST_STDOUT")" shellcheck 'single layer attention hides current packages'
  run_capture "$CLI" preview --summary --attention
  assert_contains "$CAPTURED_STDOUT" '1 current' 'attention totals cover all checked packages'
  assert_contains "$CAPTURED_STDOUT" 'unavailable  shellcheck' 'failed check visible'
  if grep -Eq 'current  jq|no targets configured' "$TEST_STDOUT"; then fail 'attention showed routine rows'; else pass 'attention removes routine rows'; fi
  run_capture "$CLI" preview --layer homebrew-formulae --only jq --summary --attention --check
  assert_eq "$CAPTURED_STATUS" 0 'clean focused check'
  assert_contains "$CAPTURED_STDOUT" 'No outdated or unavailable packages' 'empty attention view is explicit'
  assert_not_exists "$TEST_STATE_DIR" 'focused preview writes no persistent state'
}

case_offline_report() {
  local result="$TEST_STATE_DIR/results/homebrew-formulae.json"
  run_capture "$CLI" report --json
  assert_eq "$CAPTURED_STDOUT" '[]' 'empty report is a JSON array'
  assert_not_exists "$TEST_STATE_DIR" 'report never creates state'
  write_formula_config
  mock_brew_for_jq
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 0 'fixture stores real apply result'
  : > "$TEST_CALLS"
  printf 'bad config\n' > "$TEST_CONFIG"
  mkdir "$MAC_MAINTENANCE_LOCK_DIR"
  run_capture "$CLI" report --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 0 'offline report ignores current config and lock'
  assert_contains "$CAPTURED_STDOUT" 'applied  jq' 'report names applied packages'
  assert_contains "$CAPTURED_STDOUT" "$(jq -r .finished_at "$result")" 'report gives completion time'
  run_capture "$CLI" report --json
  assert_eq "$(jq -c '.[0]' "$TEST_STDOUT")" "$(jq -c . "$result")" 'report preserves saved data'
  run_capture "$CLI" report --layer uv-tools
  assert_contains "$CAPTURED_STDOUT" 'No saved apply results' 'no result for selected layer'
  run_capture "$CLI" report --layer uv-tools --json
  assert_eq "$CAPTURED_STDOUT" '[]' 'empty filtered report uses the same JSON shape'
  run_capture "$CLI" report --layer unknown
  assert_eq "$CAPTURED_STATUS" 64 'report rejects unknown layer'
  jq '.layer = "uv-tools" | .status = "error" | .items[0].status = "error"' "$result" > "$TEST_STATE_DIR/results/uv-tools.json"
  run_capture "$CLI" report
  assert_contains "$CAPTURED_STDOUT" 'uv-tools  error' 'failed applies are visible'
  printf '%s\n' '{}' > "$TEST_STATE_DIR/results/uv-tools.json"
  run_capture "$CLI" report --json
  assert_eq "$CAPTURED_STATUS" 1 'incomplete result rejected'
  assert_eq "$CAPTURED_STDOUT" '' 'corruption produces no partial JSON'
  jq -c '.layer = "uv-tools" | ., .' "$result" > "$TEST_STATE_DIR/results/uv-tools.json"
  run_capture "$CLI" report --json
  assert_eq "$CAPTURED_STATUS" 1 'reject multiple JSON documents in one file'
  cp "$result" "$TEST_STATE_DIR/results/uv-tools.json"
  run_capture "$CLI" report
  assert_eq "$CAPTURED_STATUS" 1 'wrong layer rejected'
  ln -s "$result" "$TEST_STATE_DIR/results/npm-globals.json"
  run_capture "$CLI" report --layer npm-globals
  assert_eq "$CAPTURED_STATUS" 1 'report refuses symlinked result'
  if [ -s "$TEST_CALLS" ]; then fail 'report contacted provider'; else pass 'offline report never calls brew'; fi
}

case_config_inspection() {
  mkdir "$MAC_MAINTENANCE_LOCK_DIR"
  mock_brew_for_jq
  printf '# tools\r\n  FORMULAE = jq  node@22\r\nCASKS=\nNPM_GLOBALS=@scope/tool\nUV_TOOLS=ruff' > "$TEST_CONFIG"
  run_capture "$CLI" config
  assert_eq "$CAPTURED_STATUS" 0 'offline config works while locked'
  assert_contains "$CAPTURED_STDOUT" 'MAC_MAINTENANCE_CONFIG' 'config explains source'
  assert_contains "$CAPTURED_STDOUT" 'jq node@22' 'config normalizes whitespace'
  assert_contains "$CAPTURED_STDOUT" '4 targets' 'config counts targets'
  run_capture "$CLI" config --json
  if jq -e '.source == "environment" and .total == 4 and
    .layers[0] == {layer:"homebrew-formulae",key:"FORMULAE",targets:["jq","node@22"]} and
    .layers[1].targets == [] and .layers[2].targets == ["@scope/tool"] and
    .layers[3].targets == ["ruff"]' "$TEST_STDOUT" >/dev/null; then
    pass 'JSON describes the exact offline plan'
  else
    fail 'JSON describes the exact offline plan'
  fi
  MAC_MAINTENANCE_CONFIG='' run_capture "$CLI" config
  assert_contains "$CAPTURED_STDOUT" 'preview only' 'bundled example clearly labeled'
  mkdir -p "$TEST_PREFIX/etc"
  printf '%s\n' 'FORMULAE=jq' > "$TEST_PREFIX/etc/mac-maintenance.conf"
  MAC_MAINTENANCE_CONFIG='' run_capture "$CLI" config --json
  assert_eq "$(jq -r .source "$TEST_STDOUT")" prefix 'prefix config takes precedence over example'
  run_capture "$CLI" config --example
  assert_eq "$CAPTURED_STDOUT" "$(cat "$REPO_ROOT/config/example.conf")" 'example prints reusable config'
  printf '%s\n' 'FORMULAE=owner/tap/tool' > "$TEST_CONFIG"
  run_capture "$CLI" config
  assert_contains "$CAPTURED_STDOUT" '1 target' 'tap-qualified formula counts once'
  run_capture "$CLI" config --confirm
  assert_eq "$CAPTURED_STATUS" 64 'config is read only'
  if [ -s "$TEST_CALLS" ]; then fail 'config contacted a provider'; else pass 'config never invokes brew'; fi
  assert_not_exists "$TEST_STATE_DIR" 'config writes no state'
}

case_config_validation() {
  local invalid
  mock_brew_for_jq
  for invalid in 'FORMULA=oops' 'CASKS broken' 'FORMULAE=other' 'CASKS=one one' 'UV_TOOLS=*' 'NPM_GLOBALS=owner/repo' 'NPM_GLOBALS=tool@latest' 'FORMULAE=../path'; do
    printf '%s\n' 'FORMULAE=jq' "$invalid" > "$TEST_CONFIG"
    run_capture "$CLI" preview --check
    assert_eq "$CAPTURED_STATUS" 64 "rejects $invalid"
    assert_contains "$CAPTURED_STDERR" 'line 2' 'diagnostic identifies bad line'
    assert_eq "$CAPTURED_STDOUT" '' 'invalid preview emits no partial report'
  done
  printf '%s\n' 'FORMULAE=jq' 'FORMULA=oops' > "$TEST_CONFIG"
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 64 'apply validates the full file before running'
  MAC_MAINTENANCE_CONFIG="$CASE_ROOT/missing" run_capture "$CLI" preview
  assert_eq "$CAPTURED_STATUS" 64 'plain preview rejects missing explicit configuration'
  run_capture "$CLI" config --json
  assert_eq "$CAPTURED_STATUS" 64 'offline JSON rejects unknown keys'
  assert_eq "$CAPTURED_STDOUT" '' 'invalid config produces no JSON plan'
  assert_contains "$CAPTURED_STDERR" 'unknown key' 'offline config explains typos'
  run_capture "$CLI" config --example
  assert_eq "$CAPTURED_STATUS" 0 'starter remains available after a configuration error'
  ln -s "$REPO_ROOT/config/example.conf" "$CASE_ROOT/example-link"
  MAC_MAINTENANCE_CONFIG="$CASE_ROOT/example-link" run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 64 'an alias of the bundled example cannot authorize apply'
  if [ -s "$TEST_CALLS" ]; then fail 'bad config reached brew'; else pass 'bad config rejected before provider calls'; fi
  assert_not_exists "$TEST_STATE_DIR" 'config errors precede state creation'
  assert_not_exists "$MAC_MAINTENANCE_LOCK_DIR" 'invalid config leaves no lock'
}

case_config_snapshot() {
  printf '%s\n' 'FORMULAE=jq' 'NPM_GLOBALS=prettier' > "$TEST_CONFIG"
  mock_command brew <<'MOCK'
#!/bin/bash
printf '%s\n' 'NPM_GLOBALS=changed' > "$ORIGINAL_CONFIG"
exit 1
MOCK
  mock_command npm <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
exit 1
MOCK
  ORIGINAL_CONFIG="$TEST_CONFIG" run_capture "$CLI" preview
  assert_eq "$(cat "$TEST_CONFIG")" NPM_GLOBALS=changed 'fixture edited original file between layers'
  assert_eq "$(jq -r '.[2].items[0].name' "$TEST_STDOUT")" prettier 'all layers use the same validated configuration'
}

case_release_ordering() {
  printf '%s\n' 'NPM_GLOBALS=prettier' 'UV_TOOLS=ruff' > "$TEST_CONFIG"
  mock_command npm <<'MOCK'
#!/bin/bash
case "$*" in
  'list -g --depth=0 --json prettier')
    version=$BEFORE
    [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.changed" ] || version=$AFTER
    printf '{"dependencies":{"prettier":{"version":"%s"}}}\n' "$version" ;;
  'view prettier version --json') printf '"%s"\n' "$LATEST" ;;
  "install -g prettier@$LATEST") echo "$*" >> "$MAC_MAINTENANCE_TEST_CALLS.changed" ;;
  *) exit 97 ;;
esac
MOCK
  mock_command uv <<'MOCK'
#!/bin/bash
case "$*" in
  'tool list')
    version=$BEFORE
    [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.changed" ] || version=$AFTER
    printf 'ruff v%s\n' "$version" ;;
  'tool upgrade ruff') echo "$*" >> "$MAC_MAINTENANCE_TEST_CALLS.changed" ;;
  *) exit 97 ;;
esac
MOCK
  mock_command curl <<'MOCK'
#!/bin/bash
printf '{"info":{"version":"%s"}}\n' "$LATEST"
MOCK
  local layer before latest expected code after
  while read -r layer before latest expected code after; do
    if [ -f "$TEST_CALLS.changed" ]; then mv "$TEST_CALLS.changed" "$TEST_CALLS.previous"; fi
    BEFORE=$before LATEST=$latest AFTER=$after run_capture "$CLI" apply --layer "$layer" --confirm
    assert_eq "$CAPTURED_STATUS" "$code" "$layer $before to $latest exit"
    assert_eq "$(jq -r '.items[0].status' "$TEST_STDOUT")" "$expected" "$layer $before to $latest status"
    if [ "$after" = skip ]; then
      assert_not_exists "$TEST_CALLS.changed" "$layer leaves $before untouched"
    else
      assert_file_exists "$TEST_CALLS.changed" "$layer attempted update"
      assert_eq "$(jq -r '.items[0].installed' "$TEST_STDOUT")" "$after" "$layer reports observed version"
    fi
  done <<'CASES'
npm-globals 1.10.0 1.9.9 ahead 0 skip
npm-globals 2.0.0-beta.1 1.9.9 unavailable 0 skip
npm-globals 1.0.0 latest unavailable 0 skip
npm-globals 1.0.0 1.01.0 unavailable 0 skip
npm-globals 1.9.9 1.10.0 applied 0 1.10.0
npm-globals 1.9.9 1.10.0 error 1 1.9.9
uv-tools 2.0 1.99.0 ahead 0 skip
uv-tools 1.0 1.0.0 current 0 skip
uv-tools 2.0rc1 1.0 unavailable 0 skip
uv-tools 1.0 1.0.post1 unavailable 0 skip
uv-tools 1.9 2.0 applied 0 1.10
uv-tools 1.9 2.0 error 1 1.9
CASES
  BEFORE=2.0.0 LATEST=1.9.0 AFTER=2.0.0 run_capture "$CLI" preview --summary --check
  assert_eq "$CAPTURED_STATUS" 0 'ahead packages do not trigger updates'
  assert_contains "$CAPTURED_STDOUT" '2 ahead' 'summary counts ahead packages'
}

case_doctor() {
  mkdir "$MAC_MAINTENANCE_LOCK_DIR"
  mock_command brew <<'MOCK'
#!/bin/bash
echo called >> "$MAC_MAINTENANCE_TEST_CALLS"
exit 97
MOCK
  run_capture "$CLI" doctor
  assert_eq "$CAPTURED_STATUS" 0 'doctor runs without lock'
  assert_contains "$CAPTURED_STDOUT" "$(uname -m)" 'doctor shows process architecture'
  assert_contains "$CAPTURED_STDOUT" 'brew' 'doctor lists optional providers'
  assert_contains "$CAPTURED_STDOUT" 'jq-' 'doctor identifies jq version'
  assert_not_exists "$TEST_STATE_DIR" 'doctor writes no state'
  if [ -s "$TEST_CALLS" ]; then fail 'doctor invoked brew'; else pass 'doctor avoids provider execution'; fi
  run_capture "$CLI" doctor --confirm
  assert_eq "$CAPTURED_STATUS" 64 'doctor rejects mutation flags'
}

case_preview_options() {
  write_formula_config
  mock_brew_for_jq
  mkdir "$MAC_MAINTENANCE_LOCK_DIR"
  run_capture "$CLI" --help
  assert_eq "$CAPTURED_STATUS" 0 'help works without a lock'
  assert_contains "$CAPTURED_STDOUT" 'homebrew-formulae' 'help lists catalog'
  assert_contains "$CAPTURED_STDOUT" 'FORMULAE' 'help maps configuration keys'
  run_capture "$CLI" preview --layer ''
  assert_eq "$CAPTURED_STATUS" 64 'empty layer cannot expand to all layers'
  run_capture "$CLI" preview --summary --summary
  assert_eq "$CAPTURED_STATUS" 64 'reject duplicate summary'
  run_capture "$CLI" preview --check --check
  assert_eq "$CAPTURED_STATUS" 64 'reject duplicate check'
  run_capture "$CLI" apply --layer homebrew-formulae --confirm --check
  assert_eq "$CAPTURED_STATUS" 64 'check is preview-only'
  rmdir "$MAC_MAINTENANCE_LOCK_DIR"
  run_capture "$CLI" preview --summary
  assert_eq "$CAPTURED_STATUS" 0 'summary keeps ordinary preview status'
  assert_contains "$CAPTURED_STDOUT" 'jq  1.7.0 -> 1.7.1' 'summary shows version change'
  assert_contains "$CAPTURED_STDOUT" '1 outdated' 'summary counts updates'
  assert_contains "$CAPTURED_STDOUT" 'uv-tools' 'summary includes empty layers'
  run_capture "$CLI" preview --check --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 2 'check signals available updates'
  assert_stdout_json 'check preserves JSON'
  : > "$TEST_CALLS.upgraded"
  run_capture "$CLI" preview --layer homebrew-formulae --summary --check
  assert_eq "$CAPTURED_STATUS" 0 'current check succeeds'
  assert_contains "$CAPTURED_STDOUT" '1 current' 'summary counts current items'
  run_capture "$CLI" preview --layer uv-tools --summary --check
  assert_eq "$CAPTURED_STATUS" 0 'empty selection succeeds'
  assert_contains "$CAPTURED_STDOUT" 'no targets configured' 'empty selection is explicit'
  MAC_MAINTENANCE_CONFIG="$CASE_ROOT/missing.conf" run_capture "$CLI" preview --check
  assert_eq "$CAPTURED_STATUS" 64 'missing check config cannot pass as empty'
  MAC_MAINTENANCE_CONFIG='' run_capture "$CLI" preview --summary --layer homebrew-casks
  assert_contains "$CAPTURED_STDOUT" 'example' 'summary identifies bundled example'
  printf '%s\n' 'NPM_GLOBALS=prettier' >> "$TEST_CONFIG"
  mock_command npm <<'MOCK'
#!/bin/bash
exit 1
MOCK
  mv "$TEST_CALLS.upgraded" "$CASE_ROOT/previous"
  run_capture "$CLI" preview --check --summary
  assert_contains "$CAPTURED_STDOUT" '1 outdated' 'incomplete check retains known updates'
  assert_eq "$CAPTURED_STATUS" 3 'incomplete metadata has distinct status'
  assert_contains "$CAPTURED_STDOUT" '1 unavailable' 'summary surfaces incomplete results'
  assert_not_exists "$TEST_STATE_DIR" 'report modes write no state'
  assert_not_exists "$MAC_MAINTENANCE_LOCK_DIR" 'check releases lock on nonzero exit'
}

case_no_args_preview() {
  write_formula_config
  mock_brew_for_jq
  run_capture "$CLI"
  assert_eq "$CAPTURED_STATUS" 0 'no arguments exits zero'
  assert_stdout_json 'no arguments emits JSON preview'
  assert_not_exists "$TEST_STATE_DIR" 'no-argument preview writes no state'
  if grep -Eq '(^| )(upgrade|install)( |$)' "$TEST_CALLS"; then
    fail 'no-argument preview performs no package mutation'
  else
    pass 'no-argument preview performs no package mutation'
  fi
}

case_preview_missing_lock_parent() {
  MAC_MAINTENANCE_LOCK_DIR="$CASE_ROOT/missing-parent/run.lock"
  export MAC_MAINTENANCE_LOCK_DIR
  run_capture "$CLI" preview
  assert_eq "$CAPTURED_STATUS" 64 'preview rejects a missing lock parent'
  assert_not_exists "$CASE_ROOT/missing-parent" 'preview does not create a lock parent'
}

case_preview_never_apply() {
  write_formula_config
  mock_brew_for_jq
  run_capture "$CLI" preview --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 0 'preview exits zero'
  if jq -e '.mode == "preview" and .status == "ok" and
      .items == [{"name":"jq","installed":"1.7.0","available":"1.7.1","status":"outdated"}]' "$TEST_STDOUT" >/dev/null; then
    pass 'preview reports outdated formula even when layer succeeds'
  else
    fail 'preview reports outdated formula even when layer succeeds'
  fi
  if grep -q 'upgrade --formula' "$TEST_CALLS"; then
    fail 'preview never invokes apply command'
  else
    pass 'preview never invokes apply command'
  fi
}

case_preview_ignores_gnu_stat_f_semantics() {
  write_formula_config
  mock_brew_for_jq
  mock_command stat <<'MOCK'
#!/bin/bash
case "${1:-}" in
  -f)
    # GNU stat accepts -f, but it reports filesystem statistics rather than the
    # BSD file identity expected by macOS. Make that value drift as writes do.
    count_file=$MAC_MAINTENANCE_TEST_CALLS.stat-count
    count=0
    [ ! -f "$count_file" ] || count=$(cat "$count_file")
    count=$((count + 1))
    printf '%s\n' "$count" > "$count_file"
    printf '%s\n' "$count:gnu-filesystem-stat"
    ;;
  -c) printf '%s\n' 'stable-linux-file-identity' ;;
  *) exit 97 ;;
esac
MOCK
  run_capture "$CLI" preview --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 0 'preview does not mistake GNU stat -f output for file identity'
  assert_stdout_json 'GNU stat compatibility preview emits JSON'
  assert_not_exists "$MAC_MAINTENANCE_LOCK_DIR" 'GNU stat compatibility preview releases its lock'
  if find "$TEST_TMP" -maxdepth 1 -name 'mac-maintenance.runtime.*' -print | grep -q .; then
    fail 'GNU stat compatibility preview removes its runtime directory'
  else
    pass 'GNU stat compatibility preview removes its runtime directory'
  fi
}

case_preview_contains_provider_state() {
  printf '%s\n' 'NPM_GLOBALS=prettier' > "$TEST_CONFIG"
  mock_command npm <<'MOCK'
#!/bin/bash
cache_dir=${npm_config_cache:-$HOME/.npm}
mkdir -p "$cache_dir/_logs"
printf '%s\n' provider-log > "$cache_dir/_logs/provider.log"
compile_cache=${NODE_COMPILE_CACHE:-${TMPDIR:-/tmp}/node-compile-cache}
mkdir -p "$compile_cache"
printf '%s\n' compiled > "$compile_cache/provider.cache"
case "$*" in
  'list -g --depth=0 --json prettier') printf '%s\n' '{"dependencies":{"prettier":{"version":"3.6.0"}}}' ;;
  'view prettier version --json') printf '%s\n' '"3.6.2"' ;;
  *) exit 97 ;;
esac
MOCK
  BEFORE_HOME=$(find "$TEST_HOME" -mindepth 1 -print | sort)
  BEFORE_TMP=$(find "$TEST_TMP" -mindepth 1 -print | sort)
  run_capture "$CLI" preview --layer npm-globals
  AFTER_HOME=$(find "$TEST_HOME" -mindepth 1 -print | sort)
  AFTER_TMP=$(find "$TEST_TMP" -mindepth 1 -print | sort)
  assert_eq "$CAPTURED_STATUS" 0 'provider-isolated npm preview exits zero'
  assert_eq "$AFTER_HOME" "$BEFORE_HOME" 'npm preview leaves the complete temporary HOME unchanged'
  assert_eq "$AFTER_TMP" "$BEFORE_TMP" 'npm preview leaves the complete outer temporary root unchanged'
  if find "$TEST_TMP" -maxdepth 1 -name 'mac-maintenance.runtime.*' -print | grep -q .; then fail 'provider runtime directories are removed'; else pass 'provider runtime directories are removed'; fi
}

case_preview_accepts_trailing_slash_tmpdir() {
  write_formula_config
  mock_brew_for_jq
  TMPDIR="$TEST_TMP///"
  export TMPDIR
  BEFORE_HOME=$(find "$TEST_HOME" -mindepth 1 -print | sort)
  run_capture "$CLI" preview --layer homebrew-formulae
  AFTER_HOME=$(find "$TEST_HOME" -mindepth 1 -print | sort)
  assert_eq "$CAPTURED_STATUS" 0 'preview accepts a macOS-style trailing-slash TMPDIR'
  assert_stdout_json 'trailing-slash TMPDIR preview emits JSON'
  assert_eq "$AFTER_HOME" "$BEFORE_HOME" 'trailing-slash TMPDIR preview leaves HOME unchanged'
  assert_not_exists "$TEST_STATE_DIR" 'trailing-slash TMPDIR preview writes no state'
  if find "$TEST_TMP" -maxdepth 1 -name 'mac-maintenance.runtime.*' -print | grep -q .; then fail 'trailing-slash TMPDIR runtime directories are removed'; else pass 'trailing-slash TMPDIR runtime directories are removed'; fi

  : > "$TEST_CALLS" || { fail 'TMPDIR boundary test resets provider calls'; return; }
  TMPDIR=////
  run_capture "$CLI" preview --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 1 'root TMPDIR is rejected after normalization'
  TMPDIR=''
  run_capture "$CLI" preview --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 1 'empty TMPDIR is rejected'
  TMPDIR="$TEST_TMP/../tmp"
  run_capture "$CLI" preview --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 1 'dot-segment TMPDIR is rejected'
  mkdir "$CASE_ROOT/symlink-target" || { fail 'TMPDIR boundary test creates symlink target'; return; }
  ln -s "$CASE_ROOT/symlink-target" "$CASE_ROOT/symlink-tmp" || { fail 'TMPDIR boundary test creates symlink'; return; }
  TMPDIR="$CASE_ROOT/symlink-tmp/"
  run_capture "$CLI" preview --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 1 'symlink TMPDIR is rejected after normalization'
  if [ -s "$TEST_CALLS" ]; then fail 'invalid TMPDIR values invoke no provider commands'; else pass 'invalid TMPDIR values invoke no provider commands'; fi
}

case_apply_confirmation() {
  write_formula_config
  mock_brew_for_jq
  run_capture "$CLI" apply --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 64 'apply without confirm exits 64'
  if [ -s "$TEST_CALLS" ]; then fail 'unconfirmed apply runs no layer'; else pass 'unconfirmed apply runs no layer'; fi

  run_capture "$CLI" apply --confirm
  assert_eq "$CAPTURED_STATUS" 64 'apply without layer exits 64'
}

case_homebrew_revision_and_apply_status() {
  write_formula_config
  mock_command brew <<'MOCK'
#!/bin/bash
printf '%s\t%s\t%s\n' "${HOMEBREW_NO_INSTALL_CLEANUP:-}" "${HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK:-}" "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case "$*" in
  'list --versions --formula jq') printf '%s\n' 'jq 1.7.1' ;;
  'info --json=v2 --formula jq') printf '%s\n' '{"formulae":[{"name":"jq","versions":{"stable":"1.7.1"},"revision":1,"installed":[{"version":"1.7.1"}],"outdated":true}]}' ;;
  'upgrade --formula jq') : ;;
  *) exit 97 ;;
esac
MOCK
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 1 'no-op formula upgrade reports an incomplete apply'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].installed')" 1.7.1 'formula re-query preserves installed revisionless version'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].available')" 1.7.1_1 'formula available version includes Homebrew revision'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" outdated 'no-op formula upgrade is not labeled applied'
  if awk -F "$(printf '\t')" '$1 != "1" || $2 != "1" { exit 1 }' "$TEST_CALLS"; then pass 'every brew command receives cleanup and dependent-sweep guards'; else fail 'every brew command receives cleanup and dependent-sweep guards'; fi
  assert_eq "$(grep -c 'upgrade --formula jq$' "$TEST_CALLS")" 1 'bounded formula apply invokes one upgrade'

  : > "$TEST_CALLS"
  run_capture "$CLI" preview --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 0 'revision-aware formula preview exits zero'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].available')" 1.7.1_1 'formula preview reports revision-aware available version'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" outdated 'Homebrew outdated data controls formula status'
  if awk -F "$(printf '\t')" '$1 != "1" || $2 != "1" { exit 1 }' "$TEST_CALLS"; then pass 'formula preview propagates both Homebrew guards'; else fail 'formula preview propagates both Homebrew guards'; fi
}

case_homebrew_missing_packages_report_metadata() {
  printf '%s\n' 'FORMULAE=missing-formula' 'CASKS=missing-cask' > "$TEST_CONFIG"
  mock_command brew <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case "$*" in
  'list --versions --formula missing-formula') exit 1 ;;
  'info --json=v2 --formula missing-formula') printf '%s\n' '{"formulae":[{"name":"missing-formula","versions":{"stable":"2.4.1"},"revision":2,"installed":[],"outdated":false}]}' ;;
  'list --versions --cask missing-cask') exit 1 ;;
  'info --json=v2 --cask missing-cask') printf '%s\n' '{"casks":[{"token":"missing-cask","version":"5.6.7","installed":[],"outdated":false}]}' ;;
  'upgrade --formula missing-formula'|'upgrade --cask missing-cask') exit 98 ;;
  *) exit 97 ;;
esac
MOCK
  run_capture "$CLI" preview --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 0 'missing formula preview exits zero'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].available')" 2.4.1_2 'missing formula preview reports revision-aware metadata'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" not-installed 'missing formula is distinguished from unavailable metadata'
  run_capture "$CLI" preview --summary --check --layer homebrew-formulae
  assert_eq "$CAPTURED_STATUS" 0 'missing package is not an update'
  assert_contains "$CAPTURED_STDOUT" '1 not installed' 'missing package counted separately'
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 0 'missing formula apply exits zero without installation'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" skipped-not-installed 'missing formula apply is skipped'
  run_capture "$CLI" preview --layer homebrew-casks
  assert_eq "$CAPTURED_STATUS" 0 'missing cask preview exits zero'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].available')" 5.6.7 'missing cask preview reports available metadata'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" not-installed 'missing cask is distinguished from unavailable metadata'
  run_capture "$CLI" apply --layer homebrew-casks --confirm
  assert_eq "$CAPTURED_STATUS" 0 'missing cask apply exits zero without installation'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" skipped-not-installed 'missing cask apply is skipped'
  if grep -q '^upgrade --' "$TEST_CALLS"; then fail 'missing Homebrew packages are never installed or upgraded'; else pass 'missing Homebrew packages are never installed or upgraded'; fi
}

case_apply_requires_explicit_config() {
  unset MAC_MAINTENANCE_CONFIG
  mock_brew_for_jq
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 64 'fresh-checkout apply without explicit config exits 64'
  assert_not_exists "$MAC_MAINTENANCE_LOCK_DIR" 'configless apply fails before lock acquisition'
  if [ -s "$TEST_CALLS" ]; then fail 'configless apply invokes no provider commands'; else pass 'configless apply invokes no provider commands'; fi
}

case_installed_default_config_not_apply_authorization() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'default-config test installs toolkit'
  assert_not_exists "$TEST_PREFIX/etc/mac-maintenance.conf" 'installer publishes no active configuration'
  unset MAC_MAINTENANCE_CONFIG
  mock_brew_for_jq
  run_capture "$TEST_PREFIX/bin/mac-maintenance" config --json
  assert_eq "$(jq -r .source "$TEST_STDOUT")" example 'installed CLI finds its example'
  run_capture "$TEST_PREFIX/bin/mac-maintenance" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 64 'untouched installed config cannot authorize apply'
  assert_not_exists "$MAC_MAINTENANCE_LOCK_DIR" 'untouched installed config fails before lock acquisition'
  if grep -q '^upgrade --formula ' "$TEST_CALLS"; then fail 'untouched installed config invokes no upgrades'; else pass 'untouched installed config invokes no upgrades'; fi
}

case_schedule_preview() {
  run_capture "$CLI" install-schedule --preview
  assert_eq "$CAPTURED_STATUS" 0 'schedule preview exits zero'
  assert_contains "$CAPTURED_STDOUT" "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" 'schedule preview prints destination'
  assert_not_exists "$TEST_LAUNCH_AGENTS" 'schedule preview writes nothing'
}

case_uninstall_preview() {
  mkdir -p "$TEST_PREFIX/share/mac-maintenance"
  {
    printf 'prefix\t%s\n' "$TEST_PREFIX"
    printf 'launch_agent\t%s\n' "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist"
    printf 'path\t%s\n' "$TEST_PREFIX/bin/mac-maintenance"
    printf 'path\t%s\n' "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"
  } > "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"
  mkdir -p "$TEST_PREFIX/bin"
  printf '%s\n' keep > "$TEST_PREFIX/bin/mac-maintenance"

  run_capture "$CLI" uninstall --preview
  assert_eq "$CAPTURED_STATUS" 0 'uninstall preview exits zero'
  assert_contains "$CAPTURED_STDOUT" "$TEST_PREFIX/bin/mac-maintenance" 'uninstall preview prints targets'
  assert_file_exists "$TEST_PREFIX/bin/mac-maintenance" 'uninstall preview removes nothing'
}

case_lock_contention() {
  write_formula_config
  mock_command brew <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.started" ]; then
  : > "$MAC_MAINTENANCE_TEST_CALLS.started"
  while [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.release" ]; do sleep 0.05; done
fi
case "$*" in
  'list --versions --formula jq') printf '%s\n' 'jq 1.7.0' ;;
  'info --json=v2 --formula jq') printf '%s\n' '{"formulae":[{"name":"jq","versions":{"stable":"1.7.1"}}]}' ;;
  'upgrade --formula jq') : ;;
  *) exit 97 ;;
esac
MOCK

  "$CLI" apply --layer homebrew-formulae --confirm > "$CASE_ROOT/first.out" 2> "$CASE_ROOT/first.err" &
  FIRST_PID=$!
  LOCK_WAIT=0
  while [ ! -e "$TEST_CALLS.started" ] && [ "$LOCK_WAIT" -lt 200 ]; do sleep 0.01; LOCK_WAIT=$((LOCK_WAIT + 1)); done
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 75 'second concurrent process exits 75'
  assert_eq "$(wc -l < "$TEST_CALLS" | tr -d ' ')" 1 'contending process exits before layer execution'
  : > "$TEST_CALLS.release"
  wait "$FIRST_PID"
}

case_lock_establishment_failure() {
  mock_command mkdir <<'MOCK'
#!/bin/bash
case ${1:-} in
  "$MAC_MAINTENANCE_LOCK_DIR") exit 0 ;;
  *) exec /bin/mkdir "$@" ;;
esac
MOCK
  run_capture "$CLI" preview
  assert_eq "$CAPTURED_STATUS" 1 'incomplete lock establishment aborts the run'
  if [ -s "$TEST_CALLS" ]; then fail 'lock establishment failure occurs before layer execution'; else pass 'lock establishment failure occurs before layer execution'; fi
}

case_lock_symlink_cannot_escape() {
  mkdir -p "$CASE_ROOT/outside-lock"
  printf '%s\n' keep > "$CASE_ROOT/outside-lock/pid"
  ln -s "$CASE_ROOT/outside-lock" "$MAC_MAINTENANCE_LOCK_DIR"
  run_capture "$CLI" preview
  assert_eq "$CAPTURED_STATUS" 75 'symlinked lock path is treated as contention'
  assert_eq "$(cat "$CASE_ROOT/outside-lock/pid")" keep 'symlinked lock path cannot remove an outside file'
  if [ -L "$MAC_MAINTENANCE_LOCK_DIR" ]; then pass 'symlinked lock path is not replaced or followed'; else fail 'symlinked lock path is not replaced or followed'; fi
}

case_lock_replacement_cleanup_safe() {
  write_formula_config
  mock_command brew <<'MOCK'
#!/bin/bash
if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.started" ]; then
  : > "$MAC_MAINTENANCE_TEST_CALLS.started"
  while [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.release" ]; do sleep 0.05; done
fi
case "$*" in
  'list --versions --formula jq') printf '%s\n' 'jq 1.7.0' ;;
  'info --json=v2 --formula jq') printf '%s\n' '{"formulae":[{"versions":{"stable":"1.7.1"}}]}' ;;
  *) exit 97 ;;
esac
MOCK
  mkdir -p "$CASE_ROOT/outside-replacement"
  printf '%s\n' keep > "$CASE_ROOT/outside-replacement/pid"
  "$CLI" preview --layer homebrew-formulae > "$CASE_ROOT/replacement.out" 2> "$CASE_ROOT/replacement.err" &
  REPLACEMENT_PID=$!
  LOCK_WAIT=0
  while [ ! -e "$TEST_CALLS.started" ] && [ "$LOCK_WAIT" -lt 200 ]; do sleep 0.01; LOCK_WAIT=$((LOCK_WAIT + 1)); done
  rmdir "$MAC_MAINTENANCE_LOCK_DIR"
  ln -s "$CASE_ROOT/outside-replacement" "$MAC_MAINTENANCE_LOCK_DIR"
  : > "$TEST_CALLS.release"
  wait "$REPLACEMENT_PID"
  assert_eq "$?" 0 'preview completes after its lock path is replaced'
  assert_eq "$(cat "$CASE_ROOT/outside-replacement/pid")" keep 'release cleanup cannot alter replacement-target data'
  if [ -L "$MAC_MAINTENANCE_LOCK_DIR" ]; then pass 'release cleanup preserves a replacement symlink'; else fail 'release cleanup preserves a replacement symlink'; fi
}

case_signal_terminates_after_lock_cleanup() {
  write_formula_config
  mock_command brew <<'MOCK'
#!/bin/bash
trap '' HUP INT TERM
printf '%s\n' "$$" > "$MAC_MAINTENANCE_TEST_CALLS.provider-pid"
if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.started" ]; then
  : > "$MAC_MAINTENANCE_TEST_CALLS.started"
  while [ -e "$MAC_MAINTENANCE_LOCK_DIR" ] && [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.release" ]; do sleep 0.05; done
  if [ ! -e "$MAC_MAINTENANCE_LOCK_DIR" ]; then
    : > "$MAC_MAINTENANCE_TEST_CALLS.mutation-after-lock-release"
  fi
  while [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.release" ]; do sleep 0.05; done
fi
case "$*" in
  'list --versions --formula jq') printf '%s\n' 'jq 1.7.0' ;;
  'info --json=v2 --formula jq') printf '%s\n' '{"formulae":[{"versions":{"stable":"1.7.1"}}]}' ;;
  *) exit 97 ;;
esac
MOCK
  "$CLI" preview --layer homebrew-formulae > "$CASE_ROOT/signal.out" 2> "$CASE_ROOT/signal.err" &
  SIGNAL_PID=$!
  LOCK_WAIT=0
  while [ ! -e "$TEST_CALLS.started" ] && [ "$LOCK_WAIT" -lt 200 ]; do sleep 0.01; LOCK_WAIT=$((LOCK_WAIT + 1)); done
  kill -TERM "$SIGNAL_PID"
  SIGNAL_WAIT=0
  while kill -0 "$SIGNAL_PID" 2>/dev/null && [ "$SIGNAL_WAIT" -lt 100 ]; do sleep 0.01; SIGNAL_WAIT=$((SIGNAL_WAIT + 1)); done
  if kill -0 "$SIGNAL_PID" 2>/dev/null; then
    fail 'TERM interrupts a blocked provider promptly'
    : > "$TEST_CALLS.release"
  else
    pass 'TERM interrupts a blocked provider promptly'
  fi
  wait "$SIGNAL_PID"
  assert_eq "$?" 143 'TERM exits with a nonzero signal status after cleanup'
  PROVIDER_PID=$(cat "$TEST_CALLS.provider-pid") || { fail 'TERM test reads provider pid'; return; }
  PROVIDER_WAIT=0
  while kill -0 "$PROVIDER_PID" 2>/dev/null && [ "$PROVIDER_WAIT" -lt 100 ]; do sleep 0.01; PROVIDER_WAIT=$((PROVIDER_WAIT + 1)); done
  if kill -0 "$PROVIDER_PID" 2>/dev/null; then
    fail 'TERM leaves no provider descendant running'
    kill -KILL "$PROVIDER_PID" 2>/dev/null || true
  else
    pass 'TERM leaves no provider descendant running'
  fi
  assert_not_exists "$TEST_CALLS.mutation-after-lock-release" 'TERM permits no provider mutation after lock release'
  assert_not_exists "$MAC_MAINTENANCE_LOCK_DIR" 'TERM releases the owned lock before exit'
  if find "$TEST_TMP" -maxdepth 1 -name 'mac-maintenance.runtime.*' -print | grep -q .; then fail 'TERM removes provider runtime directories'; else pass 'TERM removes provider runtime directories'; fi
}

case_interrupt_terminates_after_lock_cleanup() {
  write_formula_config
  mock_command brew <<'MOCK'
#!/bin/bash
if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.started" ]; then
  : > "$MAC_MAINTENANCE_TEST_CALLS.started"
  while [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.release" ]; do sleep 0.05; done
fi
case "$*" in
  'list --versions --formula jq') printf '%s\n' 'jq 1.7.0' ;;
  'info --json=v2 --formula jq') printf '%s\n' '{"formulae":[{"versions":{"stable":"1.7.1"}}]}' ;;
  *) exit 97 ;;
esac
MOCK
  set -m
  "$CLI" preview --layer homebrew-formulae > "$CASE_ROOT/interrupt.out" 2> "$CASE_ROOT/interrupt.err" &
  INTERRUPT_PID=$!
  set +m
  LOCK_WAIT=0
  while [ ! -e "$TEST_CALLS.started" ] && [ "$LOCK_WAIT" -lt 200 ]; do sleep 0.01; LOCK_WAIT=$((LOCK_WAIT + 1)); done
  kill -INT "$INTERRUPT_PID"
  INTERRUPT_WAIT=0
  while kill -0 "$INTERRUPT_PID" 2>/dev/null && [ "$INTERRUPT_WAIT" -lt 100 ]; do sleep 0.01; INTERRUPT_WAIT=$((INTERRUPT_WAIT + 1)); done
  if kill -0 "$INTERRUPT_PID" 2>/dev/null; then
    fail 'INT interrupts a blocked provider promptly'
    : > "$TEST_CALLS.release"
  else
    pass 'INT interrupts a blocked provider promptly'
  fi
  wait "$INTERRUPT_PID"
  assert_eq "$?" 130 'INT exits with a nonzero signal status after cleanup'
  assert_not_exists "$MAC_MAINTENANCE_LOCK_DIR" 'INT releases the owned lock before exit'
  if find "$TEST_TMP" -maxdepth 1 -name 'mac-maintenance.runtime.*' -print | grep -q .; then fail 'INT removes provider runtime directories'; else pass 'INT removes provider runtime directories'; fi
}

case_missing_layer_catalog_fails_closed() {
  MAC_MAINTENANCE_LAYER_CATALOG="$CASE_ROOT/missing-layers.tsv"
  export MAC_MAINTENANCE_LAYER_CATALOG
  run_capture "$CLI" preview
  unset MAC_MAINTENANCE_LAYER_CATALOG
  assert_eq "$CAPTURED_STATUS" 1 'missing layer catalog fails the default preview'
  assert_contains "$CAPTURED_STDERR" 'layer catalog' 'missing catalog reports its failure'
}

case_installer_catalog_validation() {
  local catalog="$CASE_ROOT/test-layers.tsv"

  MAC_MAINTENANCE_LAYER_CATALOG="$CASE_ROOT/missing-layers.tsv"
  export MAC_MAINTENANCE_LAYER_CATALOG
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --preview
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects a missing source catalog'

  : > "$catalog"
  MAC_MAINTENANCE_LAYER_CATALOG=$catalog
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --preview
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects an empty source catalog'

  chmod 0000 "$catalog"
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --preview
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects an unreadable source catalog'
  chmod 0600 "$catalog"

  printf '%s\n' 'homebrew-formulae-only-one-field' > "$catalog"
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --preview
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects malformed catalog rows'

  {
    printf '%s\t%s\t%s\n' homebrew-formulae FORMULAE 10-homebrew-formulae.sh
    printf '%s\t%s\t%s\n' homebrew-formulae CASKS 20-homebrew-casks.sh
  } > "$catalog"
  if awk -F "$(printf '\t')" 'NF != 3 { exit 1 } END { exit NR != 2 }' "$catalog"; then pass 'duplicate catalog fixture uses real tab-separated fields'; else fail 'duplicate catalog fixture uses real tab-separated fields'; fi
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --preview
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects duplicate catalog layer names'

  {
    printf '%s\t%s\t%s\n' homebrew-formulae FORMULAE 10-homebrew-formulae.sh
    printf '%s\t%s\t%s\n' homebrew-casks FORMULAE 20-homebrew-casks.sh
  } > "$catalog"
  run_capture "$CLI" config
  assert_eq "$CAPTURED_STATUS" 1 'two layers cannot consume the same configuration key'

  printf '%s\t%s\t%s\n' homebrew-formulae FORMULAE missing-layer.sh > "$catalog"
  if awk -F "$(printf '\t')" 'NF == 3 { found=1 } END { exit !found }' "$catalog"; then pass 'missing-script catalog fixture uses real tab-separated fields'; else fail 'missing-script catalog fixture uses real tab-separated fields'; fi
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --preview
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects a missing or non-executable layer script'

  printf '%s\t%s\t%s\n' different-name FORMULAE 10-homebrew-formulae.sh > "$catalog"
  if awk -F "$(printf '\t')" 'NF == 3 { found=1 } END { exit !found }' "$catalog"; then pass 'identity-drift catalog fixture uses real tab-separated fields'; else fail 'identity-drift catalog fixture uses real tab-separated fields'; fi
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --preview
  unset MAC_MAINTENANCE_LAYER_CATALOG
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects catalog-to-script identity drift'
  assert_not_exists "$TEST_PREFIX" 'invalid source catalogs cause no install mutation'
}

case_unknown_layer_before_lock() {
  mkdir -p "$MAC_MAINTENANCE_LOCK_DIR"
  printf '%s\n' "$$" > "$MAC_MAINTENANCE_LOCK_DIR/pid"
  run_capture "$CLI" preview --layer does-not-exist
  assert_eq "$CAPTURED_STATUS" 64 'unknown layer exits 64 even when lock is occupied'
  assert_contains "$CAPTURED_STDERR" 'unknown layer' 'unknown layer reports usage error'
}

case_config_bounded_apply_and_json() {
  printf '%s\n' 'FORMULAE=jq' > "$TEST_CONFIG"
  mock_brew_for_jq
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 0 'confirmed bounded apply exits zero'
  assert_stdout_json 'apply emits valid JSON'
  assert_eq "$(grep -c '^upgrade --formula jq$' "$TEST_CALLS")" 1 'apply mutates only configured formula'
  if grep -q 'unselected-package' "$TEST_CALLS"; then fail 'apply excludes unconfigured packages'; else pass 'apply excludes unconfigured packages'; fi
  RESULT_FILE="$TEST_STATE_DIR/results/homebrew-formulae.json"
  assert_valid_json "$RESULT_FILE" 'stored result is valid JSON'
  if find "$TEST_STATE_DIR" -name '*.tmp.*' -print | grep -q .; then fail 'atomic result write leaves no temp file'; else pass 'atomic result write leaves no temp file'; fi
}

case_atomic_result_refuses_symlink_absorption() {
  mkdir "$CASE_ROOT/outside" || { fail 'result symlink test creates outside directory'; return; }
  printf '%s\n' 'FORMULAE=jq' > "$TEST_CONFIG"
  mock_brew_for_jq
  MAC_MAINTENANCE_TEST_OUTSIDE="$CASE_ROOT/outside"
  export MAC_MAINTENANCE_TEST_OUTSIDE
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$destination" in
  */results/homebrew-formulae.json)
    /bin/ln -s "$MAC_MAINTENANCE_TEST_OUTSIDE" "$destination"
    exec /bin/ln "$@"
    ;;
esac
exec /bin/ln "$@"
MOCK
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$target" in
  */results/homebrew-formulae.json/.homebrew-formulae.json.tmp.*)
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.result-nested-cleanup-failed" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.result-nested-cleanup-failed"
      exit 93
    fi
    ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 1 'atomic result rejects destination symlink race'
  if find "$CASE_ROOT/outside" -type f -print | grep -q .; then fail 'atomic result publication never follows symlink outside state root'; else pass 'atomic result publication never follows symlink outside state root'; fi
  if [ -L "$TEST_STATE_DIR/results/homebrew-formulae.json" ]; then pass 'atomic result preserves foreign destination symlink'; else fail 'atomic result preserves foreign destination symlink'; fi
}

case_atomic_result_revalidates_after_temp_unlink() {
  printf '%s\n' 'FORMULAE=jq' > "$TEST_CONFIG"
  mock_brew_for_jq
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$PWD/$target" in
  */results/.homebrew-formulae.json.tmp.*)
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.result-replaced" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.result-replaced"
      /bin/rm -f "$PWD/homebrew-formulae.json"
      printf '%s\n' foreign-result > "$PWD/homebrew-formulae.json"
    fi
    ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 1 'atomic result rejects replacement during temp unlink'
  assert_eq "$(cat "$TEST_STATE_DIR/results/homebrew-formulae.json")" foreign-result 'atomic result preserves foreign replacement'
  if printf '%s\n' "$CAPTURED_STDOUT" | grep -q '"mode":"apply"'; then fail 'failed atomic publication reports no successful apply result'; else pass 'failed atomic publication reports no successful apply result'; fi
}

case_atomic_result_revalidates_after_replace() {
  printf '%s\n' 'FORMULAE=jq' > "$TEST_CONFIG"
  mock_brew_for_jq
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 0 'result replacement test creates initial result'
  mock_command mv <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
/bin/mv "$@" || exit $?
case "$destination" in
  */results/homebrew-formulae.json)
    /bin/rm -f "$destination"
    printf '%s\n' foreign-replacement > "$destination"
    ;;
esac
MOCK
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 1 'atomic result rejects replacement after atomic move'
  assert_eq "$(cat "$TEST_STATE_DIR/results/homebrew-formulae.json")" foreign-replacement 'atomic result preserves foreign post-move replacement'
  if printf '%s\n' "$CAPTURED_STDOUT" | grep -q '"mode":"apply"'; then fail 'failed result replacement reports no successful apply result'; else pass 'failed result replacement reports no successful apply result'; fi
}

case_empty_apply_rejected() {
  run_capture "$CLI" apply --layer npm-globals --confirm
  assert_eq "$CAPTURED_STATUS" 64 'empty configured target set exits 64'
  assert_not_exists "$TEST_STATE_DIR" 'empty apply fails before lock and state creation'
}

case_wildcard_target_rejected() {
  printf '%s\n' 'FORMULAE=*' > "$TEST_CONFIG"
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 64 'wildcard target exits 64'
  assert_not_exists "$TEST_STATE_DIR" 'wildcard target fails before state creation'
  assert_not_exists "$MAC_MAINTENANCE_LOCK_DIR" 'wildcard target fails before lock acquisition'
}

case_option_target_rejected() {
  printf '%s\n' 'FORMULAE=--force' > "$TEST_CONFIG"
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 64 'option-like target exits 64'
  assert_not_exists "$MAC_MAINTENANCE_LOCK_DIR" 'option-like target fails before lock acquisition'
}

case_install_boundaries_and_manifest() {
  mkdir -p "$CASE_ROOT/outside"
  printf '%s\n' untouched > "$CASE_ROOT/outside/keep"
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'confirmed install exits zero'
  assert_file_exists "$TEST_PREFIX/bin/mac-maintenance" 'install writes CLI below selected prefix'
  assert_file_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'install records ownership manifest'
  assert_not_exists "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" 'base install does not install a schedule'
  if grep -Fq "path${TAB:-$(printf '\t')}$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"; then
    fail 'base manifest excludes an uninstalled schedule'
  else
    pass 'base manifest excludes an uninstalled schedule'
  fi
  assert_file_exists "$CASE_ROOT/outside/keep" 'install leaves unrelated paths untouched'

  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 0 'separate confirmed schedule installation exits zero'
  assert_file_exists "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" 'schedule command writes only selected LaunchAgents destination'
  if grep -Fq "path${TAB:-$(printf '\t')}$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"; then
    pass 'successful schedule installation records ownership'
  else
    fail 'successful schedule installation records ownership'
  fi

  mkdir -p "$TEST_PREFIX"
  printf '%s\n' unowned > "$TEST_PREFIX/unowned.txt"
  run_capture "$UNINSTALLER" --prefix "$TEST_PREFIX" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'confirmed uninstall exits zero'
  assert_not_exists "$TEST_PREFIX/bin/mac-maintenance" 'uninstall removes manifest-owned CLI'
  assert_not_exists "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" 'uninstall removes manifest-owned schedule'
  assert_file_exists "$TEST_PREFIX/unowned.txt" 'uninstall preserves unowned prefix content'
  assert_file_exists "$CASE_ROOT/outside/keep" 'uninstall leaves unrelated paths untouched'
}

case_schedule_override_prevalidated() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'schedule override test installs toolkit'
  CHANGED_LAUNCH_AGENTS="$TEST_HOME/Changed/LaunchAgents"
  MAC_MAINTENANCE_LAUNCH_AGENTS_DIR=$CHANGED_LAUNCH_AGENTS
  export MAC_MAINTENANCE_LAUNCH_AGENTS_DIR
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 64 'changed LaunchAgents override is rejected before publication'
  assert_not_exists "$CHANGED_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" 'rejected schedule override leaves no unrecorded plist'
}

case_provider_status_failures_forbid_apply() {
  printf '%s\n' 'FORMULAE=jq' > "$TEST_CONFIG"
  mock_command brew <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case "$*" in
  'list --versions --formula jq') printf '%s\n' 'jq 1.7.0'; exit 41 ;;
  'info --json=v2 --formula jq') printf '%s\n' '{"formulae":[{"versions":{"stable":"1.7.1"}}]}'; exit 42 ;;
  'upgrade --formula jq') exit 99 ;;
  *) exit 97 ;;
esac
MOCK
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 0 'formula metadata command failure is report-only'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" unavailable 'formula command failure reports unavailable'
  if grep -q '^upgrade --formula jq$' "$TEST_CALLS"; then fail 'formula command failure forbids mutation'; else pass 'formula command failure forbids mutation'; fi

  : > "$TEST_CALLS"
  printf '%s\n' 'CASKS=example-app' > "$TEST_CONFIG"
  mock_command brew <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case "$*" in
  'list --versions --cask example-app') printf '%s\n' 'example-app 2.0'; exit 41 ;;
  'info --json=v2 --cask example-app') printf '%s\n' '{"casks":[{"version":"2.1"}]}'; exit 42 ;;
  'upgrade --cask example-app') exit 99 ;;
  *) exit 97 ;;
esac
MOCK
  run_capture "$CLI" apply --layer homebrew-casks --confirm
  assert_eq "$CAPTURED_STATUS" 0 'cask metadata command failure is report-only'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" unavailable 'cask command failure reports unavailable'
  if grep -q '^upgrade --cask example-app$' "$TEST_CALLS"; then fail 'cask command failure forbids mutation'; else pass 'cask command failure forbids mutation'; fi

  : > "$TEST_CALLS"
  printf '%s\n' 'NPM_GLOBALS=prettier' > "$TEST_CONFIG"
  mock_command npm <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case "$*" in
  'list -g --depth=0 --json prettier') printf '%s\n' '{"dependencies":{"prettier":{"version":"3.6.0"}}}'; exit 41 ;;
  'view prettier version --json') printf '%s\n' '"3.6.2"'; exit 42 ;;
  'install -g prettier@3.6.2') exit 99 ;;
  *) exit 97 ;;
esac
MOCK
  run_capture "$CLI" apply --layer npm-globals --confirm
  assert_eq "$CAPTURED_STATUS" 0 'npm metadata command failure is report-only'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" unavailable 'npm command failure reports unavailable'
  if grep -q '^install -g ' "$TEST_CALLS"; then fail 'npm command failure forbids mutation'; else pass 'npm command failure forbids mutation'; fi

  : > "$TEST_CALLS"
  printf '%s\n' 'UV_TOOLS=ruff' > "$TEST_CONFIG"
  mock_command uv <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case "$*" in
  'tool list') printf '%s\n' 'ruff v0.12.0'; exit 41 ;;
  'tool upgrade ruff') exit 99 ;;
  *) exit 97 ;;
esac
MOCK
  mock_command curl <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
printf '%s\n' '{"info":{"version":"0.13.0"}}'
exit 42
MOCK
  run_capture "$CLI" apply --layer uv-tools --confirm
  assert_eq "$CAPTURED_STATUS" 0 'uv metadata command failure is report-only'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].status')" unavailable 'uv command failure reports unavailable'
  if grep -q '^tool upgrade ruff$' "$TEST_CALLS"; then fail 'uv command failure forbids mutation'; else pass 'uv command failure forbids mutation'; fi
}

case_symlinked_parent_boundaries() {
  mkdir -p "$TEST_PREFIX" "$CASE_ROOT/outside-install"
  ln -s "$CASE_ROOT/outside-install" "$TEST_PREFIX/bin"
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects a symlinked parent below the prefix'
  assert_not_exists "$CASE_ROOT/outside-install/mac-maintenance" 'installer symlink boundary writes nothing outside the prefix'

  rm -f "$TEST_PREFIX/bin"
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'symlink boundary test installs a clean toolkit'

  mkdir -p "$CASE_ROOT/outside-schedule"
  mkdir -p "$(dirname "$TEST_LAUNCH_AGENTS")"
  ln -s "$CASE_ROOT/outside-schedule" "$TEST_LAUNCH_AGENTS"
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 64 'schedule install rejects a symlinked LaunchAgents root'
  assert_not_exists "$CASE_ROOT/outside-schedule/com.foundationoperations.mac-maintenance.weekly.plist" 'schedule symlink boundary writes nothing outside LaunchAgents'

  write_formula_config
  mock_brew_for_jq
  mkdir -p "$TEST_STATE_DIR" "$CASE_ROOT/outside-state"
  ln -s "$CASE_ROOT/outside-state" "$TEST_STATE_DIR/results"
  run_capture "$TEST_PREFIX/bin/mac-maintenance" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 64 'apply rejects a symlinked state child before layer execution'
  if grep -q '^upgrade --formula jq$' "$TEST_CALLS"; then fail 'state symlink rejection occurs before package mutation'; else pass 'state symlink rejection occurs before package mutation'; fi
  assert_not_exists "$CASE_ROOT/outside-state/homebrew-formulae.json" 'state symlink boundary writes no result outside state root'

  rm -f "$TEST_LAUNCH_AGENTS"
  mv "$TEST_PREFIX/bin" "$TEST_PREFIX/bin-owned"
  mkdir -p "$CASE_ROOT/outside-remove"
  printf '%s\n' keep > "$CASE_ROOT/outside-remove/mac-maintenance"
  ln -s "$CASE_ROOT/outside-remove" "$TEST_PREFIX/bin"
  run_capture "$CLI" uninstall --confirm
  assert_eq "$CAPTURED_STATUS" 64 'uninstall rejects a symlinked manifest parent'
  assert_eq "$(cat "$CASE_ROOT/outside-remove/mac-maintenance")" keep 'uninstall symlink boundary preserves outside content'
}

case_directory_target_publication() {
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */bin/mac-maintenance)
    mkdir -p "$destination"
    exec /bin/ln "$@"
    ;;
esac
exec /bin/ln "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'installer fails when the final target becomes a directory'
  if find "$TEST_PREFIX/bin/mac-maintenance" -type f -print 2>/dev/null | grep -q .; then
    fail 'directory-target race publishes no nested temporary file'
  else
    pass 'directory-target race publishes no nested temporary file'
  fi
}

case_directory_target_result_replace() {
  write_formula_config
  mock_brew_for_jq
  mkdir -p "$TEST_STATE_DIR/results"
  printf '%s\n' '{}' > "$TEST_STATE_DIR/results/homebrew-formulae.json"
  mock_command mv <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case $destination in
  */results/homebrew-formulae.json)
    /bin/rm -f "$destination"
    /bin/mkdir "$destination"
    exec /bin/mv "$@"
    ;;
esac
exec /bin/mv "$@"
MOCK
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 1 'result replacement fails when its final target becomes a directory'
  if find "$TEST_STATE_DIR/results/homebrew-formulae.json" -type f -print 2>/dev/null | grep -q .; then
    fail 'result directory-target race leaves no nested temporary file'
  else
    pass 'result directory-target race leaves no nested temporary file'
  fi
}

case_malformed_metadata_fails_closed() {
  write_formula_config
  mock_command brew <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
case "$*" in
  'list --versions --formula jq') printf '%s\n' 'jq 1.7.0' ;;
  'info --json=v2 --formula jq') printf '%s\n' '{not-json' ;;
  'upgrade --formula jq') exit 99 ;;
  *) exit 97 ;;
esac
MOCK
  run_capture "$CLI" apply --layer homebrew-formulae --confirm
  assert_eq "$CAPTURED_STATUS" 0 'malformed metadata is reported without an apply failure'
  assert_stdout_json 'malformed metadata still produces valid result JSON'
  assert_eq "$(printf '%s\n' "$CAPTURED_STDOUT" | jq -r '.items[0].available')" unavailable 'malformed metadata is fail-closed as unavailable'
  if grep -q '^upgrade --formula jq$' "$TEST_CALLS"; then fail 'malformed metadata never permits apply'; else pass 'malformed metadata never permits apply'; fi
}

case_failed_install_rolls_back_copy() {
  mock_command chmod <<'MOCK'
#!/bin/bash
exit 91
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'install reports a permission-setting failure'
  assert_not_exists "$TEST_PREFIX/bin/mac-maintenance" 'failed install removes its copied file'
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'failed install writes no ownership manifest'
}

case_failed_manifest_mode_rolls_back_install() {
  mock_command chmod <<'MOCK'
#!/bin/bash
case "${2:-}" in
  *install-manifest.tsv.tmp.*) exit 94 ;;
esac
exec /bin/chmod "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'install reports a manifest permission-setting failure'
  assert_not_exists "$TEST_PREFIX/bin/mac-maintenance" 'manifest failure rolls back installed files'
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'manifest failure publishes no manifest'
}

case_installer_signal_rolls_back_transaction() {
  mock_command cp <<'MOCK'
#!/bin/bash
count=0
[ ! -f "$MAC_MAINTENANCE_TEST_CALLS.copy-count" ] || count=$(cat "$MAC_MAINTENANCE_TEST_CALLS.copy-count")
count=$((count + 1))
printf '%s\n' "$count" > "$MAC_MAINTENANCE_TEST_CALLS.copy-count"
if [ "$count" -eq 2 ]; then
  printf '%s\n' "$$" > "$MAC_MAINTENANCE_TEST_CALLS.copy-pid"
  : > "$MAC_MAINTENANCE_TEST_CALLS.copy-started"
  while [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.copy-release" ]; do sleep 0.05; done
fi
exec /bin/cp "$@"
MOCK
  "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm > "$CASE_ROOT/install-signal.out" 2> "$CASE_ROOT/install-signal.err" &
  INSTALL_PID=$!
  INSTALL_WAIT=0
  while [ ! -e "$TEST_CALLS.copy-started" ] && [ "$INSTALL_WAIT" -lt 200 ]; do sleep 0.01; INSTALL_WAIT=$((INSTALL_WAIT + 1)); done
  kill -TERM "$INSTALL_PID"
  SIGNAL_WAIT=0
  while kill -0 "$INSTALL_PID" 2>/dev/null && [ "$SIGNAL_WAIT" -lt 100 ]; do sleep 0.01; SIGNAL_WAIT=$((SIGNAL_WAIT + 1)); done
  if kill -0 "$INSTALL_PID" 2>/dev/null; then fail 'TERM interrupts installer copy promptly'; else pass 'TERM interrupts installer copy promptly'; fi
  : > "$TEST_CALLS.copy-release"
  wait "$INSTALL_PID"
  assert_eq "$?" 143 'interrupted installer exits 143'
  COPY_PID=$(cat "$TEST_CALLS.copy-pid") || { fail 'installer signal test reads copy pid'; return; }
  COPY_WAIT=0
  while kill -0 "$COPY_PID" 2>/dev/null && [ "$COPY_WAIT" -lt 100 ]; do sleep 0.01; COPY_WAIT=$((COPY_WAIT + 1)); done
  if kill -0 "$COPY_PID" 2>/dev/null; then fail 'interrupted installer leaves no copy process'; kill -KILL "$COPY_PID" 2>/dev/null || true; else pass 'interrupted installer leaves no copy process'; fi
  if find "$TEST_PREFIX" -type f -print 2>/dev/null | grep -q .; then fail 'interrupted installer rolls back all files'; else pass 'interrupted installer rolls back all files'; fi
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'interrupted installer publishes no manifest'

  unlink "$TEST_BIN/cp" || { fail 'installer signal test removes copy mock'; return; }
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'installer retry succeeds after catchable interruption'
  assert_file_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'installer retry publishes manifest'
}

case_installer_rollback_rejects_swapped_parent() {
  mock_command cp <<'MOCK'
#!/bin/bash
count=0
[ ! -f "$MAC_MAINTENANCE_TEST_CALLS.copy-count" ] || count=$(cat "$MAC_MAINTENANCE_TEST_CALLS.copy-count")
count=$((count + 1))
printf '%s\n' "$count" > "$MAC_MAINTENANCE_TEST_CALLS.copy-count"
if [ "$count" -eq 2 ]; then
  printf '%s\n' "$$" > "$MAC_MAINTENANCE_TEST_CALLS.copy-pid"
  : > "$MAC_MAINTENANCE_TEST_CALLS.copy-started"
  while [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.copy-release" ]; do sleep 0.05; done
fi
exec /bin/cp "$@"
MOCK
  "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm > "$CASE_ROOT/install-race.out" 2> "$CASE_ROOT/install-race.err" &
  INSTALL_PID=$!
  INSTALL_WAIT=0
  while [ ! -e "$TEST_CALLS.copy-started" ] && [ "$INSTALL_WAIT" -lt 200 ]; do sleep 0.01; INSTALL_WAIT=$((INSTALL_WAIT + 1)); done
  [ -e "$TEST_CALLS.copy-started" ] || { fail 'rollback race reaches second copy'; kill -TERM "$INSTALL_PID" 2>/dev/null || true; return; }
  mv "$TEST_PREFIX/bin" "$TEST_PREFIX/bin-owned" || { fail 'rollback race preserves owned parent'; kill -TERM "$INSTALL_PID" 2>/dev/null || true; return; }
  mkdir "$CASE_ROOT/outside" || { fail 'rollback race creates outside directory'; kill -TERM "$INSTALL_PID" 2>/dev/null || true; return; }
  printf '%s\n' sentinel > "$CASE_ROOT/outside/mac-maintenance" || { fail 'rollback race creates outside sentinel'; kill -TERM "$INSTALL_PID" 2>/dev/null || true; return; }
  ln -s "$CASE_ROOT/outside" "$TEST_PREFIX/bin" || { fail 'rollback race swaps parent for symlink'; kill -TERM "$INSTALL_PID" 2>/dev/null || true; return; }
  kill -TERM "$INSTALL_PID"
  : > "$TEST_CALLS.copy-release"
  wait "$INSTALL_PID"
  assert_eq "$?" 143 'installer reports interrupted transaction after parent swap'
  assert_file_exists "$CASE_ROOT/outside/mac-maintenance" 'rollback never follows swapped parent to outside sentinel'
  assert_file_exists "$TEST_PREFIX/bin-owned/mac-maintenance" 'unsafe rollback retains installed evidence'
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'unsafe interrupted rollback publishes no manifest'
}

case_installer_publication_binds_validated_parent() {
  mkdir "$CASE_ROOT/outside" || { fail 'installer publication race creates outside directory'; return; }
  mock_command mktemp <<'MOCK'
#!/bin/bash
if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.parent-swapped" ]; then
  : > "$MAC_MAINTENANCE_TEST_CALLS.parent-swapped"
  /bin/mv "$MAC_MAINTENANCE_INSTALL_PREFIX/bin" "$MAC_MAINTENANCE_INSTALL_PREFIX/bin-owned"
  /bin/ln -s "$MAC_MAINTENANCE_TEST_OUTSIDE" "$MAC_MAINTENANCE_INSTALL_PREFIX/bin"
fi
exec /usr/bin/mktemp "$@"
MOCK
  MAC_MAINTENANCE_TEST_OUTSIDE="$CASE_ROOT/outside"
  export MAC_MAINTENANCE_TEST_OUTSIDE
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects a parent swap during temporary-file creation'
  assert_not_exists "$CASE_ROOT/outside/mac-maintenance" 'installer never publishes through swapped parent'
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'failed bound publication commits no manifest'
}

case_installer_conflicting_file_survives_interrupt() {
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */prefix/bin/mac-maintenance)
    printf '%s\n' foreign-sentinel > "$destination"
    : > "$MAC_MAINTENANCE_TEST_CALLS.conflict-started"
    while [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.conflict-release" ]; do sleep 0.05; done
    exit 1
    ;;
esac
exec /bin/ln "$@"
MOCK
  "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm > "$CASE_ROOT/file-conflict.out" 2> "$CASE_ROOT/file-conflict.err" &
  INSTALL_PID=$!
  INSTALL_WAIT=0
  while [ ! -e "$TEST_CALLS.conflict-started" ] && [ "$INSTALL_WAIT" -lt 200 ]; do sleep 0.01; INSTALL_WAIT=$((INSTALL_WAIT + 1)); done
  [ -e "$TEST_CALLS.conflict-started" ] || { fail 'ordinary publication conflict reaches ownership handoff'; kill -TERM "$INSTALL_PID" 2>/dev/null || true; return; }
  kill -TERM "$INSTALL_PID"
  : > "$TEST_CALLS.conflict-release"
  wait "$INSTALL_PID"
  assert_eq "$?" 143 'ordinary publication conflict preserves TERM status'
  assert_eq "$(cat "$TEST_PREFIX/bin/mac-maintenance")" foreign-sentinel 'rollback preserves concurrently published ordinary file'
  if find "$TEST_PREFIX" -type f ! -path "$TEST_PREFIX/bin/mac-maintenance" -print | grep -q .; then fail 'ordinary conflict rollback removes transaction-owned outputs'; else pass 'ordinary conflict rollback removes transaction-owned outputs'; fi
  if find "$TEST_PREFIX" -name '.*.tmp.*' -print | grep -q .; then fail 'ordinary conflict rollback removes transaction temporary files'; else pass 'ordinary conflict rollback removes transaction temporary files'; fi
  unlink "$TEST_BIN/ln" || { fail 'ordinary conflict test removes ln mock'; return; }
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 64 'retry honestly refuses conflicting ordinary destination'
  assert_eq "$(cat "$TEST_PREFIX/bin/mac-maintenance")" foreign-sentinel 'retry preserves conflicting ordinary file'
}

case_installer_conflicting_manifest_survives_interrupt() {
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */prefix/share/mac-maintenance/install-manifest.tsv)
    printf '%s\n' foreign-manifest > "$destination"
    : > "$MAC_MAINTENANCE_TEST_CALLS.conflict-started"
    while [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.conflict-release" ]; do sleep 0.05; done
    exit 1
    ;;
esac
exec /bin/ln "$@"
MOCK
  "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm > "$CASE_ROOT/manifest-conflict.out" 2> "$CASE_ROOT/manifest-conflict.err" &
  INSTALL_PID=$!
  INSTALL_WAIT=0
  while [ ! -e "$TEST_CALLS.conflict-started" ] && [ "$INSTALL_WAIT" -lt 400 ]; do sleep 0.01; INSTALL_WAIT=$((INSTALL_WAIT + 1)); done
  [ -e "$TEST_CALLS.conflict-started" ] || { fail 'manifest publication conflict reaches ownership handoff'; kill -TERM "$INSTALL_PID" 2>/dev/null || true; return; }
  kill -TERM "$INSTALL_PID"
  : > "$TEST_CALLS.conflict-release"
  wait "$INSTALL_PID"
  assert_eq "$?" 143 'manifest publication conflict preserves TERM status'
  assert_eq "$(cat "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv")" foreign-manifest 'rollback preserves concurrently published manifest file'
  if find "$TEST_PREFIX" -type f ! -path "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" -print | grep -q .; then fail 'manifest conflict rollback removes transaction-owned outputs'; else pass 'manifest conflict rollback removes transaction-owned outputs'; fi
  if find "$TEST_PREFIX" -name '.*.tmp.*' -print | grep -q .; then fail 'manifest conflict rollback removes transaction temporary files'; else pass 'manifest conflict rollback removes transaction temporary files'; fi
  unlink "$TEST_BIN/ln" || { fail 'manifest conflict test removes ln mock'; return; }
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 64 'retry honestly refuses conflicting manifest destination'
  assert_eq "$(cat "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv")" foreign-manifest 'retry preserves conflicting manifest file'
}

case_installer_retains_unidentified_temporary_file() {
  mock_command ls <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$target" in
  .mac-maintenance.tmp.*)
    printf '%s\n' foreign-temp-evidence > "$target"
    exit 91
    ;;
esac
exec /bin/ls "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'installer fails closed when ordinary temp identity is unavailable'
  TEMP_EVIDENCE=$(find "$TEST_PREFIX/bin" -type f -name '.mac-maintenance.tmp.*' -print | head -n 1)
  if [ -n "$TEMP_EVIDENCE" ]; then pass 'unidentified ordinary temp is retained'; else fail 'unidentified ordinary temp is retained'; return; fi
  assert_eq "$(cat "$TEMP_EVIDENCE")" foreign-temp-evidence 'unidentified ordinary temp is never removed without ownership proof'
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'ordinary identity failure publishes no manifest'
}

case_installer_retains_unidentified_manifest_temp() {
  mock_command ls <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$target" in
  .install-manifest.tsv.tmp.*)
    printf '%s\n' foreign-manifest-temp > "$target"
    exit 91
    ;;
esac
exec /bin/ls "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'installer fails closed when manifest temp identity is unavailable'
  TEMP_EVIDENCE=$(find "$TEST_PREFIX/share/mac-maintenance" -type f -name '.install-manifest.tsv.tmp.*' -print | head -n 1)
  if [ -n "$TEMP_EVIDENCE" ]; then pass 'unidentified manifest temp is retained'; else fail 'unidentified manifest temp is retained'; return; fi
  assert_eq "$(cat "$TEMP_EVIDENCE")" foreign-manifest-temp 'unidentified manifest temp is never removed without ownership proof'
  assert_not_exists "$TEST_PREFIX/bin/mac-maintenance" 'manifest identity failure rolls back earlier owned outputs'
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'manifest identity failure publishes no final manifest'
}

case_installer_retries_failed_owned_temp_cleanup() {
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */prefix/bin/mac-maintenance)
    printf '%s\n' foreign-sentinel > "$destination"
    exit 1
    ;;
esac
exec /bin/ln "$@"
MOCK
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$target" in
  .mac-maintenance.tmp.*)
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.cleanup-failed" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.cleanup-failed"
      exit 93
    fi
    ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'publication failure is reported when first temp cleanup fails'
  assert_eq "$(cat "$TEST_PREFIX/bin/mac-maintenance")" foreign-sentinel 'failed cleanup retry preserves conflicting destination'
  if find "$TEST_PREFIX" -type f -name '.*.tmp.*' -print | grep -q .; then fail 'rollback retries tracked ordinary temp cleanup'; else pass 'rollback retries tracked ordinary temp cleanup'; fi
}

case_installer_retries_failed_manifest_temp_cleanup() {
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */prefix/share/mac-maintenance/install-manifest.tsv)
    printf '%s\n' foreign-manifest > "$destination"
    exit 1
    ;;
esac
exec /bin/ln "$@"
MOCK
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$target" in
  .install-manifest.tsv.tmp.*)
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.cleanup-failed" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.cleanup-failed"
      exit 93
    fi
    ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'manifest publication failure is reported when first temp cleanup fails'
  assert_eq "$(cat "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv")" foreign-manifest 'manifest cleanup retry preserves conflicting destination'
  if find "$TEST_PREFIX" -type f -name '.*.tmp.*' -print | grep -q .; then fail 'rollback retries tracked manifest temp cleanup'; else pass 'rollback retries tracked manifest temp cleanup'; fi
  assert_not_exists "$TEST_PREFIX/bin/mac-maintenance" 'manifest cleanup retry removes earlier owned outputs'
}

case_installer_tracks_nested_publication_cleanup() {
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */prefix/bin/mac-maintenance)
    /bin/mkdir "$destination"
    exec /bin/ln "$@"
    ;;
esac
exec /bin/ln "$@"
MOCK
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$target" in
  mac-maintenance/.mac-maintenance.tmp.*)
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.nested-cleanup-failed" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.nested-cleanup-failed"
      exit 93
    fi
    ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'nested publication cleanup failure is reported'
  if find "$TEST_PREFIX/bin/mac-maintenance" -type f -name '.mac-maintenance.tmp.*' -print | grep -q .; then fail 'rollback removes tracked nested publication'; else pass 'rollback removes tracked nested publication'; fi
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'nested publication failure publishes no manifest'
}

case_installer_refuses_symlink_publication_absorption() {
  mkdir "$CASE_ROOT/outside" || { fail 'symlink absorption test creates outside directory'; return; }
  MAC_MAINTENANCE_TEST_OUTSIDE="$CASE_ROOT/outside"
  export MAC_MAINTENANCE_TEST_OUTSIDE
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */prefix/bin/mac-maintenance)
    /bin/ln -s "$MAC_MAINTENANCE_TEST_OUTSIDE" "$destination"
    exec /bin/ln "$@"
    ;;
esac
exec /bin/ln "$@"
MOCK
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$target" in
  mac-maintenance/.mac-maintenance.tmp.*)
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.symlink-cleanup-failed" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.symlink-cleanup-failed"
      exit 93
    fi
    ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'symlink publication conflict is reported'
  if find "$CASE_ROOT/outside" -type f -print | grep -q .; then fail 'publication never follows destination symlink outside prefix'; else pass 'publication never follows destination symlink outside prefix'; fi
  if [ -L "$TEST_PREFIX/bin/mac-maintenance" ]; then pass 'foreign destination symlink is preserved'; else fail 'foreign destination symlink is preserved'; fi
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'symlink publication conflict publishes no manifest'
}

case_installer_uses_portable_no_dereference() {
  mock_command ln <<'MOCK'
#!/bin/bash
if [ "${1:-}" != -n ]; then
  printf 'non-portable ln flag: %s\n' "${1:-}" >&2
  exit 96
fi
exec /bin/ln "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'installer uses portable no-dereference publication flag'
  assert_file_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'portable publication completes install transaction'
}

case_installer_retains_nested_state_after_parent_swap() {
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */prefix/bin/mac-maintenance)
    /bin/mkdir "$destination"
    exec /bin/ln "$@"
    ;;
esac
exec /bin/ln "$@"
MOCK
  mock_command ls <<'MOCK'
#!/bin/bash
case "$PWD:$*" in
  */prefix/bin/mac-maintenance:'-di .')
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.nested-parent-swapped" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.nested-parent-swapped"
      /bin/mv "$PWD" "$PWD-owned"
      /bin/mkdir "$PWD"
      printf '%s\n' foreign-sentinel > "$PWD/foreign-sentinel"
    fi
    ;;
esac
exec /bin/ls "$@"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'nested parent replacement is reported'
  assert_eq "$(cat "$TEST_PREFIX/bin/mac-maintenance/foreign-sentinel")" foreign-sentinel 'nested cleanup preserves replacement directory contents'
  if find "$TEST_PREFIX/bin/mac-maintenance-owned" -type f -name '.mac-maintenance.tmp.*' -print | grep -q .; then pass 'unsafe nested parent swap retains owned evidence'; else fail 'unsafe nested parent swap retains owned evidence'; fi
  assert_contains "$CAPTURED_STDERR" 'rollback retained unsafe pending path' 'nested parent swap retains pending ownership state through rollback'
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'nested parent swap publishes no manifest'
}

case_uninstall_prevalidates_all_targets() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'uninstall prevalidation test installs toolkit'
  LATE_TARGET="$TEST_PREFIX/share/mac-maintenance/uninstall.sh"
  rm -f "$LATE_TARGET" || { fail 'uninstall prevalidation test removes late file'; return; }
  mkdir "$LATE_TARGET" || { fail 'uninstall prevalidation test creates late directory'; return; }
  run_capture "$UNINSTALLER" --prefix "$TEST_PREFIX" --confirm
  assert_eq "$CAPTURED_STATUS" 64 'uninstall rejects a later non-file target before removal'
  assert_file_exists "$TEST_PREFIX/bin/mac-maintenance" 'uninstall prevalidation preserves earlier manifest targets'
  if [ -d "$LATE_TARGET" ]; then pass 'uninstall prevalidation preserves rejected directory'; else fail 'uninstall prevalidation preserves rejected directory'; fi
  assert_file_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'uninstall prevalidation preserves manifest for retry'
}

case_uninstall_binds_validated_parent() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'uninstall parent-binding test installs toolkit'
  mkdir "$CASE_ROOT/outside" || { fail 'uninstall parent-binding test creates outside directory'; return; }
  printf '%s\n' sentinel > "$CASE_ROOT/outside/mac-maintenance" || { fail 'uninstall parent-binding test creates outside sentinel'; return; }
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$PWD/$target" in
  "$MAC_MAINTENANCE_INSTALL_PREFIX/bin/mac-maintenance")
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.parent-swapped" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.parent-swapped"
      /bin/mv "$MAC_MAINTENANCE_INSTALL_PREFIX/bin" "$MAC_MAINTENANCE_INSTALL_PREFIX/bin-owned"
      /bin/ln -s "$MAC_MAINTENANCE_TEST_OUTSIDE" "$MAC_MAINTENANCE_INSTALL_PREFIX/bin"
    fi
    ;;
esac
case "$target" in
  "$MAC_MAINTENANCE_INSTALL_PREFIX/bin/mac-maintenance")
    : > "$MAC_MAINTENANCE_TEST_CALLS.parent-swapped"
    /bin/mv "$MAC_MAINTENANCE_INSTALL_PREFIX/bin" "$MAC_MAINTENANCE_INSTALL_PREFIX/bin-owned"
    /bin/ln -s "$MAC_MAINTENANCE_TEST_OUTSIDE" "$MAC_MAINTENANCE_INSTALL_PREFIX/bin"
    ;;
esac
exec /bin/rm "$@"
MOCK
  MAC_MAINTENANCE_TEST_OUTSIDE="$CASE_ROOT/outside"
  export MAC_MAINTENANCE_TEST_OUTSIDE
  run_capture "$CLI" uninstall --confirm
  assert_eq "$CAPTURED_STATUS" 0 'uninstall remains bound to validated parent after lexical swap'
  assert_file_exists "$CASE_ROOT/outside/mac-maintenance" 'uninstall parent swap cannot delete outside sentinel'
  assert_not_exists "$TEST_PREFIX/bin-owned/mac-maintenance" 'uninstall removes the owned file from bound parent'
  assert_not_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'successful bound uninstall removes manifest last'
}

case_temp_symlink_cannot_escape_prefix() {
  mkdir -p "$TEST_PREFIX/bin" "$CASE_ROOT/outside"
  printf '%s\n' untouched > "$CASE_ROOT/outside/keep"
  ln -s "$CASE_ROOT/outside/keep" "$TEST_PREFIX/bin/.mac-maintenance.attacker"
  mock_command mktemp <<'MOCK'
#!/bin/bash
printf '%s\n' "$MAC_MAINTENANCE_INSTALL_PREFIX/bin/.mac-maintenance.attacker"
MOCK
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 1 'installer rejects a non-regular temporary path'
  assert_eq "$(cat "$CASE_ROOT/outside/keep")" untouched 'temporary-path attack cannot overwrite outside file'
  assert_not_exists "$TEST_PREFIX/bin/mac-maintenance" 'temporary-path attack publishes no installed file'
}

case_failed_schedule_move_reports_failure() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'schedule rollback test installs toolkit'
  mock_command mv <<'MOCK'
#!/bin/bash
exit 92
MOCK
  run_capture "$CLI" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 1 'schedule install reports a failed atomic move'
  assert_not_exists "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" 'failed schedule move leaves no destination'
}

case_schedule_refuses_symlink_publication_absorption() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'schedule symlink race test installs toolkit'
  mkdir -p "$TEST_LAUNCH_AGENTS" "$CASE_ROOT/outside" || { fail 'schedule symlink race test creates directories'; return; }
  MAC_MAINTENANCE_TEST_OUTSIDE="$CASE_ROOT/outside"
  export MAC_MAINTENANCE_TEST_OUTSIDE
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */LaunchAgents/com.foundationoperations.mac-maintenance.weekly.plist)
    /bin/ln -s "$MAC_MAINTENANCE_TEST_OUTSIDE" "$destination"
    exec /bin/ln "$@"
    ;;
esac
exec /bin/ln "$@"
MOCK
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$target" in
  com.foundationoperations.mac-maintenance.weekly.plist/.com.foundationoperations.mac-maintenance.weekly.plist.tmp.*)
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.schedule-nested-cleanup-failed" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.schedule-nested-cleanup-failed"
      exit 93
    fi
    ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 1 'schedule rejects destination symlink race'
  if find "$CASE_ROOT/outside" -type f -print | grep -q .; then fail 'schedule publication never follows symlink outside LaunchAgents'; else pass 'schedule publication never follows symlink outside LaunchAgents'; fi
  if [ -L "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" ]; then pass 'schedule preserves foreign destination symlink'; else fail 'schedule preserves foreign destination symlink'; fi
  if grep -Fq "$(printf 'path\t%s' "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist")" "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"; then fail 'rejected symlink schedule is absent from manifest'; else pass 'rejected symlink schedule is absent from manifest'; fi
}

case_schedule_cleans_real_directory_absorption() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'schedule directory race test installs toolkit'
  mkdir -p "$TEST_LAUNCH_AGENTS" || { fail 'schedule directory race test creates LaunchAgents'; return; }
  mock_command ln <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */LaunchAgents/com.foundationoperations.mac-maintenance.weekly.plist)
    /bin/mkdir "$destination"
    exec /bin/ln "$@"
    ;;
esac
exec /bin/ln "$@"
MOCK
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$target" in
  com.foundationoperations.mac-maintenance.weekly.plist/.com.foundationoperations.mac-maintenance.weekly.plist.tmp.*|.com.foundationoperations.mac-maintenance.weekly.plist.tmp.*)
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.schedule-directory-cleanup-failed" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.schedule-directory-cleanup-failed"
      exit 93
    fi
    ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 1 'schedule rejects real-directory destination race'
  assert_file_exists "$TEST_CALLS.schedule-directory-cleanup-failed" 'real-directory regression exercises failed first nested cleanup'
  if find "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" -type f -name '.*.tmp.*' -print | grep -q .; then fail 'identity-bound retry removes nested schedule hardlink'; else pass 'identity-bound retry removes nested schedule hardlink'; fi
  if grep -Fq "$(printf 'path\t%s' "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist")" "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"; then fail 'directory-conflicted schedule is absent from manifest'; else pass 'directory-conflicted schedule is absent from manifest'; fi
}

case_schedule_revalidates_after_temp_unlink() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'schedule post-unlink test installs toolkit'
  mkdir -p "$TEST_LAUNCH_AGENTS" || { fail 'schedule post-unlink test creates LaunchAgents'; return; }
  mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$PWD/$target" in
  */LaunchAgents/.com.foundationoperations.mac-maintenance.weekly.plist.tmp.*)
    if [ ! -e "$MAC_MAINTENANCE_TEST_CALLS.schedule-replaced" ]; then
      : > "$MAC_MAINTENANCE_TEST_CALLS.schedule-replaced"
      /bin/rm -f "$PWD/com.foundationoperations.mac-maintenance.weekly.plist"
      printf '%s\n' foreign-schedule > "$PWD/com.foundationoperations.mac-maintenance.weekly.plist"
    fi
    ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 1 'schedule rejects replacement during temp unlink'
  assert_eq "$(cat "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist")" foreign-schedule 'schedule preserves foreign replacement'
  if grep -Fq "$(printf 'path\t%s' "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist")" "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"; then fail 'foreign replacement is absent from schedule manifest'; else pass 'foreign replacement is absent from schedule manifest'; fi
}

case_schedule_manifest_revalidates_after_replace() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'manifest replacement test installs toolkit'
  mock_command mv <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
/bin/mv "$@" || exit $?
case "$PWD/$destination" in
  */share/mac-maintenance/install-manifest.tsv)
    /bin/rm -f "$destination"
    printf '%s\n' foreign-manifest > "$destination"
    ;;
esac
MOCK
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 1 'schedule rejects foreign manifest replacement after atomic move'
  assert_eq "$(cat "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv")" foreign-manifest 'schedule preserves foreign post-move manifest replacement'
  assert_not_exists "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" 'failed manifest replacement rolls back published schedule'
}

case_schedule_rollback_binds_validated_parent() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'schedule parent-binding test installs toolkit'
  mkdir -p "$TEST_LAUNCH_AGENTS" "$CASE_ROOT/outside" || { fail 'schedule parent-binding test creates directories'; return; }
  printf '%s\n' sentinel > "$CASE_ROOT/outside/com.foundationoperations.mac-maintenance.weekly.plist" || { fail 'schedule parent-binding test creates outside sentinel'; return; }
  mock_command mv <<'MOCK'
#!/bin/bash
destination=''
for argument in "$@"; do destination=$argument; done
case "$PWD/$destination" in
  */share/mac-maintenance/install-manifest.tsv)
    /bin/mv "$MAC_MAINTENANCE_LAUNCH_AGENTS_DIR" "$MAC_MAINTENANCE_LAUNCH_AGENTS_DIR-owned"
    /bin/ln -s "$MAC_MAINTENANCE_TEST_OUTSIDE" "$MAC_MAINTENANCE_LAUNCH_AGENTS_DIR"
    exit 93
    ;;
esac
exec /bin/mv "$@"
MOCK
  MAC_MAINTENANCE_TEST_OUTSIDE="$CASE_ROOT/outside"
  export MAC_MAINTENANCE_TEST_OUTSIDE
  run_capture "$CLI" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 1 'schedule reports manifest failure after parent swap'
  assert_file_exists "$CASE_ROOT/outside/com.foundationoperations.mac-maintenance.weekly.plist" 'schedule rollback never follows swapped parent outside'
  assert_not_exists "$TEST_LAUNCH_AGENTS-owned/com.foundationoperations.mac-maintenance.weekly.plist" 'schedule rollback removes published plist from bound parent'
  if grep -Fq "$(printf 'path\t%s' "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist")" "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"; then fail 'failed schedule remains absent from manifest'; else pass 'failed schedule remains absent from manifest'; fi
}

case_failed_uninstall_remove_reports_failure() {
  mkdir -p "$TEST_PREFIX/share/mac-maintenance" "$TEST_PREFIX/bin"
  printf '%s\n' keep > "$TEST_PREFIX/bin/mac-maintenance"
  {
    printf 'prefix\t%s\n' "$TEST_PREFIX"
    printf 'launch_agent\t%s\n' "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist"
    printf 'path\t%s\n' "$TEST_PREFIX/bin/mac-maintenance"
    printf 'path\t%s\n' "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"
  } > "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"
mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
case "$PWD:$target" in
  *'/prefix/bin:mac-maintenance') exit 93 ;;
esac
exec /bin/rm "$@"
MOCK
  run_capture "$CLI" uninstall --confirm
  assert_eq "$CAPTURED_STATUS" 1 'uninstall reports a removal failure'
  assert_file_exists "$TEST_PREFIX/bin/mac-maintenance" 'failed uninstall does not claim the file was removed'
}

case_late_uninstall_failure_preserves_manifest() {
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'late uninstall test installs toolkit'
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 0 'late uninstall test installs schedule'
mock_command rm <<'MOCK'
#!/bin/bash
target=''
for argument in "$@"; do target=$argument; done
if [ "$target" = com.foundationoperations.mac-maintenance.weekly.plist ]; then exit 93; fi
exec /bin/rm "$@"
MOCK
  run_capture "$CLI" uninstall --confirm
  assert_eq "$CAPTURED_STATUS" 1 'late schedule removal failure is reported'
  assert_file_exists "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv" 'late removal failure preserves manifest for retry'
  assert_file_exists "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist" 'late removal failure leaves failed owned path recorded'
}

case_manifest_escape_rejected() {
  mkdir -p "$TEST_PREFIX/share/mac-maintenance" "$CASE_ROOT/outside"
  printf '%s\n' keep > "$CASE_ROOT/outside/keep"
  {
    printf 'prefix\t%s\n' "$TEST_PREFIX"
    printf 'launch_agent\t%s\n' "$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist"
    printf 'path\t%s\n' "$CASE_ROOT/outside/keep"
    printf 'path\t%s\n' "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"
  } > "$TEST_PREFIX/share/mac-maintenance/install-manifest.tsv"
  run_capture "$CLI" uninstall --confirm
  assert_eq "$CAPTURED_STATUS" 64 'manifest path outside approved boundaries is rejected'
  assert_file_exists "$CASE_ROOT/outside/keep" 'rejected manifest removes nothing'
}

case_bundled_plist_preview() {
  assert_file_exists "$PLIST" 'bundled launchd plist exists'
  if grep -A8 '<key>ProgramArguments</key>' "$PLIST" | grep -q '<string>preview</string>'; then
    pass 'bundled launchd plist invokes preview'
  else
    fail 'bundled launchd plist invokes preview'
  fi
  if command -v plutil >/dev/null 2>&1; then
    if plutil -lint "$PLIST" >/dev/null; then pass 'bundled plist validates'; else fail 'bundled plist validates'; fi
  fi
}

case_installed_plist_executes_preview() {
  if [ ! -x /usr/libexec/PlistBuddy ]; then
    pass 'installed plist execution check is macOS-only'
    return
  fi
  run_capture "$INSTALLER" --prefix "$TEST_PREFIX" --launch-agents "$TEST_LAUNCH_AGENTS" --confirm
  assert_eq "$CAPTURED_STATUS" 0 'launchd behavior test installs toolkit'
  run_capture "$TEST_PREFIX/bin/mac-maintenance" install-schedule --confirm
  assert_eq "$CAPTURED_STATUS" 0 'launchd behavior test installs schedule'
  INSTALLED_PLIST="$TEST_LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist"
  PLIST_PROGRAM=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$INSTALLED_PLIST")
  PLIST_MODE=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:1' "$INSTALLED_PLIST")
  PLIST_PATH=$(/usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables:PATH' "$INSTALLED_PLIST")
  assert_eq "$PLIST_PROGRAM" "$TEST_PREFIX/bin/mac-maintenance" 'installed plist points to installed CLI'
  assert_eq "$PLIST_MODE" preview 'installed plist selects preview mode'
  assert_contains "$PLIST_PATH" /opt/homebrew/bin 'installed plist supplies Homebrew command path'
  mkdir -p "$TEST_PREFIX/etc" || { fail 'launchd behavior test creates active-config parent'; return; }
  : > "$TEST_PREFIX/etc/mac-maintenance.conf" || { fail 'launchd behavior test creates active configuration'; return; }
  MAC_MAINTENANCE_CONFIG="$TEST_PREFIX/etc/mac-maintenance.conf"
  export MAC_MAINTENANCE_CONFIG
  run_capture "$PLIST_PROGRAM" "$PLIST_MODE"
  assert_eq "$CAPTURED_STATUS" 0 'installed launchd command executes successfully'
  assert_stdout_json 'installed launchd command emits JSON preview'
}

case_all_layer_previews() {
  printf '%s\n' 'FORMULAE=jq' 'CASKS=example-app' 'NPM_GLOBALS=prettier' 'UV_TOOLS=ruff' > "$TEST_CONFIG"
  mock_command brew <<'MOCK'
#!/bin/bash
case "$*" in
  'list --versions --formula jq') echo 'jq 1.7.0' ;;
  'info --json=v2 --formula jq') echo '{"formulae":[{"versions":{"stable":"1.7.1"}}]}' ;;
  'list --versions --cask example-app') echo 'example-app 2.0' ;;
  'info --json=v2 --cask example-app') echo '{"casks":[{"version":"2.1"}]}' ;;
  *) exit 97 ;;
esac
MOCK
  mock_command npm <<'MOCK'
#!/bin/bash
case "$*" in
  'list -g --depth=0 --json prettier') echo '{"dependencies":{"prettier":{"version":"3.6.0"}}}' ;;
  'view prettier version --json') echo '"3.6.2"' ;;
  *) exit 97 ;;
esac
MOCK
  mock_command uv <<'MOCK'
#!/bin/bash
[ "$*" = 'tool list' ] && { echo 'ruff v0.12.0'; exit 0; }
exit 97
MOCK
  mock_command curl <<'MOCK'
#!/bin/bash
printf 'curl %s\n' "$*" >> "$MAC_MAINTENANCE_TEST_CALLS"
echo '{"info":{"version":"0.13.0"}}'
MOCK
  run_capture "$CLI" preview
  assert_eq "$CAPTURED_STATUS" 0 'all-layer preview exits zero'
  assert_stdout_json 'all-layer preview emits valid JSON'
  for EXPECTED_VERSION in '1.7.0' '1.7.1' '2.0' '2.1' '3.6.0' '3.6.2' '0.12.0' '0.13.0'; do
    assert_contains "$CAPTURED_STDOUT" "$EXPECTED_VERSION" "preview reports version $EXPECTED_VERSION"
  done
  if grep -Fq 'curl -q -fsS --max-time 10 https://pypi.org/pypi/ruff/json' "$TEST_CALLS"; then pass 'uv metadata request disables curl configuration'; else fail 'uv metadata request disables curl configuration'; fi
}

case_public_ci_isolated() {
  assert_file_exists "$WORKFLOW" 'public CI workflow exists'
  if grep -q 'ubuntu-latest' "$WORKFLOW"; then pass 'CI uses GitHub-hosted Ubuntu'; else fail 'CI uses GitHub-hosted Ubuntu'; fi
  if grep -Eq '^[[:space:]]+check: macos$' "$WORKFLOW"; then pass 'CI preserves required macos check name'; else fail 'CI preserves required macos check name'; fi
  if grep -q 'macos-26' "$WORKFLOW" && grep -q 'arm64' "$WORKFLOW"; then pass 'CI checks native Apple Silicon'; else fail 'CI checks native Apple Silicon'; fi
  if grep -q 'macos-15' "$WORKFLOW"; then pass 'CI uses GitHub-hosted macOS 15'; else fail 'CI uses GitHub-hosted macOS 15'; fi
  if grep -Eqi 'self-hosted|secrets\.' "$WORKFLOW"; then fail 'CI contains no self-hosted runner or production secret reference'; else pass 'CI contains no self-hosted runner or production secret reference'; fi
  if grep -Eq 'uses:[[:space:]]+[^[:space:]]+@v[0-9]+' "$WORKFLOW"; then fail 'CI actions are pinned to immutable commits'; else pass 'CI actions are pinned to immutable commits'; fi
  if grep -Eq '(^|[[:space:]])sudo([[:space:]]|$)' "$WORKFLOW"; then fail 'CI uses no elevated commands'; else pass 'CI uses no elevated commands'; fi
  # The literal workflow snippets intentionally contain an unexpanded $file.
  # shellcheck disable=SC2016
  if grep -Fq 'bash -n "$file" || exit 1' "$WORKFLOW" && grep -Fq '/bin/bash -n "$file" || exit 1' "$WORKFLOW"; then pass 'CI syntax-checks each discovered file individually'; else fail 'CI syntax-checks each discovered file individually'; fi
  if grep -Eq 'xargs[[:space:]]+(/bin/)?bash[[:space:]]+-n|bash -n install[.]sh uninstall[.]sh' "$WORKFLOW"; then fail 'CI contains no multi-file bash -n invocation'; else pass 'CI contains no multi-file bash -n invocation'; fi
  SYNTAX_FIXTURES="$CASE_ROOT/syntax-fixtures"
  mkdir "$SYNTAX_FIXTURES" || { fail 'syntax regression creates fixture directory'; return; }
  printf '%s\n' '#!/bin/bash' 'printf ok' > "$SYNTAX_FIXTURES/01-valid.sh"
  printf '%s\n' '#!/bin/bash' 'if then' > "$SYNTAX_FIXTURES/02-broken.sh"
  if find "$SYNTAX_FIXTURES" -type f -name '*.sh' -print | while IFS= read -r file; do /bin/bash -n "$file" || exit 1; done 2>/dev/null; then
    fail 'per-file syntax loop detects a broken later file'
  else
    pass 'per-file syntax loop detects a broken later file'
  fi
}

run_case 'exclusions' case_exclusions
run_case 'retry failed' case_retry_failed
run_case 'interactive apply' case_interactive_apply
run_case 'review drift' case_review_drift
run_case 'bounded history' case_history
run_case 'app store' case_app_store
run_case 'scheduled reporting' case_scheduled_reporting
run_case 'target selection' case_target_selection
run_case 'focused preview' case_attention_preview
run_case 'offline apply report' case_offline_report
run_case 'offline configuration' case_config_inspection
run_case 'configuration validation' case_config_validation
run_case 'configuration snapshot' case_config_snapshot
run_case 'release ordering' case_release_ordering
run_case 'runtime inventory' case_doctor
run_case 'preview options' case_preview_options
run_case 'default preview safety' case_no_args_preview
run_case 'preview lock-path safety' case_preview_missing_lock_parent
run_case 'explicit preview safety' case_preview_never_apply
run_case 'GNU stat compatibility' case_preview_ignores_gnu_stat_f_semantics
run_case 'provider preview state containment' case_preview_contains_provider_state
run_case 'trailing-slash TMPDIR preview' case_preview_accepts_trailing_slash_tmpdir
run_case 'apply confirmation contract' case_apply_confirmation
run_case 'Homebrew revision and apply status' case_homebrew_revision_and_apply_status
run_case 'Homebrew missing-package metadata' case_homebrew_missing_packages_report_metadata
run_case 'explicit apply configuration' case_apply_requires_explicit_config
run_case 'installed default config authorization' case_installed_default_config_not_apply_authorization
run_case 'schedule preview contract' case_schedule_preview
run_case 'uninstall preview contract' case_uninstall_preview
run_case 'concurrent lock contract' case_lock_contention
run_case 'lock establishment failure' case_lock_establishment_failure
run_case 'lock symlink boundary' case_lock_symlink_cannot_escape
run_case 'lock replacement cleanup boundary' case_lock_replacement_cleanup_safe
run_case 'signal lock cleanup' case_signal_terminates_after_lock_cleanup
run_case 'interrupt lock cleanup' case_interrupt_terminates_after_lock_cleanup
run_case 'missing layer catalog failure' case_missing_layer_catalog_fails_closed
run_case 'installer layer catalog validation' case_installer_catalog_validation
run_case 'unknown layer validation order' case_unknown_layer_before_lock
run_case 'bounded apply and atomic JSON result' case_config_bounded_apply_and_json
run_case 'atomic result symlink publication' case_atomic_result_refuses_symlink_absorption
run_case 'atomic result post-unlink validation' case_atomic_result_revalidates_after_temp_unlink
run_case 'atomic result replacement validation' case_atomic_result_revalidates_after_replace
run_case 'empty apply rejection' case_empty_apply_rejected
run_case 'wildcard apply rejection' case_wildcard_target_rejected
run_case 'option-like apply rejection' case_option_target_rejected
run_case 'install and uninstall boundaries' case_install_boundaries_and_manifest
run_case 'schedule override prevalidation' case_schedule_override_prevalidated
run_case 'provider metadata exit status' case_provider_status_failures_forbid_apply
run_case 'symlinked parent boundaries' case_symlinked_parent_boundaries
run_case 'directory target publication' case_directory_target_publication
run_case 'directory target result replacement' case_directory_target_result_replace
run_case 'malformed metadata fail-closed behavior' case_malformed_metadata_fails_closed
run_case 'failed install rollback' case_failed_install_rolls_back_copy
run_case 'failed manifest publication' case_failed_manifest_mode_rolls_back_install
run_case 'installer signal transaction' case_installer_signal_rolls_back_transaction
run_case 'installer rollback parent swap' case_installer_rollback_rejects_swapped_parent
run_case 'installer publication parent binding' case_installer_publication_binds_validated_parent
run_case 'installer ordinary conflict ownership' case_installer_conflicting_file_survives_interrupt
run_case 'installer manifest conflict ownership' case_installer_conflicting_manifest_survives_interrupt
run_case 'installer unidentified ordinary temp' case_installer_retains_unidentified_temporary_file
run_case 'installer unidentified manifest temp' case_installer_retains_unidentified_manifest_temp
run_case 'installer ordinary cleanup retry' case_installer_retries_failed_owned_temp_cleanup
run_case 'installer manifest cleanup retry' case_installer_retries_failed_manifest_temp_cleanup
run_case 'installer nested publication cleanup' case_installer_tracks_nested_publication_cleanup
run_case 'installer symlink publication absorption' case_installer_refuses_symlink_publication_absorption
run_case 'installer portable no-dereference' case_installer_uses_portable_no_dereference
run_case 'installer nested parent replacement' case_installer_retains_nested_state_after_parent_swap
run_case 'uninstall full prevalidation' case_uninstall_prevalidates_all_targets
run_case 'uninstall bound-parent removal' case_uninstall_binds_validated_parent
run_case 'temporary path boundary' case_temp_symlink_cannot_escape_prefix
run_case 'failed schedule installation' case_failed_schedule_move_reports_failure
run_case 'schedule symlink publication' case_schedule_refuses_symlink_publication_absorption
run_case 'schedule directory publication cleanup' case_schedule_cleans_real_directory_absorption
run_case 'schedule post-unlink validation' case_schedule_revalidates_after_temp_unlink
run_case 'schedule manifest replacement validation' case_schedule_manifest_revalidates_after_replace
run_case 'schedule rollback parent binding' case_schedule_rollback_binds_validated_parent
run_case 'failed uninstall removal' case_failed_uninstall_remove_reports_failure
run_case 'late uninstall failure recovery' case_late_uninstall_failure_preserves_manifest
run_case 'manifest boundary validation' case_manifest_escape_rejected
run_case 'bundled launchd preview behavior' case_bundled_plist_preview
run_case 'installed launchd command behavior' case_installed_plist_executes_preview
run_case 'report-first layers' case_all_layer_previews
run_case 'public CI isolation' case_public_ci_isolated

finish_tests || exit 1
