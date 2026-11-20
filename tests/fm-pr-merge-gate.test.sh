#!/usr/bin/env bash
# bin/fm-pr-merge.sh runs the gate named by config/land-gate in --mode pr
# before any metadata write or forge call. The forge is a fake gh that logs
# every call and fails, so a case proves where the run stopped.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pr-merge-gate)
PR_URL=https://github.com/fixture/repo/pull/5
JQ_BIN=$(command -v jq) || fail 'these tests need jq on PATH'

make_case() {
  local name=$1
  CASE="$TMP_ROOT/$name"
  HOME_DIR="$CASE/home"
  STATE_DIR="$HOME_DIR/state"
  mkdir -p "$STATE_DIR" "$HOME_DIR/config" "$HOME_DIR/data" "$CASE/fakebin"
  fm_write_meta "$STATE_DIR/task-g1.meta" \
    kind=ship mode=direct-PR project="$CASE/project" spawn_gen=fixture-1
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 1\n' "$CASE/gh.log" > "$CASE/fakebin/gh"
  chmod +x "$CASE/fakebin/gh"
  ln -sf "$JQ_BIN" "$CASE/fakebin/jq"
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
  assert_not_contains "$out" 'land gate' 'a passing gate was reported as a refusal'
  pass 'a passing gate lets the run continue'
}

test_no_gate_config_proceeds_as_before() {
  local out
  make_case absent
  out=$(merge 2>&1)
  assert_not_contains "$out" 'land gate' 'a home with no config/land-gate met a gate'
  [ ! -e "$GATE_LOG" ] || fail 'a gate ran with no config/land-gate'
  pass 'no config/land-gate runs no gate'
}

test_unusable_gate_config_refuses() {
  local value out rc
  for value in missing empty relative; do
    make_case "unusable-$value"
    case "$value" in
      missing) printf '%s\n' "$CASE/no-such-gate" > "$HOME_DIR/config/land-gate" ;;
      empty) : > "$HOME_DIR/config/land-gate" ;;
      relative) printf 'gate.sh\n' > "$HOME_DIR/config/land-gate" ;;
    esac
    rc=0
    out=$(merge 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "unusable gate config ($value) did not refuse: $out"
    case "$value" in
      missing) assert_contains "$out" 'is not an executable file' "unusable gate config ($value) was refused for another reason" ;;
      *) assert_contains "$out" 'must hold one absolute gate path' "unusable gate config ($value) was refused for another reason" ;;
    esac
    [ ! -s "$CASE/gh.log" ] || fail "unusable gate config ($value) reached the forge"
  done
  pass 'a gate config that names no runnable absolute path refuses'
}

test_crlf_gate_config_runs_the_gate() {
  local out
  make_case crlf
  install_gate 1
  printf '%s\r\n' "$CASE/gate.sh" > "$HOME_DIR/config/land-gate"
  out=$(merge 2>&1)
  [ "$(cat "$GATE_LOG")" = 'args=--mode pr task-g1' ] || fail 'a CRLF config line did not run the gate'
  assert_contains "$out" 'land gate refused task task-g1' 'the gate verdict was not honored'
  pass 'a CRLF line ending in config/land-gate still names the gate'
}

fm_test_run test_failing_gate_refuses_before_any_change test_passing_gate_proceeds_past_the_gate \
  test_no_gate_config_proceeds_as_before test_unusable_gate_config_refuses \
  test_crlf_gate_config_runs_the_gate
