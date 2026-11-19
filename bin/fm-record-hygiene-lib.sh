# shellcheck shell=bash
record_hygiene_report() {
  local file id output now cutoff archive dir pr seen_prs prior n file_mtime read_timeout read_status exclude
  read_timeout=${FM_RECORD_HYGIENE_READ_TIMEOUT:-10}
  case "$read_timeout" in ''|*[!0-9]*|0) read_timeout=10 ;; esac
  seen_prs=
  now=$(date +%s)
  cutoff=$((now - 86400))
  [ -d "$STATE" ] || return 0
  exclude=$(status_scan_parent_channel_exclude "$STATE")

  for file in "$STATE"/*.status; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    [ "$file" = "$exclude" ] && continue
    id=${file##*/}
    id=${id%.status}
    if [ ! -e "$STATE/$id.meta" ]; then
      file_mtime=$(_fm_status_file_mtime "$file" 2>/dev/null) || file_mtime=
      case "$file_mtime" in ''|*[!0-9]*) continue ;; esac
      if [ "$file_mtime" -lt "$cutoff" ]; then
        echo "RECORD_HYGIENE: status log without metadata older than 24 hours: $id"
        # Archive only in the locked, mutating bootstrap pass. Detect-only startup
        # must remain read-only.
        if [ "${FM_BOOTSTRAP_DETECT_ONLY:-0}" != 1 ]; then
          case "$id" in ''|.*|*[!A-Za-z0-9._-]*) continue ;; esac
          # shellcheck source=bin/fm-wake-lib.sh
          command -v fm_meta_lock_path >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-wake-lib.sh"
          lock=$(fm_meta_lock_path "$STATE/$id.meta") || continue
          fm_lock_try_acquire "$lock" || continue
          if { [ ! -e "$STATE/$id.meta" ] && [ ! -L "$STATE/$id.meta" ]; } \
            && [ -f "$file" ] && [ ! -L "$file" ]; then
            file_mtime=$(_fm_status_file_mtime "$file" 2>/dev/null) || file_mtime=
            case "$file_mtime" in ''|*[!0-9]*) file_mtime= ;; esac
            if [ -n "$file_mtime" ] && [ "$file_mtime" -lt "$cutoff" ]; then
              # shellcheck disable=SC2153 # DATA is set by the sourcing script (fm-bootstrap.sh).
              mkdir -p -- "$DATA" || { fm_lock_release "$lock"; continue; }
              dir=$(CDPATH='' cd -- "$DATA" && pwd -P) || { fm_lock_release "$lock"; continue; }
              dir="$dir/$id"
              if { [ ! -e "$dir" ] && [ ! -L "$dir" ]; } || { [ -d "$dir" ] && [ ! -L "$dir" ]; }; then
                mkdir -p -- "$dir" || { fm_lock_release "$lock"; continue; }
                archive="$dir/status.log"
                n=0
                while [ -e "$archive" ] || [ -L "$archive" ]; do
                  n=$((n + 1))
                  archive="$dir/status.$n.log"
                done
                if mv -- "$file" "$archive"; then
                  # Start status-archive retention at archive time, not at the
                  # orphan's last write, so teardown's 30-day prune keeps it.
                  touch -- "$archive" || echo "RECORD_HYGIENE: could not refresh archived status log time: $id" >&2
                else
                  echo "RECORD_HYGIENE: could not archive orphan status log: $id" >&2
                fi
              fi
            fi
          fi
          fm_lock_release "$lock"
        fi
      fi
    fi
  done

  for file in "$STATE"/*.meta; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    id=${file##*/}
    id=${id%.meta}
    [ "$(fm_meta_get "$file" kind)" = secondmate ] && continue
    [ -n "$(fm_meta_get "$file" remote_host)" ] && continue
    if [ -z "$(fm_meta_get "$file" window)" ]; then
      echo "RECORD_HYGIENE: metadata has no tab: $id"
    fi
    pr=$(sed -n 's/^pr=//p' "$file" | head -1)
    [ -n "$pr" ] || continue
    prior=$(printf '%s' "$seen_prs" | awk -F '\t' -v pr="$pr" '$1 == pr { print $2; exit }')
    if [ -n "$prior" ]; then
      echo "RECORD_HYGIENE: duplicate PR $pr in records: $prior, $id"
    else
      seen_prs="$(printf '%s\t%s' "$pr" "$id")"$'\n'"$seen_prs"
    fi
  done

  if command -v tasks-axi >/dev/null 2>&1 && [ -d "$DATA" ]; then
    output=$(FM_TASKS_AXI_TIMEOUT="$read_timeout" fm_backlog_row_list "$DATA" --state in_flight 2>&1)
    read_status=$?
    if fm_timed_out "$read_status"; then
      echo "RECORD_HYGIENE: In-flight backlog read timed out after ${read_timeout}s"
      return 0
    elif [ "$read_status" -ne 0 ]; then
      echo "RECORD_HYGIENE: In-flight backlog read failed (exit=$read_status): $(printf '%s' "$output" | head -1)"
      return 0
    fi
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      case "$id" in
        */*) echo "RECORD_HYGIENE: In-flight backlog row without metadata: $id" ;;
        *) [ -f "$STATE/$id.meta" ] && [ ! -L "$STATE/$id.meta" ] || echo "RECORD_HYGIENE: In-flight backlog row without metadata: $id" ;;
      esac
    done < <(printf '%s\n' "$output" | awk '
      /^tasks\[[0-9][0-9]*\]\{/ { rows=1; next }
      rows && /^[[:space:]]/ {
        sub(/^[[:space:]]+/, "")
        if (substr($0, 1, 1) == "\"") {
          value = substr($0, 2)
          gsub(/""/, "\034", value)
          sub(/".*/, "", value)
          gsub(/\034/, "\"", value)
        } else {
          sub(/,.*/, "")
          value = $0
        }
        if (value != "") print value
        next
      }
      { rows=0 }
    ')
  fi
}

