#!/usr/bin/env bash
# Mirror adapter for a task whose terminal runs on an hc machine, for the
# generic process-event runner. Design: data/hc-remote-design/report.md
# sections 4 and 8; the shape follows bin/fm-procevent-remote-reply.sh.
#
# Usage:
#   fm-procevent-hc-machine.sh arm <task-id>
#   fm-procevent-hc-machine.sh handle <task-id> <sequence> <result-file>
#   fm-procevent-hc-machine.sh autohandle <source-id> <sequence> <result-file>
#   fm-procevent-hc-machine.sh ingest <task-id> <result-file> [sequence]
#   fm-procevent-hc-machine.sh classify <result-file>
#   fm-procevent-hc-machine.sh terminal <result-file>
#   fm-procevent-hc-machine.sh self-announcing
#   fm-procevent-hc-machine.sh source-id <task-id>
#   fm-procevent-hc-machine.sh relisten
#   fm-procevent-hc-machine.sh pull-report <task-id>
#   fm-procevent-hc-machine.sh retire <task-id>
#
# `arm` registers one blocking source per task. The source calls the host's
# `fm-worker-host.sh wait` through `hc exec --on <machine>` from the cursor this
# adapter keeps, and hands the runner one validated result. `autohandle` applies
# that result to this home's state files:
#   - status lines, through the shared de-duplicating ingest
#     (bin/fm-status-ingest-lib.sh), then the fleet-ledger append
#   - the busy state, through bin/fm-busy-event.sh apply, so its generation
#     rules hold
#   - a plain touch of state/<id>.turn-ended when the host's stamp advances;
#     the host's time is never copied or set
#   - the host's handled/ mirror: records the worker acknowledged move into
#     this home's inbox handled/ directory
#   - the task report, pulled once after a done line arrives
# Every applied byte lands in state/<id>.status or a sibling state file, so the
# runner's one signal-scan wake announces it (`self-announcing`).
#
# Everything the host returns is data. The source accepts one strict JSON
# object of at most MAX_WAIT_BYTES, checks every field's type, range and shape,
# and re-emits only the fields it knows. A delta payload is checked against its
# committed length and SHA-256. Nothing from the host is run, and only
# state/<id>.* and data/<id>/report.md are written here.
#
# A continuity break is escalated with a keyed `blocked` line and the source is
# not re-armed. `retire` drops the registration and the cursor.
#
# A source that cannot reach the machine returns a nonzero status without a
# result, so the registration stays for reconciliation. The first failure time
# is kept; after UNREACHABLE_SECONDS of continuous failure one keyed `blocked`
# line is appended, and a later success appends the matching `resolved` line.
#
# The gateway token is refreshed per machine every TOKEN_SECONDS from the
# source: FM_HC_MACHINE_TOKEN_CMD (default `cosmos llm-token`) writes the token
# to a private temporary file, which is then written to the host's token file
# (FM_HC_MACHINE_TOKEN_PATH, default <host_home>/state/gateway-token) through
# `hc file write --on` with the token on stdin only, never in argv or output.
#
# Record fields (the Mac task record, design section 4.2): hc_session,
# hc_machine, host_home. FM_HC_MACHINE_NOW injects the clock for tests.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CURSOR_DIR="$STATE/hc-machine"
WAIT_SECONDS=${FM_HC_MACHINE_WAIT_SECONDS:-55}
EXEC_TIMEOUT=${FM_HC_MACHINE_EXEC_TIMEOUT:-70}
MAX_WAIT_BYTES=${FM_HC_MACHINE_MAX_WAIT_BYTES:-262144}
MAX_PAYLOAD_BYTES=${FM_HC_MACHINE_MAX_PAYLOAD_BYTES:-65536}
MAX_REPORT_BYTES=${FM_HC_MACHINE_MAX_REPORT_BYTES:-262144}
UNREACHABLE_SECONDS=${FM_HC_MACHINE_UNREACHABLE_SECONDS:-600}
TOKEN_SECONDS=${FM_HC_MACHINE_TOKEN_SECONDS:-2400}
WINDOW_CLOSED_EMPTY=75
ZERO_HASH=0000000000000000000000000000000000000000000000000000000000000000

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-status-ingest-lib.sh
. "$SCRIPT_DIR/fm-status-ingest-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

