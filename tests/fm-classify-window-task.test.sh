#!/usr/bin/env bash
# tests/fm-classify-window-task.test.sh - window_to_task maps a recorded window
# target to its task id from state/*.meta. With a state dir it must never invent
# a task from the window label: a window with no meta is a torn-down task, and a
# made-up id there raises stale alerts for a task that has no record.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-classify-window-task-tests)

new_state() {  # <name>
  local d="$TMP_ROOT/$1"
  mkdir -p "$d"
  printf '%s' "$d"
}

test_unmatched_window_with_state_returns_empty() {
  local state out
  state=$(new_state unmatched)
  printf 'window=sess:fm-alpha\n' > "$state/alpha.meta"
  out=$(window_to_task "sess:fm-ghost" "$state")
  assert_equals "" "$out" "unmatched window must not become a task id"
  pass "unmatched window with state returns empty"
}

test_empty_state_dir_returns_empty() {
  local state out
  state=$(new_state emptydir)
  out=$(window_to_task "sess:fm-ghost" "$state")
  assert_equals "" "$out" "state dir with no meta must not invent a task id"
  pass "state dir with no meta returns empty"
}

test_state_from_environment_returns_empty() {
  local state out
  state=$(new_state envstate)
  out=$(STATE=$state window_to_task "sess:fm-ghost")
  assert_equals "" "$out" "STATE in the environment must also block the label fallback"
  pass "STATE in the environment returns empty"
}

test_matching_window_terminal_and_thread_still_resolve() {
  local state
  state=$(new_state matching)
  printf 'window=sess:fm-alpha\n' > "$state/alpha.meta"
  printf 'terminal=term-1\n' > "$state/beta.meta"
  printf 't3_thread_id=thr-9\n' > "$state/gamma.meta"
  assert_equals alpha "$(window_to_task "sess:fm-alpha" "$state")" "window key"
  assert_equals beta "$(window_to_task "term-1" "$state")" "terminal key"
  assert_equals gamma "$(window_to_task "thr-9" "$state")" "t3 thread key"
  pass "window, terminal and t3 thread keys still resolve"
}

test_no_state_keeps_label_fallback() {
  local out
  out=$(STATE='' FM_STATE_OVERRIDE='' window_to_task "sess:fm-delta")
  assert_equals delta "$out" "without a state dir the tmux label form is the only source"
  pass "no state keeps the label fallback"
}

fm_test_run \
  test_unmatched_window_with_state_returns_empty \
  test_empty_state_dir_returns_empty \
  test_state_from_environment_returns_empty \
  test_matching_window_terminal_and_thread_still_resolve \
  test_no_state_keeps_label_fallback
