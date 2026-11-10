#!/usr/bin/env bash
# Behavior tests for bin/fm-observer-dispatch.sh, using a fake brain-v2 on PATH
# and a fixture home. No test here sets or copies file times: the script takes
# its day from FM_OBSERVER_TODAY.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-observer-dispatch)
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/brain-v2" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_BRAIN_LOG"
[ "${1:-}" = observe ] || exit 1
[ "$#" -eq 1 ] || exit 3
exit "${FAKE_BRAIN_RC:-1}"
EOF
chmod +x "$FAKEBIN/brain-v2"

new_home() {
  HOME_DIR=$(mktemp -d "$TMP_ROOT/home.XXXXXX")
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/state"
  : > "$HOME_DIR/brain.log"
}

# run_dispatch <gate-exit-code> [extra env assignments...]
run_dispatch() {
  local rc=$1
  shift
  OUT=$(env FM_HOME="$HOME_DIR" PATH="$FAKEBIN:$PATH" FAKE_BRAIN_RC="$rc" \
    FAKE_BRAIN_LOG="$HOME_DIR/brain.log" "$@" bash "$ROOT/bin/fm-observer-dispatch.sh" 2>&1)
  RC=$?
}

task_list() {
  FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-tasks-axi.sh" list --fields body,created 2>&1
}

task_count() {
  task_list | grep -c ',queued,' || true
}

add_proposal() {  # <id>
  FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-tasks-axi.sh" add "$1" "proposal $1" \
    --kind ship --repo dotfiles-live --body "tag: brain-proposal; run r1, scorer verbosity" >/dev/null ||
    fail "fixture: could not add proposal $1"
}

test_gate_closed_files_nothing() {
  new_home
  run_dispatch 1
  assert_equals 0 "$RC" "closed gate exits 0 (got: $OUT)"
  assert_equals 0 "$(task_count)" "closed gate files no task"
  assert_equals "observe" "$(cat "$HOME_DIR/brain.log")" "gate command is brain-v2 observe"
  [ -z "$(find "$HOME_DIR/data" -mindepth 1 -maxdepth 1 -not -name backlog.md 2>/dev/null)" ] ||
    fail "closed gate wrote a brief"
  assert_absent "$HOME_DIR/state/observer-dispatch.last" "closed gate records no dispatch day"
  pass "gate closed: nothing filed, exit 0"
}

test_gate_open_files_one_tagged_scout_task() {
  new_home
  run_dispatch 0 FM_OBSERVER_TODAY=2026-11-10
  assert_equals 0 "$RC" "open gate exits 0 (got: $OUT)"
  assert_equals 1 "$(task_count)" "open gate files exactly one task"
  local tasks brief_path brief
  tasks=$(task_list)
  assert_contains "$tasks" "brain-observer-20261110,queued,scout,dotfiles-live" "task is a queued scout for the factory repo"
  assert_contains "$tasks" "tag: brain-proposal" "task carries the brain-proposal tag"
  brief_path="$HOME_DIR/data/brain-observer-20261110/brief.md"
  assert_present "$brief_path" "brief written"
  brief=$(cat "$brief_path")
  assert_not_contains "$brief" "{TASK}" "intent placeholder filled"
  assert_not_contains "$brief" "{FIRSTMATE_SPEC}" "spec placeholder filled"
  assert_contains "$brief" "brain-observer skill" "brief names the observer skill"
  assert_contains "$brief" "at most 3 proposals" "brief carries the daily allowance"
  [ -z "$(find "$HOME_DIR/state" -name '*.meta' 2>/dev/null)" ] || fail "script spawned a worker"
  assert_equals "2026-11-10" "$(cat "$HOME_DIR/state/observer-dispatch.last")" "dispatch day recorded"
  pass "gate open: one tagged scout task and its brief, nothing spawned"
}

test_second_run_same_day_files_nothing() {
  new_home
  run_dispatch 0 FM_OBSERVER_TODAY=2026-11-10
  run_dispatch 0 FM_OBSERVER_TODAY=2026-11-10
  assert_equals 0 "$RC" "second run exits 0 (got: $OUT)"
  assert_equals 1 "$(task_count)" "second run on the same day files nothing"
  pass "same day: second run files nothing"
}

test_next_day_files_again() {
  new_home
  run_dispatch 0 FM_OBSERVER_TODAY=2026-11-10
  run_dispatch 0 FM_OBSERVER_TODAY=2026-11-11
  assert_equals 0 "$RC" "next-day run exits 0 (got: $OUT)"
  assert_equals 2 "$(task_count)" "next day files a new task"
  assert_contains "$(task_list)" "brain-observer-20261111" "next-day task id carries its day"
  pass "next day: one more task"
}

test_daily_proposal_cap() {
  new_home
  add_proposal p1
  add_proposal p2
  add_proposal p3
  run_dispatch 0
  assert_equals 0 "$RC" "capped run exits 0 (got: $OUT)"
  assert_equals 3 "$(task_count)" "three proposals today leave no room for an observer task"
  new_home
  add_proposal p1
  add_proposal p2
  run_dispatch 0
  assert_equals 3 "$(task_count)" "two proposals today still allow the observer task"
  assert_contains "$(cat "$HOME_DIR"/data/brain-observer-*/brief.md)" "at most 1 proposal" "brief carries the remaining allowance"
  pass "daily cap: 3 proposals a day"
}