TMP_PATHS=()
cleanup_temp_paths() {
  [ "${#TMP_PATHS[@]}" -eq 0 ] || rm -rf -- "${TMP_PATHS[@]}"
}
trap cleanup_temp_paths EXIT

new_temp() { # file|dir -> echoes the path, registered for cleanup
  local path
  if [ "$1" = dir ]; then
    path=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-hc-machine.XXXXXX") || return 1
  else
    path=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-hc-machine.XXXXXX") || return 1
  fi
  TMP_PATHS+=("$path")
  printf '%s\n' "$path"
}

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    die "no SHA-256 tool is available"
  fi
}

now() { printf '%s\n' "${FM_HC_MACHINE_NOW:-$(date +%s)}"; }

validate_id() {
  case "$1" in ''|*[!A-Za-z0-9._-]*|[!A-Za-z0-9]*) die "invalid task id: $1" ;; esac
}

source_id() { validate_id "$1"; printf 'hc-machine-%s\n' "$1"; }

cursor_path() { printf '%s/%s.cursor\n' "$CURSOR_DIR" "$1"; }
receipt_path() { printf '%s/%s.%s.ingested\n' "$CURSOR_DIR" "$1" "$2"; }
unreachable_path() { printf '%s/%s.unreachable\n' "$CURSOR_DIR" "$1"; }
retirement_path() { printf '%s/%s.retirements\n' "$CURSOR_DIR" "$1"; }
source_record_path() { printf '%s/.hc-machine-mirrored-%s\n' "$STATE" "$1"; }
ingest_lock_path() { printf '%s/.hc-machine-%s.lock\n' "$STATE" "$1"; }

load_hc() {
  command -v fm_backend_hc_cli >/dev/null 2>&1 && return 0
  fm_backend_source hc >/dev/null 2>&1 || die "cannot load the hc backend"
}

# Reads the Mac task record. Sets SESSION, MACHINE and HOST_HOME, each
# checked against the shape its use needs.
read_record() { # <id>
  local meta="$STATE/$1.meta"
  load_hc
  [ -f "$meta" ] && [ ! -L "$meta" ] || die "task $1 has no task record"
  SESSION=$(fm_meta_get "$meta" hc_session)
  MACHINE=$(fm_meta_get "$meta" hc_machine)
  HOST_HOME=$(fm_meta_get "$meta" host_home)
  [ -n "$MACHINE" ] || die "task $1 is not a machine task (no hc_machine)"
  fm_backend_hc_atom_valid "$SESSION" || die "task $1 has an invalid hc_session"
  fm_backend_hc_atom_valid "$MACHINE" || die "task $1 has an invalid hc_machine"
  case "$HOST_HOME" in
    /*) ;;
    *) die "task $1 has an invalid host_home" ;;
  esac
  case "$HOST_HOME" in *[!A-Za-z0-9._/-]*|*/../*|*/..) die "task $1 has an invalid host_home" ;; esac
}

# --- cursor --------------------------------------------------------------
# One small key=value file: the status offset and prefix digest, the last
# applied snapshot digest, the last applied busy-state digest, the highest
# turn-ended stamp applied, and whether the report was pulled.
read_cursor() { # <id>
  local path line key value
  CURSOR_OFFSET=0
  CURSOR_SNAPSHOT=''
  CURSOR_BUSY=''
  CURSOR_TURN=0
  CURSOR_REPORT=0
  path=$(cursor_path "$1")
  CURSOR_HASH=$(sha256_file /dev/null) || die "cannot establish the empty cursor hash"
  [ -e "$path" ] || return 0
  [ -f "$path" ] && [ ! -L "$path" ] || die "cursor is unsafe: $path"
  [ "$(sed -n 's/^schema=//p' "$path")" = fm-hc-machine-cursor.v1 ] || die "cursor has an incompatible schema: $path"
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      offset) case "$value" in ''|*[!0-9]*) die "cursor has an invalid offset: $path" ;; esac; CURSOR_OFFSET=$value ;;
      prefix_sha256) case "$value" in *[!0-9a-f]*|'') die "cursor has an invalid hash: $path" ;; esac
        [ "${#value}" -eq 64 ] || die "cursor has an invalid hash length: $path"; CURSOR_HASH=$value ;;
      snapshot_sha256) case "$value" in *[!0-9a-f]*) die "cursor has an invalid snapshot: $path" ;; esac; CURSOR_SNAPSHOT=$value ;;
      busy_sha256) case "$value" in *[!0-9a-f]*) die "cursor has an invalid busy digest: $path" ;; esac; CURSOR_BUSY=$value ;;
      turn_ended) case "$value" in ''|*[!0-9]*) die "cursor has an invalid turn stamp: $path" ;; esac; CURSOR_TURN=$value ;;
      report_pulled) case "$value" in 0|1) CURSOR_REPORT=$value ;; *) die "cursor has an invalid report flag: $path" ;; esac ;;
    esac
  done < "$path"
}

