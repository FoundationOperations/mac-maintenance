#!/bin/bash
# Preview-first installer. Writes only below the selected prefix and LaunchAgents directory.
set -u

SOURCE_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SOURCE_ROOT/lib/common.sh"

PREFIX=${MAC_MAINTENANCE_INSTALL_PREFIX:-/usr/local}
LAUNCH_AGENTS=${MAC_MAINTENANCE_LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}
CONFIRMED=0

while [ $# -gt 0 ]; do
  case $1 in
    --prefix)
      [ $# -ge 2 ] || mm_die_usage '--prefix requires a path'
      PREFIX=$2
      shift 2
      ;;
    --launch-agents)
      [ $# -ge 2 ] || mm_die_usage '--launch-agents requires a path'
      LAUNCH_AGENTS=$2
      shift 2
      ;;
    --preview) CONFIRMED=0; shift ;;
    --confirm) CONFIRMED=1; shift ;;
    *) mm_die_usage "unknown installer argument: $1" ;;
  esac
done

mm_safe_absolute_path "$PREFIX" || mm_die_usage 'prefix must be an absolute path without dot segments'
mm_safe_absolute_path "$LAUNCH_AGENTS" || mm_die_usage 'LaunchAgents destination must be an absolute path without dot segments'
case "$LAUNCH_AGENTS" in
  "$HOME"/*/LaunchAgents) ;;
  *) mm_die_usage 'LaunchAgents destination must be a user directory named LaunchAgents' ;;
esac

SOURCE_LAYER_CATALOG=$MM_LAYER_CATALOG
mm_validate_layer_catalog "$SOURCE_LAYER_CATALOG" "$SOURCE_ROOT/lib/mac-maintenance.d" || {
  printf 'install.sh: invalid layer catalog: %s\n' "$SOURCE_LAYER_CATALOG" >&2
  exit 1
}

DESTINATION_PLIST="$LAUNCH_AGENTS/com.foundationoperations.mac-maintenance.weekly.plist"
MANIFEST="$PREFIX/share/mac-maintenance/install-manifest.tsv"
LAYER_INSTALL_PATHS=''
while IFS="$(printf '\t')" read -r layer_name config_key layer_script; do
  if [ -z "$layer_name" ] || [ -z "$config_key" ] || [ -z "$layer_script" ]; then continue; fi
  LAYER_INSTALL_PATHS="$LAYER_INSTALL_PATHS
$PREFIX/share/mac-maintenance/lib/mac-maintenance.d/$layer_script"
done < "$SOURCE_LAYER_CATALOG"
INSTALL_PATHS="
$PREFIX/bin/mac-maintenance
$PREFIX/share/mac-maintenance/lib/common.sh
$PREFIX/share/mac-maintenance/lib/reports.sh
$PREFIX/share/mac-maintenance/lib/layers.tsv
$LAYER_INSTALL_PATHS
$PREFIX/share/mac-maintenance/config/example.conf
$PREFIX/share/mac-maintenance/launchd/com.foundationoperations.mac-maintenance.weekly.plist
$PREFIX/share/mac-maintenance/uninstall.sh
$MANIFEST"

if [ "$CONFIRMED" != 1 ]; then
  printf '%s\n' "$INSTALL_PATHS" | sed '/^$/d; s/^/would install: /'
  exit 0
fi

while IFS= read -r DESTINATION; do
  [ -n "$DESTINATION" ] || continue
  mm_path_below_root_has_no_symlinks "$PREFIX" "$DESTINATION" || {
    printf 'install.sh: unsafe symlinked path: %s\n' "$DESTINATION" >&2
    exit 1
  }
  if [ -e "$DESTINATION" ] || [ -L "$DESTINATION" ]; then mm_die_usage "refusing to overwrite existing path: $DESTINATION"; fi
done <<EOF_INSTALL_PATHS
$INSTALL_PATHS
EOF_INSTALL_PATHS

CREATED_PATHS=''
CREATED_PATH_IDENTITIES=''
CREATED_FILE_IDENTITIES=''
ACTIVE_TEMP_FILE=''
ACTIVE_TEMP_PARENT_IDENTITY=''
ACTIVE_TEMP_FILE_IDENTITY=''
PENDING_PATH=''
PENDING_PARENT_IDENTITY=''
PENDING_FILE_IDENTITY=''
INSTALL_CHILD_PID=''
PUBLICATION_TRANSITION=0
DEFERRED_SIGNAL_STATUS=''
PUBLISH_DESTINATION_OWNED=0
record_created() {
  local path=$1
  local parent_identity=$2
  local file_identity=$3
  if [ -n "$CREATED_PATHS" ]; then
    CREATED_PATHS="$CREATED_PATHS
$path"
    CREATED_PATH_IDENTITIES="$CREATED_PATH_IDENTITIES
$path	$parent_identity"
    CREATED_FILE_IDENTITIES="$CREATED_FILE_IDENTITIES
$path	$file_identity"
  else
    CREATED_PATHS=$path
    CREATED_PATH_IDENTITIES="$path	$parent_identity"
    CREATED_FILE_IDENTITIES="$path	$file_identity"
  fi
}

created_parent_identity() {
  local wanted=$1
  local created_path
  local inode
  local physical
  while IFS="$(printf '\t')" read -r created_path inode physical; do
    if [ "$created_path" = "$wanted" ]; then
      printf '%s\t%s\n' "$inode" "$physical"
      return 0
    fi
  done <<EOF_CREATED_IDENTITIES
$CREATED_PATH_IDENTITIES
EOF_CREATED_IDENTITIES
  return 1
}

created_file_identity() {
  local wanted=$1
  local created_path
  local file_identity
  while IFS="$(printf '\t')" read -r created_path file_identity; do
    if [ "$created_path" = "$wanted" ]; then
      printf '%s\n' "$file_identity"
      return 0
    fi
  done <<EOF_CREATED_FILE_IDENTITIES
$CREATED_FILE_IDENTITIES
EOF_CREATED_FILE_IDENTITIES
  return 1
}

remove_transaction_file() {
  local path=$1
  local parent_identity=$2
  local file_identity=$3
  mm_path_below_root_has_no_symlinks "$PREFIX" "$path" || return 1
  mm_remove_file_from_validated_parent "$path" "$parent_identity" "$file_identity"
}

remove_bound_owned_file() {
  local basename=$1
  local file_identity=$2
  [ ! -L "$basename" ] || return 1
  [ -e "$basename" ] || return 0
  [ -f "$basename" ] || return 1
  [ "$(mm_file_identity "$basename")" = "$file_identity" ] || return 1
  rm -f -- "$basename"
}

cleanup_active_bound_file() {
  local basename=$1
  local file_identity=$2
  if remove_bound_owned_file "$basename" "$file_identity"; then
    ACTIVE_TEMP_FILE=''
    ACTIVE_TEMP_PARENT_IDENTITY=''
    ACTIVE_TEMP_FILE_IDENTITY=''
    return 0
  fi
  return 1
}

publish_bound_file() {
  local temporary_name=$1
  local destination_name=$2
  local file_identity=$3
  local nested_temporary
  PUBLISH_DESTINATION_OWNED=0
  [ "$(mm_file_identity "$temporary_name")" = "$file_identity" ] || return 1
  [ ! -e "$destination_name" ] && [ ! -L "$destination_name" ] || return 1
  ln -n "$temporary_name" "$destination_name" || return 1
  if [ -d "$destination_name" ]; then
    nested_temporary="$destination_name/$temporary_name"
    PENDING_PATH="${ACTIVE_TEMP_FILE%/*}/$nested_temporary"
    PENDING_PARENT_IDENTITY=''
    PENDING_FILE_IDENTITY=$file_identity
    PENDING_PARENT_IDENTITY=$(mm_directory_identity "$destination_name") || return 1
    if remove_transaction_file "$PENDING_PATH" "$PENDING_PARENT_IDENTITY" "$PENDING_FILE_IDENTITY"; then
      PENDING_PATH=''
      PENDING_PARENT_IDENTITY=''
      PENDING_FILE_IDENTITY=''
    else
      return 1
    fi
    return 1
  fi
  [ ! -L "$destination_name" ] && [ -f "$destination_name" ] || return 1
  [ "$(mm_file_identity "$destination_name")" = "$file_identity" ] || return 1
  PUBLISH_DESTINATION_OWNED=1
  remove_bound_owned_file "$temporary_name" "$file_identity" || return 1
  if [ "$(mm_file_identity "$destination_name")" != "$file_identity" ]; then
    PUBLISH_DESTINATION_OWNED=0
    return 1
  fi
}

finish_publication_transition() {
  local deferred_status
  PUBLICATION_TRANSITION=0
  deferred_status=$DEFERRED_SIGNAL_STATUS
  DEFERRED_SIGNAL_STATUS=''
  if [ -n "$deferred_status" ]; then
    interrupt_install "$deferred_status"
  fi
}

rollback_install() {
  local rollback_status=0
  local created_path
  local parent_identity
  local file_identity
  if [ -n "$ACTIVE_TEMP_FILE" ]; then
    if ! remove_transaction_file "$ACTIVE_TEMP_FILE" "$ACTIVE_TEMP_PARENT_IDENTITY" "$ACTIVE_TEMP_FILE_IDENTITY"; then
      printf 'install.sh: rollback retained unsafe temporary path %s\n' "$ACTIVE_TEMP_FILE" >&2
      rollback_status=1
    else
      ACTIVE_TEMP_FILE=''
      ACTIVE_TEMP_PARENT_IDENTITY=''
      ACTIVE_TEMP_FILE_IDENTITY=''
    fi
  fi
  if [ -n "$PENDING_PATH" ]; then
    if ! remove_transaction_file "$PENDING_PATH" "$PENDING_PARENT_IDENTITY" "$PENDING_FILE_IDENTITY"; then
      printf 'install.sh: rollback retained unsafe pending path %s\n' "$PENDING_PATH" >&2
      rollback_status=1
    else
      PENDING_PATH=''
      PENDING_PARENT_IDENTITY=''
      PENDING_FILE_IDENTITY=''
    fi
  fi
  while IFS= read -r created_path; do
    [ -n "$created_path" ] || continue
    parent_identity=$(created_parent_identity "$created_path") || parent_identity=''
    file_identity=$(created_file_identity "$created_path") || file_identity=''
    if [ -z "$parent_identity" ] || [ -z "$file_identity" ] || ! remove_transaction_file "$created_path" "$parent_identity" "$file_identity"; then
      printf 'install.sh: rollback retained unsafe or changed path %s\n' "$created_path" >&2
      rollback_status=1
    fi
  done <<EOF_CREATED_PATHS
$CREATED_PATHS
EOF_CREATED_PATHS
  return "$rollback_status"
}

interrupt_install() {
  local signal_status=$1
  local process_group
  local group_wait=0
  if [ "$PUBLICATION_TRANSITION" = 1 ]; then
    [ -n "$DEFERRED_SIGNAL_STATUS" ] || DEFERRED_SIGNAL_STATUS=$signal_status
    return 0
  fi
  trap - HUP INT TERM
  if [ -n "$INSTALL_CHILD_PID" ]; then
    process_group=$INSTALL_CHILD_PID
    kill -TERM -- "-$process_group" 2>/dev/null || kill -TERM "$INSTALL_CHILD_PID" 2>/dev/null || true
    sleep 0.1
    kill -KILL -- "-$process_group" 2>/dev/null || kill -KILL "$INSTALL_CHILD_PID" 2>/dev/null || true
    wait "$INSTALL_CHILD_PID" 2>/dev/null || true
    while kill -0 -- "-$process_group" 2>/dev/null && [ "$group_wait" -lt 100 ]; do
      sleep 0.01
      group_wait=$((group_wait + 1))
    done
    if kill -0 -- "-$process_group" 2>/dev/null; then
      printf 'install.sh: copy process group %s did not terminate; retaining transaction state\n' "$process_group" >&2
      exit 1
    fi
    INSTALL_CHILD_PID=''
  fi
  rollback_install || printf '%s\n' 'install.sh: interrupted rollback was incomplete' >&2
  exit "$signal_status"
}

install_file() {
  local source_file=$1
  local destination_file=$2
  local file_mode=$3
  local destination_parent=${destination_file%/*}
  local destination_name=${destination_file##*/}
  local temporary_file
  local temporary_name
  local parent_identity
  local file_identity
  local original_directory
  mm_ensure_directory_below_root "$PREFIX" "$destination_parent" || return 1
  mm_path_below_root_has_no_symlinks "$PREFIX" "$destination_file" || return 1
  parent_identity=$(mm_directory_identity "$destination_parent") || return 1
  original_directory=$(pwd -P) || return 1
  cd -P "$destination_parent" || return 1
  [ "$(mm_directory_identity .)" = "$parent_identity" ] || { cd "$original_directory" || return 1; return 1; }
  temporary_file=$(mm_secure_temp_file . "$destination_name") || { cd "$original_directory" || return 1; return 1; }
  temporary_name=${temporary_file#./}
  file_identity=$(mm_file_identity "$temporary_name") || { cd "$original_directory" || return 1; return 1; }
  ACTIVE_TEMP_FILE="$destination_parent/$temporary_name"
  ACTIVE_TEMP_PARENT_IDENTITY=$parent_identity
  ACTIVE_TEMP_FILE_IDENTITY=$file_identity
  set -m
  cp "$source_file" "$temporary_name" &
  INSTALL_CHILD_PID=$!
  set +m
  if wait "$INSTALL_CHILD_PID"; then
    INSTALL_CHILD_PID=''
  else
    INSTALL_CHILD_PID=''
    remove_bound_owned_file "$temporary_name" "$file_identity" || return 1
    ACTIVE_TEMP_FILE=''
    ACTIVE_TEMP_PARENT_IDENTITY=''
    ACTIVE_TEMP_FILE_IDENTITY=''
    cd "$original_directory" || return 1
    return 1
  fi
  if [ "$(mm_directory_identity .)" != "$parent_identity" ]; then
    remove_bound_owned_file "$temporary_name" "$file_identity" || return 1
    ACTIVE_TEMP_FILE=''
    ACTIVE_TEMP_PARENT_IDENTITY=''
    ACTIVE_TEMP_FILE_IDENTITY=''
    cd "$original_directory" || return 1
    return 1
  fi
  chmod "$file_mode" "$temporary_name" || {
    remove_bound_owned_file "$temporary_name" "$file_identity" || return 1
    ACTIVE_TEMP_FILE=''
    ACTIVE_TEMP_PARENT_IDENTITY=''
    ACTIVE_TEMP_FILE_IDENTITY=''
    cd "$original_directory" || return 1
    return 1
  }
  PUBLICATION_TRANSITION=1
  if ! publish_bound_file "$temporary_name" "$destination_name" "$file_identity"; then
    if [ "$PUBLISH_DESTINATION_OWNED" = 1 ]; then
      PENDING_PATH=$destination_file
      PENDING_PARENT_IDENTITY=$parent_identity
      PENDING_FILE_IDENTITY=$file_identity
    fi
    if remove_bound_owned_file "$temporary_name" "$file_identity"; then
      ACTIVE_TEMP_FILE=''
      ACTIVE_TEMP_PARENT_IDENTITY=''
      ACTIVE_TEMP_FILE_IDENTITY=''
    fi
    finish_publication_transition
    PUBLISH_DESTINATION_OWNED=0
    cd "$original_directory" || return 1
    return 1
  fi
  PENDING_PATH=$destination_file
  PENDING_PARENT_IDENTITY=$parent_identity
  PENDING_FILE_IDENTITY=$file_identity
  ACTIVE_TEMP_FILE=''
  ACTIVE_TEMP_PARENT_IDENTITY=''
  ACTIVE_TEMP_FILE_IDENTITY=''
  finish_publication_transition
  PUBLISH_DESTINATION_OWNED=0
  if [ "$(mm_directory_identity .)" != "$parent_identity" ] || [ "$(mm_directory_identity "$destination_parent")" != "$parent_identity" ]; then
    if remove_bound_owned_file "$destination_name" "$file_identity"; then
      PENDING_PATH=''
      PENDING_PARENT_IDENTITY=''
      PENDING_FILE_IDENTITY=''
    fi
    cd "$original_directory" || return 1
    return 1
  fi
  cd "$original_directory" || return 1
  record_created "$destination_file" "$parent_identity" "$file_identity"
  PENDING_PATH=''
  PENDING_PARENT_IDENTITY=''
  PENDING_FILE_IDENTITY=''
}