test_missing_command_files_nothing() {
  new_home
  run_dispatch 0 FM_OBSERVER_BRAIN=no-such-brain-command
  assert_equals 0 "$RC" "missing command exits 0 (got: $OUT)"
  assert_equals 0 "$(task_count)" "missing command files nothing"
  pass "brain-v2 absent: nothing filed, exit 0"
}

test_gate_error_files_nothing_and_fails() {
  new_home
  run_dispatch 2
  assert_equals 1 "$RC" "unexpected gate exit fails visibly (got: $OUT)"
  assert_contains "$OUT" "gate" "error names the gate"
  assert_equals 0 "$(task_count)" "gate error files nothing"
  pass "gate error: nothing filed, exit 1"
}

test_cap_check_failure_files_nothing_and_fails() {
  new_home
  mkdir -p "$TMP_ROOT/brokenbin"
  printf '#!/usr/bin/env bash\necho "backlog unreadable: bad header" >&2\necho "second stderr line" >&2\nexit 1\n' > "$TMP_ROOT/brokenbin/tasks-axi"
  chmod +x "$TMP_ROOT/brokenbin/tasks-axi"
  run_dispatch 0 PATH="$TMP_ROOT/brokenbin:$FAKEBIN:$PATH"
  assert_equals 1 "$RC" "a failed cap check fails visibly (got: $OUT)"
  assert_contains "$OUT" "daily cap" "error names the cap check"
  assert_contains "$OUT" "backlog unreadable: bad header" "error keeps the helper's first stderr line"
  assert_not_contains "$OUT" "second stderr line" "error keeps only the first stderr line"
  assert_absent "$HOME_DIR/state/observer-dispatch.last" "failed cap check records no dispatch day"
  pass "cap check failure: nothing filed, exit 1"
}

test_missing_tasks_axi_names_the_placeholder() {
  new_home
  local bare="$TMP_ROOT/barebin" tool
  mkdir -p "$bare"
  for tool in bash env dirname awk date mkdir rm cat head mktemp; do
    ln -sf "$(command -v "$tool")" "$bare/$tool"
  done
  ln -sf "$FAKEBIN/brain-v2" "$bare/brain-v2"
  PATH="$bare" command -v tasks-axi >/dev/null && fail "fixture: tasks-axi is still on the fake PATH"
  OUT=$(env FM_HOME="$HOME_DIR" PATH="$bare" FAKE_BRAIN_RC=0 FAKE_BRAIN_LOG="$HOME_DIR/brain.log" \
    "$(command -v bash)" "$ROOT/bin/fm-observer-dispatch.sh" 2>&1)
  RC=$?
  assert_equals 1 "$RC" "missing tasks-axi fails visibly (got: $OUT)"
  assert_contains "$OUT" "tasks-axi is not on PATH" "error names the cause"
  assert_contains "$OUT" "__NODE_BIN__" "error names the plist placeholder"
  assert_absent "$HOME_DIR/state/observer-dispatch.last" "missing tasks-axi records no dispatch day"
  pass "tasks-axi absent: hint names __NODE_BIN__, exit 1"
}

test_plist_template_renders_without_placeholders() {
  local template="$ROOT/docs/examples/observer-dispatch/com.firstmate.observer-dispatch.plist.template" rendered
  rendered=$(sed -e 's|__FM_ROOT__|/fm/root|g' -e 's|__FM_HOME__|/fm/home|g' \
    -e 's|__HOME__|/home/op|g' -e 's|__NODE_BIN__|/node/bin|g' "$template")
  assert_not_contains "$rendered" "__" "no placeholder is left after the four substitutions"
  assert_contains "$rendered" "<string>/node/bin:" "the node tools folder leads the PATH"
  pass "plist template: four substitutions leave no placeholder"
}

test_existing_brief_is_kept_and_nothing_is_filed() {
  new_home
  mkdir -p "$HOME_DIR/data/brain-observer-20261110"
  echo kept > "$HOME_DIR/data/brain-observer-20261110/brief.md"
  run_dispatch 0 FM_OBSERVER_TODAY=2026-11-10
  assert_equals 0 "$RC" "existing brief exits 0 (got: $OUT)"
  assert_equals 0 "$(task_count)" "existing brief files nothing"
  assert_equals kept "$(cat "$HOME_DIR/data/brain-observer-20261110/brief.md")" "existing brief untouched"
  assert_equals "2026-11-10" "$(cat "$HOME_DIR/state/observer-dispatch.last")" "ledger restored"
  pass "existing brief: kept, nothing filed"
}

fm_test_run \
  test_gate_closed_files_nothing \
  test_gate_open_files_one_tagged_scout_task \
  test_second_run_same_day_files_nothing \
  test_next_day_files_again \
  test_daily_proposal_cap \
  test_missing_command_files_nothing \
  test_gate_error_files_nothing_and_fails \
  test_cap_check_failure_files_nothing_and_fails \
  test_missing_tasks_axi_names_the_placeholder \
  test_plist_template_renders_without_placeholders \
  test_existing_brief_is_kept_and_nothing_is_filed