write_cursor() { # <id>; writes the CURSOR_* variables
  local id=$1 path tmp
  mkdir -p "$CURSOR_DIR" || return 1
  chmod 700 "$CURSOR_DIR" 2>/dev/null || true
  path=$(cursor_path "$id")
  [ ! -L "$path" ] || return 1
  tmp=$(umask 077; mktemp "$CURSOR_DIR/.cursor.XXXXXX") || return 1
  {
    printf 'schema=fm-hc-machine-cursor.v1\n'
    printf 'offset=%s\n' "$CURSOR_OFFSET"
    printf 'prefix_sha256=%s\n' "$CURSOR_HASH"
    printf 'snapshot_sha256=%s\n' "$CURSOR_SNAPSHOT"
    printf 'busy_sha256=%s\n' "$CURSOR_BUSY"
    printf 'turn_ended=%s\n' "$CURSOR_TURN"
    printf 'report_pulled=%s\n' "$CURSOR_REPORT"
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$path"
}

read_count() { # <path> -> echoes the count, 0 when absent
  local path=$1 count
  [ -e "$path" ] || { printf '0\n'; return 0; }
  [ -f "$path" ] && [ ! -L "$path" ] || die "count record is unsafe: $path"
  count=$(sed -n 's/^count=//p' "$path")
  case "$count" in ''|*[!0-9]*) die "count record is invalid: $path" ;; esac
  printf '%s\n' "$count"
}

write_count() { # <path> <count>
  local tmp
  mkdir -p "$CURSOR_DIR" || return 1
  tmp=$(umask 077; mktemp "$CURSOR_DIR/.count.XXXXXX") || return 1
  if ! printf 'count=%s\n' "$2" > "$tmp" || ! mv -f -- "$tmp" "$1"; then
    rm -f -- "$tmp"
    return 1
  fi
}

receipt_matches() { # <id> <seq> <result>
  local path stored
  path=$(receipt_path "$1" "$2")
  [ -e "$path" ] || return 1
  [ -f "$path" ] && [ ! -L "$path" ] || die "ingestion receipt is unsafe: $path"
  stored=$(sed -n 's/^result_sha256=//p' "$path")
  [ "$stored" = "$(sha256_file "$3")" ] || die "result generation conflicts with its ingestion receipt"
}

