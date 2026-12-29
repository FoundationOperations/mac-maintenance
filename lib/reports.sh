#!/bin/bash
# Shared reader for latest applies, bounded history and the scheduled preview.
# Normalize to arrays and validate every entry before exposing any of them.
read_records() {
  local path=$1 kind=$2 layer=${3:-}
  if ! mm_path_below_root_has_no_symlinks "$STATE_DIR" "$path"; then
    printf 'mac-maintenance: unsafe %s result path\n' "$kind" >&2
    return 1
  fi
  if [ ! -e "$path" ]; then printf '[]\n'; return 0; fi
  if [ ! -f "$path" ] || ! jq -ecs --arg kind "$kind" --arg layer "$layer" '
    def timestamp: type == "string" and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z");
    def valid:
      (.layer | type == "string" and test("\\A[a-z0-9][a-z0-9-]*\\z")) and
      (if $kind == "scheduled" then .mode == "preview"
       else .mode == "apply" and .risk == "explicit-confirmation" end) and
      (.status == "ok" or .status == "error") and
      (.started_at | timestamp) and (.finished_at | timestamp) and
      (.items | type == "array") and all(.items[];
        (.name | type == "string") and (.installed | type == "string") and
        (.available | type == "string") and ((.previous // "") | type == "string") and
        (.status as $s | ["applied", "current", "skipped-not-installed", "unavailable",
          "ahead", "outdated", "error", "not-installed"] | index($s) != null));
    select(length == 1) |
    if $kind == "latest" then select(.[0].layer == $layer) else .[0] end |
    select(type == "array" and all(.[]; valid))
  ' < "$path" 2>/dev/null; then
    printf 'mac-maintenance: invalid saved %s result\n' "$kind" >&2
    return 1
  fi
}

report_results() {
  local selected=$1 json=$2 kind=$3 layer_list layer record records='' title
  [ -z "$selected" ] || validate_layer "$selected"
  case $kind in
    latest)
      title='Last apply per layer · saved results'
      layer_list=$selected
      if [ -z "$layer_list" ]; then layer_list=$(all_layers) || return 1; fi
      for layer in $layer_list; do
        record=$(read_records "$STATE_DIR/results/$layer.json" latest "$layer") || return 1
        records="$records$record
"
      done
      records=$(jq -cs 'add // []' <<< "$records") || return 1
      ;;
    history|scheduled)
      records=$(read_records "$STATE_DIR/$kind.json" "$kind") || return 1
      if [ -n "$selected" ]; then
        records=$(jq -c --arg layer "$selected" 'map(select(.layer == $layer))' <<< "$records") || return 1
      fi
      title='Apply history · newest first'
      ;;
  esac
  if [ "$json" = 1 ]; then
    jq . <<< "$records"
  elif [ "$kind" = scheduled ]; then
    if [ "$records" = '[]' ]; then printf 'No saved scheduled report.\n'; return 0; fi
    jq -r '"Scheduled check · " + (map(.finished_at) | max)' <<< "$records" || return 1
    PREVIEW_SUMMARY=1 PREVIEW_CHECK=0 PREVIEW_ATTENTION=0 CONFIG_SOURCE=saved SELECTED_LAYER='' \
      render_preview "$(jq -c '.[]' <<< "$records")"
  elif [ "$records" = '[]' ]; then
    printf '%s\n' 'No saved apply results.'
  else
    jq -r --arg title "$title" --arg kind "$kind" '
      def display: @json | .[1:-1];
      $title,
      (if $kind == "latest" then sort_by(.finished_at) | reverse else . end | .[] |
        "", "\(.layer)  \(.status)  \(.finished_at)",
        (.items[] | "  \(.status | display)  \(.name | display)  " +
          (if .previous then (.previous | display) + " -> " else "" end) +
          (.installed | display)))' <<< "$records"
  fi
}

save_history() {
  # Keep the last 30 attempts across layers, including provider failures.
  local next
  next=$(printf '%s\n%s\n' "$1" "$2" | jq -cs '([.[0]] + .[1])[:30]') || return 1
  mm_atomic_write "$STATE_DIR/history.json" "$STATE_DIR" <<< "$next" || {
    printf '%s\n' 'mac-maintenance: latest result saved but history write failed' >&2
    return 1
  }
}

notify_summary() {
  local message
  message=$(jq -er '
    [.[].items[]] |
    (map(select(.status == "outdated")) | length) as $updates |
    (map(select(.status == "unavailable")) | length) as $missing |
    if $updates + $missing == 0 then "quiet"
    else "\($updates) outdated, \($missing) unavailable. Run mac-maintenance report --scheduled." end
  ' <<< "$1") || return 1
  [ "$message" != quiet ] || return 0
  # Only computed counts enter the notification. Never include package data.
  osascript -e "display notification \"$message\" with title \"Mac Maintenance\"" >/dev/null || {
    printf '%s\n' 'mac-maintenance: report saved but notification request failed' >&2
    return 1
  }
}

scheduled_report() {
  local records
  [ "$CONFIG_SOURCE" != example ] || mm_die_usage 'scheduled reports require your own configuration'
  load_config || return $?
  acquire_lock
  mm_path_below_root_has_no_symlinks "$STATE_DIR" "$STATE_DIR/scheduled.json" ||
    mm_die_usage 'unsafe scheduled report path'
  collect_previews || return $?
  records=$(jq -cs . <<< "$PREVIEW_RESULTS") || return 1
  mm_atomic_write "$STATE_DIR/scheduled.json" "$STATE_DIR" <<< "$records" || {
    printf '%s\n' 'mac-maintenance: could not save scheduled report' >&2
    return 1
  }
  if [ "$1" = 1 ]; then notify_summary "$records" || return 1; fi
  printf '%s\n' "$records"
}