# Retire the sibling records that name a pool slot whose owner claim gives it to
# <holder-id>. The claim is the one proof of who holds a slot, so with no claim,
# a foreign claim, or an unreadable one nothing is retired. Only a non-secondmate
# record in <state-dir> naming the slot in worktree= is retirable; any other
# record there naming it (a secondmate, or a home= match) makes this return 1
# before anything moves. Records in other homes are never read here. A lock or move
# failure part way leaves the siblings already retired in place. Retiring moves the
# record to <data-dir>/<id>/retired-slot[.N].meta and touches no process, copy,
# claim, or status log. Returns 0 when every sibling was retired.
record_hygiene_retire_duplicate_slot() {  # <slot> <holder-id> <state-dir> <data-dir>
  local slot=$1 holder=$2 state=$3 data=$4
  local meta id path field lock status recheck
  local -a retire=()
  slot=$(CDPATH='' cd -P -- "$slot" 2>/dev/null && pwd -P) || return 1
  fm_treehouse_slot_owner_state "$slot" "$holder"
  [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || return 1
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    [ "$id" != "$holder" ] || continue
    for field in worktree home; do
      path=$(fm_meta_get "$meta" "$field")
      [ -n "$path" ] || continue
      [ "$(CDPATH='' cd -P -- "$path" 2>/dev/null && pwd -P)" = "$slot" ] || continue
      if [ "$field" != worktree ] || [ "$(fm_meta_get "$meta" kind)" = secondmate ]; then
        return 1
      fi
      case "$id" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
      retire+=("$id")
      break
    done
  done
  for id in ${retire[@]+"${retire[@]}"}; do
    lock=$(fm_meta_lock_path "$state/$id.meta") || return 1
    fm_lock_try_acquire "$lock" || return 1
    status=1
    # Re-prove under the lock: the claim and the record were read before it.
    fm_treehouse_slot_owner_state "$slot" "$holder"
    recheck=$(fm_meta_get "$state/$id.meta" worktree)
    if [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] && [ -n "$recheck" ] \
      && [ "$(fm_meta_get "$state/$id.meta" kind)" != secondmate ] \
      && [ "$(CDPATH='' cd -P -- "$recheck" 2>/dev/null && pwd -P)" = "$slot" ]; then
      status=0
      _record_hygiene_archive_slot_record "$state/$id.meta" "$data/$id" || status=1
    fi
    fm_lock_release "$lock"
    [ "$status" -eq 0 ] || return 1
    echo "warning: task $id's record named pool slot $slot, which task $holder claims; $id's record was retired to $FM_RECORD_HYGIENE_ARCHIVE and no process, copy, or claim was touched." >&2
  done
  return 0
}

# Move <meta> to the first free <dir>/retired-slot[.N].meta, setting
# FM_RECORD_HYGIENE_ARCHIVE. Caller holds the record's lock.
_record_hygiene_archive_slot_record() {  # <meta> <dir>
  local meta=$1 dir=$2 archive n=0
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  if [ -e "$dir" ]; then
    [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  fi
  mkdir -p -- "$dir" || return 1
  archive=$dir/retired-slot.meta
  while [ -e "$archive" ] || [ -L "$archive" ]; do
    n=$((n + 1))
    archive=$dir/retired-slot.$n.meta
  done
  mv -n -- "$meta" "$archive" || return 1
  [ ! -e "$meta" ] || return 1
  FM_RECORD_HYGIENE_ARCHIVE=$archive
}