write_receipt() { # <id> <seq> <result>
  local path tmp
  mkdir -p "$CURSOR_DIR" || return 1
  path=$(receipt_path "$1" "$2")
  tmp=$(umask 077; mktemp "$CURSOR_DIR/.ingested.XXXXXX") || return 1
  if ! printf 'result_sha256=%s\n' "$(sha256_file "$3")" > "$tmp" || ! mv -f -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# --- validation of host output -------------------------------------------
# Reads <raw> and prints one compact JSON object holding only the fields this
# adapter knows, or fails. The reason text loses control characters here.
validate_wait() { # <raw-file> <task-id>
  local size
  size=$(LC_ALL=C wc -c < "$1" | tr -d ' ')
  [ "$size" -le "$MAX_WAIT_BYTES" ] || return 1
  jq -ce --arg id "$2" --argjson max_payload "$MAX_PAYLOAD_BYTES" '
    def hex64: type == "string" and test("^[0-9a-f]{64}$");
    def uint: type == "number" and . >= 0 and . == floor and . < 9007199254740992;
    def delta_ok:
      type == "object"
      and (.from_offset | uint) and (.to_offset | uint) and (.to_offset >= .from_offset)
      and (.to_prefix_sha256 | hex64) and (.payload_sha256 | hex64)
      and (.payload_bytes | uint) and (.payload_bytes <= $max_payload)
      and (.reason | type == "string" and length <= 400)
      and (.payload_b64 | type == "string" and length <= (($max_payload / 3 | ceil) * 4 + 4) and test("^[A-Za-z0-9+/]*={0,2}$"));
    if type == "object"
      and .schema == "fm-worker-host-wait.v1" and .id == $id
      and (.status | IN("delta", "continuity-broken", "snapshot", "idle"))
      and (.snapshot_sha | hex64)
      and (.busy_state == null or (.busy_state | type == "string" and length <= 4096))
      and (.turn_ended == null or (.turn_ended | uint))
      and ((.acknowledged | type) == "array" and (.acknowledged | length) <= 256
           and all(.acknowledged[]; type == "string" and length <= 40 and test("^[0-9]+\\.msg$")))
      and (.report_exists | type == "boolean")
      and ((.status | IN("delta", "continuity-broken")) == (.delta != null))
      and (.delta == null or (.delta | delta_ok))
    then {schema, id, status, snapshot_sha, busy_state, turn_ended, acknowledged, report_exists,
          delta: (if .delta == null then null else
            {from_offset: .delta.from_offset, to_offset: .delta.to_offset,
             to_prefix_sha256: .delta.to_prefix_sha256, payload_sha256: .delta.payload_sha256,
             payload_bytes: .delta.payload_bytes,
             reason: (.delta.reason | explode | map(if . < 32 or . == 127 then 32 else . end) | implode),
             payload_b64: .delta.payload_b64} end)}
    else error("not a valid wait result") end' "$1" 2>/dev/null
}

classify_result() { # <result-file>
  local file=$1 status
  [ -f "$file" ] && [ ! -L "$file" ] || { printf 'malformed\n'; return 0; }
  status=$(jq -r 'select(type == "object" and .schema == "fm-worker-host-wait.v1") | .status' "$file" 2>/dev/null || true)
  case "$status" in
    delta|snapshot|continuity-broken) printf '%s\n' "$status" ;;
    *) printf 'malformed\n' ;;
  esac
}

# --- source ---------------------------------------------------------------
fm_hc_run() { # <session> <args...>
  load_hc
  fm_backend_hc_cli "$@"
}

fm_hc_run_stdin() { # <session> <args...>; keeps the caller's stdin
  load_hc
  fm_backend_hc_env_run "$@"
}

refresh_token() { # <session> <machine> <host-home>
  local session=$1 machine=$2 host=$3 stamp last at tmp path
  stamp="$CURSOR_DIR/machine-$machine.token-at"
  at=$(now)
  if [ -f "$stamp" ]; then
    last=$(sed -n 's/^count=//p' "$stamp")
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ $((at - last)) -ge "$TOKEN_SECONDS" ] || return 0
  fi
  path=${FM_HC_MACHINE_TOKEN_PATH:-$host/state/gateway-token}
  tmp=$(new_temp file) || return 1
  bash -c "${FM_HC_MACHINE_TOKEN_CMD:-cosmos llm-token}" < /dev/null > "$tmp" 2>/dev/null || return 1
  [ -s "$tmp" ] || return 1
  fm_hc_run_stdin "$session" file write --on "$machine" "$path" < "$tmp" >/dev/null 2>&1 || return 1
  write_count "$stamp" "$at"
}

# Appends one keyed line once, stamped through the shared classifier.
append_event() { # <status-file> <line>
  local rc=0
  if status_event_recorded "$1" "$2"; then return 1; fi
  fm_status_ingest_append_once "$1" "$(status_stamp_line "$2")" || rc=$?
  return "$rc"
}

