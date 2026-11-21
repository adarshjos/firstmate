#!/usr/bin/env bash
# fm-land-gate-lib.sh - the landing gate's shared pieces. Source it; it defines
# functions only.
#
#   fm_land_gate_run <task-id> [gate-args...]
#       Runs the gate that config/land-gate names (one absolute path on its first
#       line) and returns 0 only when the gate exits 0. The gate runs as
#       `<gate> [gate-args...] <task-id>`; the PR landing passes `--mode pr`.
#       No config file means no gate. A config that names no executable file
#       refuses. Reads FM_HOME, FM_CONFIG_OVERRIDE and STATE from the caller.
#       bin/fm-merge-local.sh and bin/fm-pr-merge.sh are its only callers; the
#       gate's own checks and skip syntax are the gate's business.
#   fm_test_command <meta> <brief> [<tree>]
#       Prints the task's test command: test_command= in the meta, else the
#       brief's `Land gate test command: <command>` line, else `make test` when
#       <tree> has a Makefile `test:` target; empty when none. The review flow,
#       the spawn record and the gate all resolve the command through it.

fm_land_gate_run() {  # <task-id> [gate-args...]
  local id=$1 file="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/land-gate" gate out rc=0
  shift
  [ -e "$file" ] || [ -L "$file" ] || return 0
  gate=$(head -n 1 "$file" 2>/dev/null) || gate=
  gate=${gate%$'\r'}
  case "$gate" in
    /*) ;;
    *) echo "error: config/land-gate must hold one absolute gate path; refusing" >&2; return 1 ;;
  esac
  [ -f "$gate" ] && [ -x "$gate" ] || { echo "error: land gate $gate is not an executable file; refusing" >&2; return 1; }
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$gate" "$@" "$id" </dev/null 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || return 0
  printf '%s\n' "$out" >&2
  echo "error: land gate refused task $id (exit $rc); fix the failed checks and retry" >&2
  return 1
}

fm_test_command() {  # <meta> <brief> [<tree>]
  local cmd
  cmd=$(grep '^test_command=' "$1" 2>/dev/null | tail -n 1) || cmd=
  cmd=${cmd#test_command=}
  if [ -z "$cmd" ] && [ -f "$2" ]; then
    cmd=$(sed -n 's/^Land gate test command: //p' "$2" | head -n 1) || cmd=
  fi
  if [ -z "$cmd" ] && [ -n "${3:-}" ] && grep -q '^test:' "$3/Makefile" 2>/dev/null; then
    cmd='make test'
  fi
  printf '%s' "$cmd"
}
