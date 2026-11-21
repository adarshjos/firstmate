#!/usr/bin/env bash
# Behavior tests for bin/fm-land-gate-lib.sh: the one owner of how a landing
# script runs the gate named in config/land-gate and of how a task's test
# command is resolved. The landing scripts only prove they call it.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-land-gate-lib.sh
. "$ROOT/bin/fm-land-gate-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-land-gate-lib)
ID=task-1

# new_home <name>: sets FM_HOME, STATE and CASE; the stub gate logs its arguments.
new_home() {
  CASE="$TMP_ROOT/$1"
  FM_HOME="$CASE/home"
  STATE="$FM_HOME/state"
  FM_CONFIG_OVERRIDE=
  mkdir -p "$STATE" "$FM_HOME/config"
  cat > "$CASE/gate.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CASE/gate.log"
echo 'gate: stub'
exit \${GATE_RC:-0}
SH
  chmod +x "$CASE/gate.sh"
}

run_gate() {  # [fm_land_gate_run args]: sets OUT and RC
  RC=0
  OUT=$(fm_land_gate_run "$ID" "$@" 2>&1) || RC=$?
}

test_no_config_runs_nothing() {
  new_home absent
  run_gate
  [ "$RC" -eq 0 ] || fail "a home with no config/land-gate refused: $OUT"
  [ ! -e "$CASE/gate.log" ] || fail 'a gate ran with no config'
  pass 'no config/land-gate runs no gate'
}

test_unusable_config_refuses() {
  local value want
  for value in missing empty relative; do
    new_home "bad-$value"
    want='must hold one absolute gate path'
    case "$value" in
      missing) printf '%s\n' "$CASE/no-such-gate" > "$FM_HOME/config/land-gate"; want='is not an executable file' ;;
      empty) : > "$FM_HOME/config/land-gate" ;;
      relative) printf 'gate.sh\n' > "$FM_HOME/config/land-gate" ;;
    esac
    run_gate
    [ "$RC" -ne 0 ] || fail "$value config did not refuse"
    assert_contains "$OUT" "$want" "$value config was refused for another reason"
  done
  pass 'a config that names no runnable absolute path refuses'
}

test_crlf_config_names_the_gate() {
  new_home crlf
  printf '%s\r\n' "$CASE/gate.sh" > "$FM_HOME/config/land-gate"
  GATE_RC=1 run_gate
  [ "$RC" -ne 0 ] || fail "a CRLF line skipped the failing gate: $OUT"
  [ "$(cat "$CASE/gate.log")" = "$ID" ] || fail 'the CRLF line did not run the gate once on the task id'
  pass 'a CRLF line ending in config/land-gate still names the gate'
}

test_exit_status_decides() {
  new_home verdict
  printf '%s\n' "$CASE/gate.sh" > "$FM_HOME/config/land-gate"
  run_gate
  [ "$RC" -eq 0 ] || fail "a passing gate refused: $OUT"
  [ -z "$OUT" ] || fail "a passing gate printed: $OUT"
  GATE_RC=3 run_gate
  [ "$RC" -ne 0 ] || fail 'exit 3 passed the gate; only exit 0 may'
  assert_contains "$OUT" 'gate: stub' 'the gate output was not shown'
  assert_contains "$OUT" "land gate refused task $ID (exit 3)" 'the refusal was not named'
  pass 'only exit 0 passes, and a refusal shows the gate output'
}

test_mode_pr_reaches_the_gate() {
  new_home mode
  printf '%s\n' "$CASE/gate.sh" > "$FM_HOME/config/land-gate"
  run_gate --mode pr
  [ "$(cat "$CASE/gate.log")" = "--mode pr $ID" ] || fail "gate args were: $(cat "$CASE/gate.log")"
  pass '--mode pr is passed before the task id'
}

test_test_command_resolves_in_order() {
  local meta brief tree
  new_home cmd
  meta="$CASE/m.meta"
  brief="$CASE/brief.md"
  tree="$CASE/tree"
  mkdir -p "$tree"
  [ -z "$(fm_test_command "$meta" "$brief" "$tree")" ] || fail 'found a command where none exists'
  printf 'test:\n\ttrue\n' > "$tree/Makefile"
  [ "$(fm_test_command "$meta" "$brief" "$tree")" = 'make test' ] || fail 'a Makefile test target was not found'
  printf 'x\nLand gate test command: bash t.sh\n' > "$brief"
  [ "$(fm_test_command "$meta" "$brief" "$tree")" = 'bash t.sh' ] || fail 'the brief line did not beat the Makefile'
  printf 'test_command=./run all\n' > "$meta"
  [ "$(fm_test_command "$meta" "$brief" "$tree")" = './run all' ] || fail 'the meta did not beat the brief'
  pass 'the test command comes from meta, then the brief, then a Makefile test target'
}

fm_test_run test_no_config_runs_nothing test_unusable_config_refuses \
  test_crlf_config_names_the_gate test_exit_status_decides \
  test_mode_pr_reaches_the_gate test_test_command_resolves_in_order