note_unreachable() { # <id> <detail>
  local id=$1 detail=$2 path since notified at status_file rc
  at=$(now)
  path=$(unreachable_path "$id")
  mkdir -p "$CURSOR_DIR" 2>/dev/null || return 0
  since=$at notified=0
  if [ -f "$path" ]; then
    since=$(sed -n 's/^since=//p' "$path")
    notified=$(sed -n 's/^notified=//p' "$path")
    case "$since" in ''|*[!0-9]*) since=$at ;; esac
    [ "$notified" = 1 ] || notified=0
  fi
  if [ "$notified" -eq 0 ] && [ $((at - since)) -ge "$UNREACHABLE_SECONDS" ]; then
    status_file="$STATE/$id.status"
    rc=0
    append_event "$status_file" "blocked [key=hc-machine-unreachable-$id]: machine $MACHINE has been unreachable for $(((at - since) / 60)) minutes ($detail)" || rc=$?
    [ "$rc" -eq 2 ] || notified=1
  fi
  printf 'since=%s\nnotified=%s\n' "$since" "$notified" > "$path.tmp.$$" && mv -f -- "$path.tmp.$$" "$path"
}

note_reachable() { # <id>
  local id=$1 path notified
  path=$(unreachable_path "$id")
  [ -f "$path" ] || return 0
  notified=$(sed -n 's/^notified=//p' "$path")
  if [ "$notified" = 1 ]; then
    append_event "$STATE/$id.status" "resolved [key=hc-machine-unreachable-$id]: machine $MACHINE is reachable again" || true
  fi
  rm -f -- "$path"
}

transport_detail() { # <stderr-file> -> one bounded, control-free line
  local reason
  reason=$(LC_ALL=C tr '\000-\037\177' ' ' < "$1" 2>/dev/null | awk 'NF { last = $0 } END { print last }' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  [ -n "$reason" ] || reason='no detail'
  [ "${#reason}" -le 120 ] || reason="${reason:0:117}..."
  printf '%s' "$reason"
}

cmd_source() {
  local id=${1:-} raw err valid rc=0 status baseline
  local args=()
  validate_id "$id"
  read_record "$id"
  read_cursor "$id"
  refresh_token "$SESSION" "$MACHINE" "$HOST_HOME" || true
  raw=$(new_temp file) || die "cannot stage the wait output"
  err=$(new_temp file) || die "cannot stage the wait diagnostics"
  baseline=${CURSOR_SNAPSHOT:-$ZERO_HASH}
  [ -n "$baseline" ] || baseline=$ZERO_HASH
  args=(exec --on "$MACHINE" --timeout "$EXEC_TIMEOUT" --env "FM_HOME=$HOST_HOME" -- \
    "$HOST_HOME/bin/fm-worker-host.sh" wait "$id" "$CURSOR_OFFSET" "$CURSOR_HASH" "$WAIT_SECONDS" "$baseline")
  fm_hc_run "$SESSION" "${args[@]}" > "$raw" 2> "$err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    note_unreachable "$id" "$(transport_detail "$err")"
    return "$rc"
  fi
  if ! valid=$(validate_wait "$raw" "$id"); then
    note_unreachable "$id" "the host returned an unusable wait result"
    return 1
  fi
  note_reachable "$id"
  status=$(printf '%s' "$valid" | jq -r '.status')
  if [ "$status" = idle ]; then
    return "$WINDOW_CLOSED_EMPTY"
  fi
  printf '%s\n' "$valid"
}

# --- apply ----------------------------------------------------------------
result_value() { # <result-file> <jq-expression>
  jq -r "$2" "$1"
}

busy_apply() { # <id> <busy-state-text>
  local id=$1 text=$2 line state source event digest
  digest=$(printf '%s' "$text" | { shasum -a 256 2>/dev/null || sha256sum; } | awk '{print $1}')
  [ "$digest" != "$CURSOR_BUSY" ] || return 0
  line=${text%%$'\n'*}
  state=$(printf '%s\n' "$line" | sed -n 's/.* state=\([a-z]*\) .*/\1/p')
  source=$(printf '%s\n' "$line" | sed -n 's/.* source=\([A-Za-z0-9._-]*\) .*/\1/p')
  event=$(printf '%s\n' "$line" | sed -n 's/.* event=\([A-Za-z0-9._-]*\) .*/\1/p')
  case "$state" in busy|idle|unknown) ;; *) return 0 ;; esac
  [ -n "$source" ] && [ -n "$event" ] || return 0
  if "$SCRIPT_DIR/fm-busy-event.sh" apply "$STATE" "$id" "$state" --current-gen \
    --source "$source" --event "$event" >/dev/null 2>&1; then
    CURSOR_BUSY=$digest
  fi
}

