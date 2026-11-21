#!/usr/bin/env bash
# bin/fm-pr-merge.sh runs the gate named by config/land-gate in --mode pr
# before any metadata write or forge call. The forge is a fake gh that logs
# every call and fails, so a case proves where the run stopped.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pr-merge-gate)
PR_URL=https://github.com/fixture/repo/pull/5

make_case() {
  local name=$1
  CASE="$TMP_ROOT/$name"
  HOME_DIR="$CASE/home"
  STATE_DIR="$HOME_DIR/state"
  mkdir -p "$STATE_DIR" "$HOME_DIR/config" "$HOME_DIR/data" "$CASE/fakebin"
  fm_write_meta "$STATE_DIR/task-g1.meta" \
    kind=ship mode=direct-PR project="$CASE/project" spawn_gen=fixture-1
  cat > "$CASE/fakebin/gh" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$CASE/gh.log"
exit 1
SH
  chmod +x "$CASE/fakebin/gh"
  : > "$CASE/gh.log"
  GATE_LOG="$CASE/gate.log"
}

install_gate() {  # <exit status>
  cat > "$CASE/gate.sh" <<SH
#!/usr/bin/env bash
printf 'args=%s\n' "\$*" >> "$GATE_LOG"
echo 'gate: stub'
exit $1
SH
  chmod +x "$CASE/gate.sh"
  printf '%s\n' "$CASE/gate.sh" > "$HOME_DIR/config/land-gate"
}

merge() {
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE_DIR" \
    HOME="$CASE/user-home" PATH="$CASE/fakebin:$PATH" \
    bash "$ROOT/bin/fm-pr-merge.sh" task-g1 "$PR_URL"
}

test_failing_gate_refuses_before_any_change() {
  local out rc=0 meta_before
  make_case fail
  install_gate 1
  meta_before=$(cat "$STATE_DIR/task-g1.meta")
  out=$(merge 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "failing gate did not refuse: $out"
  assert_contains "$out" 'gate: stub' 'gate output was not shown'
  assert_contains "$out" 'land gate refused task task-g1' 'refusal was not named'
  [ "$(cat "$GATE_LOG")" = 'args=--mode pr task-g1' ] || fail 'gate was not run once with --mode pr and the task id'
  [ "$(cat "$STATE_DIR/task-g1.meta")" = "$meta_before" ] || fail 'failing gate changed the task record'
  [ ! -s "$CASE/gh.log" ] || fail "failing gate reached the forge: $(cat "$CASE/gh.log")"
  pass 'a failing gate refuses before any record or forge change'
}

test_passing_gate_proceeds_past_the_gate() {
  local out
  make_case pass
  install_gate 0
  out=$(merge 2>&1)
  [ "$(cat "$GATE_LOG")" = 'args=--mode pr task-g1' ] || fail 'gate was not run once with --mode pr and the task id'
  assert_not_contains "$out" 'land gate refused' 'a passing gate was reported as a refusal'
  assert_contains "$out" 'named head cannot be verified' 'the run did not get past the gate to the next check'
  pass 'a passing gate lets the run continue'
}

fm_test_run test_failing_gate_refuses_before_any_change test_passing_gate_proceeds_past_the_gate