validate_created_paths_stable() {
  local created_path
  local parent_identity
  local file_identity
  while IFS= read -r created_path; do
    [ -n "$created_path" ] || continue
    parent_identity=$(created_parent_identity "$created_path") || return 1
    file_identity=$(created_file_identity "$created_path") || return 1
    mm_path_below_root_has_no_symlinks "$PREFIX" "$created_path" || return 1
    [ -f "$created_path" ] && [ ! -L "$created_path" ] || return 1
    [ "$(mm_directory_identity "${created_path%/*}")" = "$parent_identity" ] || return 1
    [ "$(mm_file_identity "$created_path")" = "$file_identity" ] || return 1
  done <<EOF_CREATED_PATHS
$CREATED_PATHS
EOF_CREATED_PATHS
}

trap 'interrupt_install 129' HUP
trap 'interrupt_install 130' INT
trap 'interrupt_install 143' TERM

install_file "$SOURCE_ROOT/bin/mac-maintenance" "$PREFIX/bin/mac-maintenance" 0755 || { rollback_install; exit 1; }
install_file "$SOURCE_ROOT/lib/common.sh" "$PREFIX/share/mac-maintenance/lib/common.sh" 0644 || { rollback_install; exit 1; }
install_file "$SOURCE_ROOT/lib/reports.sh" "$PREFIX/share/mac-maintenance/lib/reports.sh" 0644 || { rollback_install; exit 1; }
install_file "$SOURCE_LAYER_CATALOG" "$PREFIX/share/mac-maintenance/lib/layers.tsv" 0644 || { rollback_install; exit 1; }
while IFS="$(printf '\t')" read -r LAYER_NAME CONFIG_KEY LAYER_BASENAME; do
  if [ -z "$LAYER_NAME" ] || [ -z "$CONFIG_KEY" ] || [ -z "$LAYER_BASENAME" ]; then continue; fi
  install_file "$SOURCE_ROOT/lib/mac-maintenance.d/$LAYER_BASENAME" "$PREFIX/share/mac-maintenance/lib/mac-maintenance.d/$LAYER_BASENAME" 0755 || { rollback_install; exit 1; }
done < "$SOURCE_LAYER_CATALOG"
install_file "$SOURCE_ROOT/config/example.conf" "$PREFIX/share/mac-maintenance/config/example.conf" 0644 || { rollback_install; exit 1; }
install_file "$SOURCE_ROOT/launchd/com.foundationoperations.mac-maintenance.weekly.plist" "$PREFIX/share/mac-maintenance/launchd/com.foundationoperations.mac-maintenance.weekly.plist" 0644 || { rollback_install; exit 1; }
install_file "$SOURCE_ROOT/uninstall.sh" "$PREFIX/share/mac-maintenance/uninstall.sh" 0755 || { rollback_install; exit 1; }

validate_created_paths_stable || { rollback_install; exit 1; }
MANIFEST_PARENT=${MANIFEST%/*}
MANIFEST_NAME=${MANIFEST##*/}
mm_ensure_directory_below_root "$PREFIX" "$MANIFEST_PARENT" || { rollback_install; exit 1; }
mm_path_below_root_has_no_symlinks "$PREFIX" "$MANIFEST" || { rollback_install; exit 1; }
MANIFEST_PARENT_IDENTITY=$(mm_directory_identity "$MANIFEST_PARENT") || { rollback_install; exit 1; }
INSTALL_ORIGINAL_DIRECTORY=$(pwd -P) || { rollback_install; exit 1; }
cd -P "$MANIFEST_PARENT" || { rollback_install; exit 1; }
[ "$(mm_directory_identity .)" = "$MANIFEST_PARENT_IDENTITY" ] || { cd "$INSTALL_ORIGINAL_DIRECTORY" || exit 1; rollback_install; exit 1; }
MANIFEST_TEMP=$(mm_secure_temp_file . "$MANIFEST_NAME") || { cd "$INSTALL_ORIGINAL_DIRECTORY" || exit 1; rollback_install; exit 1; }
MANIFEST_TEMP_NAME=${MANIFEST_TEMP#./}
MANIFEST_FILE_IDENTITY=$(mm_file_identity "$MANIFEST_TEMP_NAME") || { cd "$INSTALL_ORIGINAL_DIRECTORY" || exit 1; rollback_install; exit 1; }
ACTIVE_TEMP_FILE="$MANIFEST_PARENT/$MANIFEST_TEMP_NAME"
ACTIVE_TEMP_PARENT_IDENTITY=$MANIFEST_PARENT_IDENTITY
ACTIVE_TEMP_FILE_IDENTITY=$MANIFEST_FILE_IDENTITY
{
  printf 'prefix\t%s\n' "$PREFIX"
  printf 'launch_agent\t%s\n' "$DESTINATION_PLIST"
  printf '%s\n' "$CREATED_PATHS" | while IFS= read -r created_path; do
    [ -n "$created_path" ] && printf 'path\t%s\n' "$created_path"
  done
  printf 'path\t%s\n' "$MANIFEST"
} > "$MANIFEST_TEMP_NAME" || { cleanup_active_bound_file "$MANIFEST_TEMP_NAME" "$MANIFEST_FILE_IDENTITY" || true; cd "$INSTALL_ORIGINAL_DIRECTORY" || exit 1; rollback_install; exit 1; }
chmod 0644 "$MANIFEST_TEMP_NAME" || {
  cleanup_active_bound_file "$MANIFEST_TEMP_NAME" "$MANIFEST_FILE_IDENTITY" || true
  cd "$INSTALL_ORIGINAL_DIRECTORY" || exit 1
  rollback_install
  exit 1
}
validate_created_paths_stable || { cleanup_active_bound_file "$MANIFEST_TEMP_NAME" "$MANIFEST_FILE_IDENTITY" || true; cd "$INSTALL_ORIGINAL_DIRECTORY" || exit 1; rollback_install; exit 1; }
PUBLICATION_TRANSITION=1
if ! publish_bound_file "$MANIFEST_TEMP_NAME" "$MANIFEST_NAME" "$MANIFEST_FILE_IDENTITY"; then
  if [ "$PUBLISH_DESTINATION_OWNED" = 1 ]; then
    PENDING_PATH=$MANIFEST
    PENDING_PARENT_IDENTITY=$MANIFEST_PARENT_IDENTITY
    PENDING_FILE_IDENTITY=$MANIFEST_FILE_IDENTITY
  fi
  cleanup_active_bound_file "$MANIFEST_TEMP_NAME" "$MANIFEST_FILE_IDENTITY" || true
  finish_publication_transition
  PUBLISH_DESTINATION_OWNED=0
  cd "$INSTALL_ORIGINAL_DIRECTORY" || exit 1
  rollback_install
  exit 1
fi
PENDING_PATH=$MANIFEST
PENDING_PARENT_IDENTITY=$MANIFEST_PARENT_IDENTITY
PENDING_FILE_IDENTITY=$MANIFEST_FILE_IDENTITY
ACTIVE_TEMP_FILE=''
ACTIVE_TEMP_PARENT_IDENTITY=''
ACTIVE_TEMP_FILE_IDENTITY=''
finish_publication_transition
PUBLISH_DESTINATION_OWNED=0
if [ "$(mm_directory_identity .)" != "$MANIFEST_PARENT_IDENTITY" ] || [ "$(mm_directory_identity "$MANIFEST_PARENT")" != "$MANIFEST_PARENT_IDENTITY" ]; then
  if remove_bound_owned_file "$MANIFEST_NAME" "$MANIFEST_FILE_IDENTITY"; then
    PENDING_PATH=''
    PENDING_PARENT_IDENTITY=''
    PENDING_FILE_IDENTITY=''
  fi
  cd "$INSTALL_ORIGINAL_DIRECTORY" || exit 1
  rollback_install
  exit 1
fi
cd "$INSTALL_ORIGINAL_DIRECTORY" || { rollback_install; exit 1; }
trap - HUP INT TERM
PENDING_PATH=''
PENDING_PARENT_IDENTITY=''
PENDING_FILE_IDENTITY=''

printf 'installed mac-maintenance under %s\n' "$PREFIX"
printf 'example configuration: %s\n' "$PREFIX/share/mac-maintenance/config/example.conf"
printf 'create an active configuration before apply: %s\n' "$PREFIX/etc/mac-maintenance.conf"
printf 'schedule not installed; preview with: %s/bin/mac-maintenance install-schedule --preview\n' "$PREFIX"