inbox_mirror_handled() { # <id> <name>...
  local id=$1 dir handled name
  shift
  dir=$(fm_task_inbox_dir "$STATE" "$id")
  handled=$(fm_task_inbox_handled_dir "$STATE" "$id")
  for name in "$@"; do
    case "$name" in [0-9]*.msg) ;; *) continue ;; esac
    case "${name%.msg}" in *[!0-9]*) continue ;; esac
    [ -f "$dir/$name" ] && [ ! -L "$dir/$name" ] || continue
    mkdir -p "$handled" || return 1
    mv -f -- "$dir/$name" "$handled/$name" || return 1
  done
}

status_has_done() { # <id>
  grep -Eq '^done([ :[]|$)' "$STATE/$1.status" 2>/dev/null
}

# Pulls data/<id>/report.md through hc file read, bounded, into a temporary
# file next to the destination and moved into place whole.
pull_report() { # <id>
  local id=$1 dest tmp err size rc=0
  dest="$DATA/$id/report.md"
  mkdir -p "$DATA/$id" || return 1
  [ ! -L "$DATA/$id" ] && [ ! -L "$dest" ] || return 1
  tmp=$(umask 077; mktemp "$DATA/$id/.report.XXXXXX") || return 1
  TMP_PATHS+=("$tmp")
  err=$(new_temp file) || return 1
  fm_hc_run "$SESSION" file read --on "$MACHINE" "$HOST_HOME/data/$id/report.md" > "$tmp" 2> "$err" || rc=$?
  [ "$rc" -eq 0 ] || return 1
  size=$(LC_ALL=C wc -c < "$tmp" | tr -d ' ')
  [ "$size" -gt 0 ] && [ "$size" -le "$MAX_REPORT_BYTES" ] || return 1
  chmod 600 "$tmp" && mv -f -- "$tmp" "$dest"
}

fleet_ledger_append() { # <status-file>
  [ -e "$FM_HOME/config/fleet-ledger" ] || return 0
  "$SCRIPT_DIR/fm-fleet-ledger.sh" appended "$FM_HOME/config" "$1" >/dev/null 2>&1 || true
}

# The host's status is mirrored through the same de-duplicating ingest a
# remote secondmate uses. Returns 0 applied, 3 continuity broken (escalated).
apply_delta() { # <id> <result>
  local id=$1 result=$2 status from to to_hash payload_hash bytes reason tmp payload normalized status_file source_record
  local appended=0 count line
  status=$(result_value "$result" '.status')
  from=$(result_value "$result" '.delta.from_offset')
  to=$(result_value "$result" '.delta.to_offset')
  to_hash=$(result_value "$result" '.delta.to_prefix_sha256')
  reason=$(result_value "$result" '.delta.reason')
  status_file="$STATE/$id.status"
  [ ! -L "$status_file" ] || die "status log is a symlink"
  [ -e "$status_file" ] || (umask 077; : > "$status_file") || die "cannot create the status log"
  [ -f "$status_file" ] || die "status log is unsafe"
  if [ "$CURSOR_OFFSET" -eq "$to" ] && [ "$CURSOR_HASH" = "$to_hash" ] && [ "$status" = delta ]; then
    return 0
  elif [ "$CURSOR_OFFSET" -ne "$from" ]; then
    die "result does not continue the current cursor for $id"
  fi
  if [ "$status" = continuity-broken ]; then
    count=$(read_count "$(retirement_path "$id")")
    line="blocked [key=hc-machine-continuity-$id]: machine status continuity broke for $id ($reason) at offset $CURSOR_OFFSET prefix ${CURSOR_HASH:0:12} retirements $count"
    append_event "$status_file" "$line"
    [ "$?" -ne 2 ] || die "cannot append continuity escalation"
    return 3
  fi
  tmp=$(new_temp dir) || die "cannot create the ingest staging directory"
  payload="$tmp/payload"
  normalized="$tmp/normalized"
  bytes=$(result_value "$result" '.delta.payload_bytes')
  payload_hash=$(result_value "$result" '.delta.payload_sha256')
  result_value "$result" '.delta.payload_b64' | { base64 -d 2>/dev/null || base64 -D 2>/dev/null; } > "$payload" \
    || die "cannot decode the status payload"
  [ "$(LC_ALL=C wc -c < "$payload" | tr -d ' ')" -eq "$bytes" ] && [ "$(sha256_file "$payload")" = "$payload_hash" ] \
    || die "status payload does not match its committed digest"
  [ "$bytes" -gt 0 ] || die "delta result has no payload"
  fm_status_ingest_normalize "$payload" "$normalized" || die "cannot normalize the status payload"
  source_record=$(source_record_path "$id")
  [ ! -L "$source_record" ] || die "mirrored-source record is unsafe: $source_record"
  [ -e "$source_record" ] || (umask 077; : > "$source_record") || die "cannot create the mirrored-source record"
  appended=$(fm_status_ingest_apply "$normalized" "$normalized" "$source_record" "$status_file" "$tmp") \
    || die "cannot append the mirrored status"
  [ "$appended" -eq 0 ] || fleet_ledger_append "$status_file"
  CURSOR_OFFSET=$to
  CURSOR_HASH=$to_hash
  return 0
}

