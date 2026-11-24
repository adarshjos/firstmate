#!/usr/bin/env bash
# tests/fm-hc-machine-reads.test.sh - crew-state and peek on an hc_machine
# task record (a worker whose terminal and worktree live on a remote machine).
# Fake hc only; no real machine and no real core.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-hc-machine-reads)
CREW_STATE="$ROOT/bin/fm-crew-state.sh"
PEEK="$ROOT/bin/fm-peek.sh"

# `get` answers from <dir>/<address>.json ('/' becomes '+'), `read` echoes the
# address and the --lines value, `exec` prints <dir>/exec.out. Calls are logged.
make_fakebin() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
{
  printf 'HC_SESSION=%s' "${HC_SESSION:-}"
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$D/log"
cmd=${1:-}
last=""
prev=""
for a in "$@"; do prev=$last; last=$a; done
key=${last//\//+}
case "$cmd" in
  --version) printf 'hc 0.1.22\n' ;;
  get)
    [ -f "$D/$key.json" ] || { printf '{"error":{"kind":"not_found"}}\n' >&2; exit 3; }
    cat "$D/$key.json"
    ;;
  read) printf 'screen of %s lines %s\n' "$last" "$(printf '%s\n' "$@" | sed -n '/^--lines$/{n;p;}')" ;;
  exec) cat "$D/exec.out" 2>/dev/null; exit "$(cat "$D/exec.exit" 2>/dev/null || echo 0)" ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$fb/hc"
}

# setup_case <name> [kind]: a home with a machine record whose worktree is a
# path on the machine, never on this host.
setup_case() {
  D="$TMP_ROOT/$1"
  mkdir -p "$D/home/state" "$D/home/data"
  make_fakebin "$D"
  HOMEDIR="$D/home"
  META="$HOMEDIR/state/m1.meta"
  {
    printf 'harness=claude\nkind=%s\nproject=/p\nendpoint_task_id=m1\n' "${2:-scout}"
    FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR bash -c '. "'"$ROOT"'/bin/fm-hc-machine-lib.sh"; fm_hcm_record_fields fmtest agent-host t7 /home/agent/firstmate tag1 /home/agent/wt/1/proj'
  } > "$META"
  : > "$HOMEDIR/state/m1.status"
}

write_terminal() {  # <native hc state: working, idle, ...>
  jq -n --arg s "$1" '{address: "agent-host/t7", state: "live", labels: {"firstmate.task": "fm-m1", "firstmate.home": "tag1"},
    cwd: "/x", foreground: {name: "2.1.312", argv: ["claude"], cwd: "/x", pid: 1},
    status: {app: "claude-code", state: $s}}' > "$D/agent-host+t7.json"
}

run_crew_state() {
  FAKE_HC_DIR=$D PATH="$D/fakebin:$PATH" FM_HC_BIN=$D/fakebin/hc FM_HOME=$HOMEDIR \
    FM_ROOT_OVERRIDE=$HOMEDIR HC_SESSION=fmtest HC_TERMINAL_ID='' bash "$CREW_STATE" m1 2>&1
}

test_crew_state_reports_a_machine_task_without_a_local_worktree() {
  local out
  setup_case busy
  [ ! -d /home/agent/wt/1/proj ] || fail "the fixture needs the worktree path to be absent here"
  write_terminal working
  out=$(run_crew_state)
  assert_contains "$out" "state: working" "a busy machine terminal is working"
  assert_not_contains "$out" "worktree gone" "a machine worktree is not a local path"
  pass "crew-state: a machine task with no local worktree reads working"
}

test_crew_state_reads_the_status_log_when_the_machine_terminal_is_idle() {
  local out
  setup_case idle
  write_terminal idle
  # The mirror applies the host's busy state through the one writer.
  bash "$ROOT/bin/fm-busy-event.sh" arm "$HOMEDIR/state" m1 >/dev/null
  bash "$ROOT/bin/fm-busy-event.sh" apply "$HOMEDIR/state" m1 idle --current-gen \
    --source claude-hook --event Stop >/dev/null
  printf 'done [at=100]: report written\n' > "$HOMEDIR/state/m1.status"
  out=$(run_crew_state)
  assert_contains "$out" "state: done" "an idle machine terminal falls back to the mirrored status log"
  pass "crew-state: the mirrored status log answers for an idle machine terminal"
}

test_crew_state_reports_a_missing_machine_terminal_as_gone() {
  local out
  setup_case gone
  out=$(run_crew_state)
  assert_contains "$out" "state: unknown" "a missing machine terminal is unknown"
  assert_contains "$out" "backend target gone: fmtest:agent-host/t7" "the report names the machine target"
  pass "crew-state: a missing machine terminal is reported against the machine address"
}

test_crew_state_does_not_probe_a_local_worktree_for_a_machine_ship() {
  local out fb
  setup_case ship ship
  write_terminal working
  fb="$D/fakebin"
  printf '#!/bin/sh\nprintf nm >> "%s/nm-called"\nexit 1\n' "$D" > "$fb/no-mistakes"
  chmod +x "$fb/no-mistakes"
  out=$(run_crew_state)
  assert_contains "$out" "state: working" "a machine ship reads from the terminal"
  [ ! -e "$D/nm-called" ] || fail "no-mistakes must not be asked about a worktree that is on the machine"
  pass "crew-state: a machine ship never reaches the local run lookup"
}

test_peek_reads_a_machine_terminal_through_hc() {
  local out log
  setup_case peek
  write_terminal working
  out=$(FAKE_HC_DIR=$D PATH="$D/fakebin:$PATH" FM_HC_BIN=$D/fakebin/hc FM_HOME=$HOMEDIR \
    FM_ROOT_OVERRIDE=$HOMEDIR HC_SESSION=fmtest HC_TERMINAL_ID='' bash "$PEEK" m1 25 2>&1)
  assert_contains "$out" "screen of agent-host/t7 lines 25" "peek prints the machine terminal"
  log=$(grep $'\x1fread\x1f' "$D/log")
  assert_contains "$log" "HC_SESSION=fmtest" "the read runs on the recorded session"
  assert_contains "$log" $'read\x1f--lines\x1f25\x1fagent-host/t7' "read names the machine address"
  pass "peek: a machine task is read through hc on the machine address"
}

test_peek_refuses_a_machine_terminal_owned_by_another_home() {
  local out rc=0
  setup_case foreign
  write_terminal working
  jq '.labels["firstmate.home"] = "other-tag"' "$D/agent-host+t7.json" > "$D/x.json" && mv "$D/x.json" "$D/agent-host+t7.json"
  out=$(FAKE_HC_DIR=$D PATH="$D/fakebin:$PATH" FM_HC_BIN=$D/fakebin/hc FM_HOME=$HOMEDIR \
    FM_ROOT_OVERRIDE=$HOMEDIR HC_SESSION=fmtest HC_TERMINAL_ID='' bash "$PEEK" m1 25 2>&1) || rc=$?
  assert_not_contains "$out" "screen of" "a terminal with another home's tag is not read"
  [ "$rc" -ne 0 ] || fail "peek must fail on a foreign machine terminal"
  pass "peek: a machine terminal must carry the recorded host home tag"
}

fm_test_run \
  test_crew_state_reports_a_machine_task_without_a_local_worktree \
  test_crew_state_reads_the_status_log_when_the_machine_terminal_is_idle \
  test_crew_state_reports_a_missing_machine_terminal_as_gone \
  test_crew_state_does_not_probe_a_local_worktree_for_a_machine_ship \
  test_peek_reads_a_machine_terminal_through_hc \
  test_peek_refuses_a_machine_terminal_owned_by_another_home
