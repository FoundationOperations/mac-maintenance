#!/bin/bash
# Shared, Bash 3.2-compatible helpers for mac-maintenance and its layers.

MM_COMMON_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MM_LAYER_CATALOG=${MAC_MAINTENANCE_LAYER_CATALOG:-$MM_COMMON_DIR/layers.tsv}
MM_PUBLISH_PENDING_PATH=''
MM_PUBLISH_PENDING_PARENT_IDENTITY=''
MM_PUBLISH_PENDING_FILE_IDENTITY=''

mm_die_usage() {
  printf 'mac-maintenance: %s\n' "$*" >&2
  exit 64
}

mm_safe_absolute_path() {
  case ${1:-} in
    /*) ;;
    *) return 1 ;;
  esac
  case $1 in *[!A-Za-z0-9._/' '-]*) return 1 ;; esac
  case $1 in /|*/) return 1 ;; esac
  case "/$1/" in
    */../*|*/./*) return 1 ;;
  esac
  return 0
}

mm_validate_layer_catalog() {
  local catalog=$1
  local scripts_dir=$2
  local layer_name
  local config_key
  local layer_script
  local declared_name
  [ -f "$catalog" ] && [ ! -L "$catalog" ] && [ -r "$catalog" ] || return 1
  awk -F "$(printf '\t')" '
    NF != 3 { invalid=1; next }
    $1 !~ /^[a-z0-9][a-z0-9-]*$/ { invalid=1 }
    $2 !~ /^[A-Z][A-Z0-9_]*$/ { invalid=1 }
    $3 !~ /^[0-9][A-Za-z0-9._-]*[.]sh$/ { invalid=1 }
    seen[$1]++ || keys[$2]++ { invalid=1 }
    END { if (NR == 0 || invalid) exit 1 }
  ' "$catalog" || return 1
  while IFS="$(printf '\t')" read -r layer_name config_key layer_script; do
    [ -n "$layer_name" ] && [ -n "$config_key" ] && [ -n "$layer_script" ] || return 1
    [ -f "$scripts_dir/$layer_script" ] && [ ! -L "$scripts_dir/$layer_script" ] && [ -x "$scripts_dir/$layer_script" ] || return 1
    declared_name=$(awk -F= '$1 == "LAYER_NAME" { print $2; count++ } END { if (count != 1) exit 1 }' "$scripts_dir/$layer_script") || return 1
    [ "$declared_name" = "$layer_name" ] || return 1
  done < "$catalog"
}

# Compile the entire data file before any provider runs. Use the same grammar
# for the offline report and for the per-layer snapshots read by the workers.
mm_config_plan() {
  local file=$1 source=$2
  [ -f "$file" ] && [ -r "$file" ] || {
    printf '%s\n' 'mac-maintenance: expected a readable configuration file' >&2
    return 64
  }
  LC_ALL=C jq -Rsc --rawfile catalog "$MM_LAYER_CATALOG" --arg source "$source" '
    def fail($line; $why):
      "mac-maintenance: config line \($line): \($why)\n" | halt_error(64);
    def trim: gsub("^[ \t]+|[ \t\r]+$"; "");
    def valid($layer):
      if $layer == "app-store" then test("\\A[1-9][0-9]{0,9}\\z")
      elif $layer == "npm-globals" then
        test("\\A(@[a-zA-Z0-9~][a-zA-Z0-9._~-]*/)?[a-zA-Z0-9~][a-zA-Z0-9._~-]*\\z")
      elif $layer == "uv-tools" then
        test("\\A[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?\\z")
      else
        test("\\A([A-Za-z0-9][A-Za-z0-9._+-]*/[A-Za-z0-9][A-Za-z0-9._+-]*/)?[A-Za-z0-9][A-Za-z0-9@._+-]*\\z")
      end;
    ($catalog | split("\n") | map(select(length > 0) | split("\t") |
      {layer:.[0], key:.[1]})) as $catalog_rows |
    (split("\n") | to_entries) as $lines |
    (reduce $lines[] as $entry ({};
      ($entry.key + 1) as $line |
      ($entry.value | trim) as $row |
      if $row == "" or ($row | startswith("#")) then .
      elif ($row | contains("=") | not) then fail($line; "expected KEY=value")
      else
        ($row | split("=")) as $parts |
        ($parts[0] | trim) as $key |
        ([$catalog_rows[] | select(.key == $key) | .layer][0]) as $layer |
        if $layer == null then fail($line; "unknown key (see --help)")
        elif has($key) then fail($line; "duplicate key \($key)")
        elif ($parts | length) != 2 then fail($line; "expected one = for \($key)")
        else
          ($parts[1] | [scan("[^ \t]+")]) as $names |
          if any($names[]; valid($layer) | not) then fail($line; "invalid target for \($key)")
          elif ($names | unique | length) != ($names | length) then fail($line; "duplicate target for \($key)")
          else .[$key] = $names end
        end
      end
    )) as $values |
    ($catalog_rows | map(. + {targets: ($values[.key] // [])})) as $layers |
    {source:$source, total:([$layers[].targets | length] | add // 0), layers:$layers}
  ' < "$file"
}

mm_targets_for_layer() {
  local plan
  plan=$(mm_config_plan "$2" snapshot) || return $?
  jq -r --arg layer "$1" '.layers[] | select(.layer == $layer) | .targets[]' <<< "$plan"
}

mm_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# Decode a single brew info response in one jq process. Keep list output as a
# fallback when the provider omits the installed version.
mm_brew_metadata() {
  jq -ers --arg kind "$1" --arg fallback "$2" '
    def version: select(type == "string" and length > 0 and (test("[[:cntrl:]]") | not));
    select(length == 1) | .[0] |
    (if $kind == "formula" then .formulae[0] else .casks[0] end) as $pkg |
    (if $kind == "formula" then
       ($pkg.versions.stable | version) as $stable |
       ($pkg.revision // 0 | select(type == "number" and . >= 0)) as $rev |
       if $rev > 0 then "\($stable)_\($rev)" else $stable end
     else $pkg.version | version end) as $latest |
    (if $kind == "formula" then $pkg.installed[0].version
     elif ($pkg.installed | type) == "array" then $pkg.installed[0]
     else $pkg.installed end) as $installed |
    [ (($installed | version) // $fallback), $latest,
      (if ($pkg.outdated | type) == "boolean" then ($pkg.outdated | tostring) else "unknown" end)
    ] | @tsv'
}

# Compare only canonical numeric releases. Other formats need provider-specific
# ordering (e.g. Python epochs or SemVer prereleases), so skip them safely.
mm_release_status() {
  local layer=$1 installed=$2 available=$3
  if [ "$installed" = not-installed ] || [ "$installed" = unavailable ] || [ "$available" = unavailable ]; then
    mm_status_for_versions "$installed" "$available"
    return
  fi
  jq -nr --arg layer "$layer" --arg installed "$installed" --arg available "$available" '
    # Digit count then lexical order avoids rounding large components.
    # Removing trailing zeros implements Python release-segment padding.
    def release:
      if ($layer == "npm-globals" and (split(".") | length) != 3)
         or (test("\\A(0|[1-9][0-9]*)([.](0|[1-9][0-9]*))*\\z") | not)
      then null
      else split(".") | reverse | until(.[0] != "0"; .[1:]) | reverse
        | map([length, .])
      end;
    ($installed | release) as $local | ($available | release) as $remote |
    if $local == null or $remote == null then "unavailable"
    elif $local < $remote then "outdated"
    elif $local > $remote then "ahead"
    else "current" end'
}

mm_status_for_versions() {
  local installed=$1
  local available=$2
  if [ -z "$installed" ] || [ -z "$available" ]; then
    printf '%s\n' unavailable
  elif [ "$installed" = unavailable ] || [ "$available" = unavailable ]; then
    printf '%s\n' unavailable
  elif [ "$installed" = not-installed ]; then
    printf '%s\n' not-installed
  elif [ "$available" = unavailable ]; then
    printf '%s\n' unavailable
  elif [ "$installed" = "$available" ]; then
    printf '%s\n' current
  else
    printf '%s\n' outdated
  fi
}

mm_remove_runtime_dir() {
  local runtime_dir=$1
  local runtime_parent=$2
  case $runtime_dir in
    "$runtime_parent"/mac-maintenance.runtime.*) ;;
    *) return 1 ;;
  esac
  if [ -L "$runtime_dir" ]; then
    rm -f "$runtime_dir"
  elif [ -d "$runtime_dir" ]; then
    rm -rf "$runtime_dir"
  elif [ -e "$runtime_dir" ]; then
    return 1
  fi
}

mm_items_init() {
  MM_ITEMS=''
}

mm_item_add() {
  local item
  item=$(jq -nc \
    --arg name "$1" \
    --arg installed "$2" \
    --arg available "$3" \
    --arg status "$4" \
    --arg previous "${5:-}" \
    '{name:$name,installed:$installed,available:$available,status:$status}
      | if $status == "applied" then .previous = $previous else . end') || return 1
  if [ -n "$MM_ITEMS" ]; then
    MM_ITEMS="$MM_ITEMS
$item"
  else
    MM_ITEMS=$item
  fi
}

mm_items_json() {
  if [ -z "$MM_ITEMS" ]; then
    printf '%s\n' '[]'
  else
    printf '%s\n' "$MM_ITEMS" | jq -sc .
  fi
}

mm_emit_result() {
  local layer=$1
  local mode=$2
  local risk=$3
  local started_at=$4
  local status=$5
  local items
  items=$(mm_items_json) || return 1
  jq -nc \
    --arg layer "$layer" \
    --arg mode "$mode" \
    --arg risk "$risk" \
    --arg started_at "$started_at" \
    --arg finished_at "$(mm_now)" \
    --arg status "$status" \
    --argjson items "$items" \
    '{layer:$layer,mode:$mode,risk:$risk,started_at:$started_at,finished_at:$finished_at,status:$status,items:$items}'
}

# In an interactive apply, compare each live observation with the exact pair
# the user approved, immediately before issuing that package's update.
mm_review_matches() {
  [ -n "${MM_APPROVED_ITEMS:-}" ] || return 0
  jq -e --arg name "$1" --arg installed "$2" --arg available "$3" '
    any(.[]; .name == $name and .installed == $installed and .available == $available)
  ' <<< "$MM_APPROVED_ITEMS" >/dev/null && return 0
  printf 'mac-maintenance: %s changed since review. Run a fresh preview.\n' "$1" >&2
  return 1
}

mm_require_layer_mode() {
  case ${1:-} in
    preview|apply) ;;
    *) mm_die_usage 'layer mode must be preview or apply' ;;
  esac
}

mm_secure_temp_file() {
  local destination_dir=$1
  local destination_name=$2
  local temporary
  [ -d "$destination_dir" ] || return 1
  temporary=$(mktemp "$destination_dir/.$destination_name.tmp.XXXXXX") || return 1
  if [ ! -f "$temporary" ] || [ -L "$temporary" ]; then
    rm -f "$temporary"
    return 1
  fi
  printf '%s\n' "$temporary"
}

mm_directory_identity() {
  local directory=$1
  (
    local physical
    local inode
    cd -P "$directory" || exit 1
    physical=$(pwd -P) || exit 1
    # The operand is fixed '.', so filename parsing cannot affect the inode field.
    # shellcheck disable=SC2012
    inode=$(LC_ALL=C ls -di . 2>/dev/null | awk 'NR == 1 { print $1 }') || exit 1
    case $inode in
      ''|*[!0-9]*) exit 1 ;;
    esac
    printf '%s\t%s\n' "$inode" "$physical"
  )
}

mm_file_identity() {
  local path=$1
  local inode
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  # The caller supplies a validated regular file path; only the inode field is read.
  # shellcheck disable=SC2012
  inode=$(LC_ALL=C ls -di "$path" 2>/dev/null | awk 'NR == 1 { print $1 }') || return 1
  case $inode in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s\n' "$inode"
}

mm_remove_file_from_validated_parent() {
  local path=$1
  local expected_parent_identity=$2
  local expected_file_identity=${3:-}
  local parent=${path%/*}
  local basename=${path##*/}
  mm_safe_absolute_path "$path" || return 1
  [ -n "$basename" ] && [ "$basename" != "$path" ] || return 1
  (
    local current_parent_identity
    cd -P "$parent" || exit 1
    current_parent_identity=$(mm_directory_identity .) || exit 1
    [ "$current_parent_identity" = "$expected_parent_identity" ] || exit 1
    [ ! -L "$basename" ] || exit 1
    if [ -e "$basename" ]; then
      [ -f "$basename" ] || exit 1
      if [ -n "$expected_file_identity" ]; then
        [ "$(mm_file_identity "$basename")" = "$expected_file_identity" ] || exit 1
      fi
      rm -f -- "$basename" || exit 1
    fi
  )
}

mm_path_below_root_has_no_symlinks() {
  local root=$1
  local path=$2
  local relative
  local component
  local current
  mm_safe_absolute_path "$root" || return 1
  mm_safe_absolute_path "$path" || return 1
  case $path in
    "$root"|"$root"/*) ;;
    *) return 1 ;;
  esac
  [ ! -L "$root" ] || return 1
  [ ! -e "$root" ] || [ -d "$root" ] || return 1
  relative=${path#"$root"}
  relative=${relative#/}
  current=$root
  while [ -n "$relative" ]; do
    component=${relative%%/*}
    if [ "$component" = "$relative" ]; then
      relative=''
    else
      relative=${relative#*/}
    fi
    current="$current/$component"
    [ ! -L "$current" ] || return 1
    if [ -n "$relative" ] && [ -e "$current" ] && [ ! -d "$current" ]; then
      return 1
    fi
  done
}

mm_ensure_directory_below_root() {
  local root=$1
  local directory=$2
  local relative
  local component
  local current
  mm_safe_absolute_path "$root" || return 1
  mm_safe_absolute_path "$directory" || return 1
  case $directory in
    "$root"|"$root"/*) ;;
    *) return 1 ;;
  esac
  [ ! -L "$root" ] || return 1
  if [ ! -e "$root" ]; then
    mkdir -p "$root" || return 1
  fi
  [ -d "$root" ] && [ ! -L "$root" ] || return 1
  relative=${directory#"$root"}
  relative=${relative#/}
  current=$root
  while [ -n "$relative" ]; do
    component=${relative%%/*}
    if [ "$component" = "$relative" ]; then
      relative=''
    else
      relative=${relative#*/}
    fi
    current="$current/$component"
    [ ! -L "$current" ] || return 1
    if [ ! -e "$current" ]; then
      mkdir "$current" || return 1
    fi
    [ -d "$current" ] && [ ! -L "$current" ] || return 1
  done
}

mm_publish_new_file() {
  local temporary=$1
  local destination=$2
  local tab
  local temporary_name
  local temporary_parent
  local temporary_parent_identity
  local temporary_parent_path
  local temporary_absolute
  local temporary_file_identity
  local destination_name
  local destination_parent
  local destination_parent_identity
  local destination_parent_path
  local destination_absolute
  local nested_parent_identity
  local nested_parent_path
  [ -z "$MM_PUBLISH_PENDING_PATH" ] || mm_cleanup_publish_pending || return 1
  [ -f "$temporary" ] && [ ! -L "$temporary" ] || return 1
  tab=$(printf '\t')
  temporary_name=$(basename "$temporary") || return 1
  temporary_parent=$(dirname "$temporary") || return 1
  temporary_parent_identity=$(mm_directory_identity "$temporary_parent") || return 1
  temporary_parent_path=${temporary_parent_identity#*"$tab"}
  [ "$temporary_parent_path" != "$temporary_parent_identity" ] || return 1
  temporary_absolute="$temporary_parent_path/$temporary_name"
  mm_safe_absolute_path "$temporary_absolute" || return 1
  temporary_file_identity=$(mm_file_identity "$temporary") || return 1
  destination_name=$(basename "$destination") || return 1
  destination_parent=$(dirname "$destination") || return 1
  destination_parent_identity=$(mm_directory_identity "$destination_parent") || return 1
  destination_parent_path=${destination_parent_identity#*"$tab"}
  [ "$destination_parent_path" != "$destination_parent_identity" ] || return 1
  destination_absolute="$destination_parent_path/$destination_name"
  mm_safe_absolute_path "$destination_absolute" || return 1
  [ ! -e "$destination" ] && [ ! -L "$destination" ] || return 1
  ln -n "$temporary" "$destination" || return 1
  if [ ! -f "$destination" ] || [ -L "$destination" ]; then
    if [ -d "$destination" ]; then
      nested_parent_identity=$(mm_directory_identity "$destination") || {
        MM_PUBLISH_PENDING_PATH="$destination_absolute/$temporary_name"
        MM_PUBLISH_PENDING_PARENT_IDENTITY=''
        MM_PUBLISH_PENDING_FILE_IDENTITY=$temporary_file_identity
        return 1
      }
      nested_parent_path=${nested_parent_identity#*"$tab"}
      [ "$nested_parent_path" != "$nested_parent_identity" ] || return 1
      MM_PUBLISH_PENDING_PATH="$nested_parent_path/$temporary_name"
      MM_PUBLISH_PENDING_PARENT_IDENTITY=$nested_parent_identity
      MM_PUBLISH_PENDING_FILE_IDENTITY=$temporary_file_identity
      mm_cleanup_publish_pending || mm_cleanup_publish_pending || {
        printf 'mac-maintenance: retained unsafe nested publication: %s\n' "$MM_PUBLISH_PENDING_PATH" >&2
        return 1
      }
    fi
    return 1
  fi
  MM_PUBLISH_PENDING_PATH=$destination_absolute
  MM_PUBLISH_PENDING_PARENT_IDENTITY=$destination_parent_identity
  MM_PUBLISH_PENDING_FILE_IDENTITY=$temporary_file_identity
  [ "$(mm_directory_identity "$destination_parent")" = "$destination_parent_identity" ] || return 1
  [ "$(mm_file_identity "$destination")" = "$temporary_file_identity" ] || return 1
  if ! mm_remove_file_from_validated_parent "$temporary_absolute" "$temporary_parent_identity" "$temporary_file_identity"; then
    mm_cleanup_publish_pending || mm_cleanup_publish_pending || printf 'mac-maintenance: retained failed publication: %s\n' "$MM_PUBLISH_PENDING_PATH" >&2
    return 1
  fi
  [ "$(mm_directory_identity "$destination_parent")" = "$destination_parent_identity" ] || return 1
  [ "$(mm_file_identity "$destination")" = "$temporary_file_identity" ] || return 1
  MM_PUBLISH_PENDING_PATH=''
  MM_PUBLISH_PENDING_PARENT_IDENTITY=''
  MM_PUBLISH_PENDING_FILE_IDENTITY=''
}

mm_cleanup_publish_pending() {
  [ -n "$MM_PUBLISH_PENDING_PATH" ] || return 0
  [ -n "$MM_PUBLISH_PENDING_PARENT_IDENTITY" ] || return 1
  [ -n "$MM_PUBLISH_PENDING_FILE_IDENTITY" ] || return 1
  if mm_remove_file_from_validated_parent "$MM_PUBLISH_PENDING_PATH" "$MM_PUBLISH_PENDING_PARENT_IDENTITY" "$MM_PUBLISH_PENDING_FILE_IDENTITY"; then
    MM_PUBLISH_PENDING_PATH=''
    MM_PUBLISH_PENDING_PARENT_IDENTITY=''
    MM_PUBLISH_PENDING_FILE_IDENTITY=''
    return 0
  fi
  return 1
}

mm_move_replacement() {
  local source=$1
  local destination=$2
  case $(uname -s) in
    Darwin) mv -f -h "$source" "$destination" ;;
    Linux) mv -f -T -- "$source" "$destination" ;;
    *) return 1 ;;
  esac
}

mm_replace_file() {
  local temporary=$1
  local destination=$2
  local tab
  local temporary_name
  local temporary_file_identity
  local destination_name
  local destination_parent
  local destination_parent_identity
  local destination_parent_path
  local destination_absolute
  local nested_parent_identity
  local nested_parent_path
  [ -z "$MM_PUBLISH_PENDING_PATH" ] || mm_cleanup_publish_pending || return 1
  [ -f "$temporary" ] && [ ! -L "$temporary" ] || return 1
  tab=$(printf '\t')
  temporary_name=$(basename "$temporary") || return 1
  temporary_file_identity=$(mm_file_identity "$temporary") || return 1
  destination_name=$(basename "$destination") || return 1
  destination_parent=$(dirname "$destination") || return 1
  destination_parent_identity=$(mm_directory_identity "$destination_parent") || return 1
  destination_parent_path=${destination_parent_identity#*"$tab"}
  [ "$destination_parent_path" != "$destination_parent_identity" ] || return 1
  destination_absolute="$destination_parent_path/$destination_name"
  mm_safe_absolute_path "$destination_absolute" || return 1
  [ ! -d "$destination" ] && [ ! -L "$destination" ] || return 1
  if [ ! -e "$destination" ]; then
    mm_publish_new_file "$temporary" "$destination"
    return
  fi
  mm_move_replacement "$temporary" "$destination" || return 1
  if [ -d "$destination" ]; then
    nested_parent_identity=$(mm_directory_identity "$destination") || {
      MM_PUBLISH_PENDING_PATH="$destination_absolute/$temporary_name"
      MM_PUBLISH_PENDING_PARENT_IDENTITY=''
      MM_PUBLISH_PENDING_FILE_IDENTITY=$temporary_file_identity
      return 1
    }
    nested_parent_path=${nested_parent_identity#*"$tab"}
    [ "$nested_parent_path" != "$nested_parent_identity" ] || return 1
    MM_PUBLISH_PENDING_PATH="$nested_parent_path/$temporary_name"
    MM_PUBLISH_PENDING_PARENT_IDENTITY=$nested_parent_identity
    MM_PUBLISH_PENDING_FILE_IDENTITY=$temporary_file_identity
    mm_cleanup_publish_pending || mm_cleanup_publish_pending || {
      printf 'mac-maintenance: retained unsafe nested replacement: %s\n' "$MM_PUBLISH_PENDING_PATH" >&2
      return 1
    }
    return 1
  fi
  [ -f "$destination" ] && [ ! -L "$destination" ] || return 1
  MM_PUBLISH_PENDING_PATH=$destination_absolute
  MM_PUBLISH_PENDING_PARENT_IDENTITY=$destination_parent_identity
  MM_PUBLISH_PENDING_FILE_IDENTITY=$temporary_file_identity
  [ "$(mm_directory_identity "$destination_parent")" = "$destination_parent_identity" ] || return 1
  [ "$(mm_file_identity "$destination")" = "$temporary_file_identity" ] || return 1
  MM_PUBLISH_PENDING_PATH=''
  MM_PUBLISH_PENDING_PARENT_IDENTITY=''
  MM_PUBLISH_PENDING_FILE_IDENTITY=''
}

mm_atomic_write() {
  local destination=$1
  local root=$2
  local temporary
  local destination_dir
  destination_dir=$(dirname "$destination")
  mm_ensure_directory_below_root "$root" "$destination_dir" || return 1
  mm_path_below_root_has_no_symlinks "$root" "$destination" || return 1
  temporary=$(mm_secure_temp_file "$destination_dir" "$(basename "$destination")") || return 1
  cat > "$temporary" || {
    rm -f "$temporary"
    return 1
  }
  jq -e . "$temporary" >/dev/null 2>&1 || {
    rm -f "$temporary"
    return 1
  }
  mm_replace_file "$temporary" "$destination" || {
    rm -f "$temporary"
    return 1
  }
}