apply_snapshot() { # <id> <result>
  local id=$1 result=$2 busy turn report names=()
  if [ "$(result_value "$result" '.busy_state == null')" = false ]; then
    busy=$(jq -j '.busy_state' "$result"; printf x)
    busy=${busy%x}
    busy_apply "$id" "$busy"
  fi
  turn=$(result_value "$result" '.turn_ended // empty')
  if [ -n "$turn" ] && [ "$turn" -gt "$CURSOR_TURN" ]; then
    touch "$STATE/$id.turn-ended" && CURSOR_TURN=$turn
  fi
  while IFS= read -r name; do
    [ -n "$name" ] && names+=("$name")
  done < <(result_value "$result" '.acknowledged[]')
  [ "${#names[@]}" -eq 0 ] || inbox_mirror_handled "$id" "${names[@]}" || return 1
  report=$(result_value "$result" '.report_exists')
  if [ "$report" = true ] && [ "$CURSOR_REPORT" -eq 0 ] && status_has_done "$id"; then
    if pull_report "$id"; then CURSOR_REPORT=1; fi
  fi
  CURSOR_SNAPSHOT=$(result_value "$result" '.snapshot_sha')
}

cmd_ingest() { # <id> <result> <seq>
  local id=${1:-} result=${2:-} seq=${3:-} class rc=0 original checked
  validate_id "$id"
  [ -f "$result" ] && [ ! -L "$result" ] || die "result file is unavailable or unsafe: $result"
  class=$(classify_result "$result")
  [ "$class" != malformed ] || die "result is malformed"
  # The captured file is data too: apply only what the strict validator re-emits.
  original=$result
  checked=$(new_temp file) || die "cannot stage the validated result"
  validate_wait "$result" "$id" > "$checked" || die "result fails validation for $id"
  result=$checked
  read_record "$id"
  read_cursor "$id"
  case "$class" in
    delta|continuity-broken) apply_delta "$id" "$result" || rc=$? ;;
  esac
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then return "$rc"; fi
  if [ "$rc" -eq 0 ]; then
    apply_snapshot "$id" "$result" || die "cannot apply the machine snapshot"
  fi
  [ -z "$seq" ] || write_receipt "$id" "$seq" "$original" || die "cannot commit the ingestion receipt"
  write_cursor "$id" || die "cannot commit the cursor"
  if [ "$rc" -eq 3 ]; then
    printf 'continuity-broken: %s\n' "$id"
    return 3
  fi
  printf 'ingested: %s offset=%s\n' "$id" "$CURSOR_OFFSET"
}

cmd_arm_locked() {
  local id=${1:-} sid
  validate_id "$id"
  read_record "$id"
  read_cursor "$id"
  sid=$(source_id "$id")
  "$SCRIPT_DIR/fm-procevent.sh" register hc-machine "$sid" -- \
    "$SCRIPT_DIR/fm-procevent-hc-machine.sh" source "$id" || return 1
  printf 'armed: %s offset=%s\n' "$sid" "$CURSOR_OFFSET"
}

HELD_LOCK=''
release_held_lock() {
  [ -z "$HELD_LOCK" ] || fm_lock_release "$HELD_LOCK"
  HELD_LOCK=''
}

# die exits while the lock is held, so the EXIT trap releases it too.
with_lock() { # <id> <function> [args...]
  local id=$1 rc=0
  shift
  HELD_LOCK=$(ingest_lock_path "$id")
  fm_lock_acquire_wait "$HELD_LOCK" || { HELD_LOCK=''; die "cannot lock the machine mirror for $id"; }
  trap 'release_held_lock; cleanup_temp_paths' EXIT
  "$@" || rc=$?
  release_held_lock
  trap cleanup_temp_paths EXIT
  return "$rc"
}

cmd_arm() {
  local id=${1:-}
  validate_id "$id"
  with_lock "$id" cmd_arm_locked "$id"
}

handle_locked() {
  local id=$1 seq=$2 result=$3 sid class rc=0
  sid=$(source_id "$id")
  class=$(classify_result "$result")
  [ "$class" != malformed ] || die "result is malformed"
  if receipt_matches "$id" "$seq" "$result"; then
    printf 'ingested: %s appended=0\n' "$id"
  else
    cmd_ingest "$id" "$result" "$seq" || rc=$?
  fi
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then return "$rc"; fi
  if [ "$rc" -eq 0 ]; then
    cmd_arm_locked "$id" || return 1
  fi
  "$SCRIPT_DIR/fm-procevent.sh" handled "$sid" "$seq" || return 1
  return "$rc"
}

cmd_handle() {
  local id=${1:-} seq=${2:-} result=${3:-}
  validate_id "$id"
  case "$seq" in ''|*[!0-9]*) die "sequence must be a nonnegative integer" ;; esac
  with_lock "$id" handle_locked "$id" "$seq" "$result"
}

cmd_autohandle() {
  local sid=${1:-} seq=${2:-} result=${3:-} id rc=0
  case "$sid" in
    hc-machine-?*) id=${sid#hc-machine-} ;;
    *) die "not a machine mirror source: $sid" ;;
  esac
  validate_id "$id"
  cmd_handle "$id" "$seq" "$result" || rc=$?
  [ "$rc" -eq 3 ] && rc=0
  return "$rc"
}

cmd_pull_report() {
  local id=${1:-}
  validate_id "$id"
  read_record "$id"
  pull_report "$id" || die "could not pull the report for $id"
  printf 'pulled: %s\n' "$id"
}

retire_locked() {
  local id=$1 sid count
  sid=$(source_id "$id")
  "$SCRIPT_DIR/fm-procevent.sh" retire "$sid" || return 1
  rm -f -- "$(cursor_path "$id")" || return 1
  count=$(read_count "$(retirement_path "$id")")
  write_count "$(retirement_path "$id")" "$((count + 1))" || return 1
  rm -f -- "$CURSOR_DIR/$id".*.ingested "$(unreachable_path "$id")"
}

cmd_retire() {
  local id=${1:-}
  validate_id "$id"
  with_lock "$id" retire_locked "$id"
}

case "${1:-}" in
  arm) shift; [ "$#" -eq 1 ] || usage; cmd_arm "$@" ;;
  source) shift; [ "$#" -eq 1 ] || usage; cmd_source "$@" ;;
  handle) shift; [ "$#" -eq 3 ] || usage; cmd_handle "$@" ;;
  autohandle) shift; [ "$#" -eq 3 ] || usage; cmd_autohandle "$@" ;;
  ingest) shift; [ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage; validate_id "$1"; with_lock "$1" cmd_ingest "$@" ;;
  classify) shift; [ "$#" -eq 1 ] || usage; classify_result "$1" ;;
  terminal) shift; [ "$#" -eq 1 ] || usage; [ -s "$1" ] ;;
  self-announcing) shift; [ "$#" -eq 0 ] || usage; exit 0 ;;
  source-id) shift; [ "$#" -eq 1 ] || usage; source_id "$1" ;;
  relisten) shift; [ "$#" -eq 0 ] || usage; exit 0 ;;
  pull-report) shift; [ "$#" -eq 1 ] || usage; cmd_pull_report "$@" ;;
  retire) shift; [ "$#" -eq 1 ] || usage; cmd_retire "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
