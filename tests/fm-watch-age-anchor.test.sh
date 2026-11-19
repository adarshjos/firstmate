#!/usr/bin/env bash
# Behavior tests for the unknown-but-alive stale bound's progress probe
# (bin/fm-watch.sh unknown_alive_progressing). The probe judges age from an
# injected clock (FM_NOW) and never sets a file time, so these cases write
# every fixture file once and move only FM_NOW.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-age-anchor-tests)

# One unknown-but-alive Codex pane with an old worktree file. FM_NOW is the
# status file's own mtime plus <quiet-secs>, so the pane's quiet age is exact
# and no file time moves. old.c is written before the status line, so its mtime
# never exceeds the status mtime; new.c, with recent-write, lands a second after.
age_anchor_case() {  # <quiet-secs> <case-name> [recent-write]
  local quiet=$1 name=$2 recent=${3:-} dir state fakebin out capture_file window key pid status_m
  dir=$(make_case "$name"); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-ageanchor"
  printf 'unreadable long Codex turn\n' > "$capture_file"
  mkdir -p "$dir/wt/src"
  : > "$dir/wt/src/old.c"
  printf 'window=%s\nkind=ship\nharness=codex\nbackend=tmux\nworktree=%s\n' \
    "$window" "$dir/wt" > "$state/ageanchor.meta"
  printf 'working: recovering source files\n' > "$state/ageanchor.status"
  if [ -n "$recent" ]; then
    sleep 1.1
    : > "$dir/wt/src/new.c"
  fi
  printf '%s' "$(seen_sig "$state/ageanchor.status")" > "$state/.seen-ageanchor_status"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'unreadable long Codex turn')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  status_m=$(file_mtime "$state/ageanchor.status")
  AGE_ANCHOR_BEFORE="$status_m $(file_mtime "$dir/wt/src/old.c")"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  export FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" FM_FAKE_TMUX_CURRENT_COMMAND=codex
  export FM_PAUSE_RESURFACE_SECS=999

  export FM_NOW=$(( status_m + quiet ))
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || fail "[$name] the first unknown-but-alive stale sight did not surface"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "[$name] the first alarm changed its wording"
  ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the first alarm"

  printf 'unreadable long Codex turn, later viewport\n' > "$capture_file"
  printf '%s' "$(hash_text 'earlier unreadable Codex turn')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$out"
  AGE_ANCHOR_STATE=$state AGE_ANCHOR_OUT=$out
  watch_bg "$state" "$fakebin" "$out"
  AGE_ANCHOR_PID=$!
  AGE_ANCHOR_DIR=$dir
}

age_anchor_finish() {  # <case-name>
  unset FM_NOW FM_FAKE_CREW_STATE FM_FAKE_TMUX_WINDOW FM_FAKE_TMUX_CAPTURE FM_FAKE_TMUX_CURRENT_COMMAND FM_PAUSE_RESURFACE_SECS
  [ "$AGE_ANCHOR_BEFORE" = "$(file_mtime "$AGE_ANCHOR_STATE/ageanchor.status") $(file_mtime "$AGE_ANCHOR_DIR/wt/src/old.c")" ] \
    || fail "[$1] the watcher changed a file modification time"
}

test_quiet_pane_past_the_window_escalates_without_touching_file_times() {
  age_anchor_case 241 old-quiet-pane
  wait_for_exit "$AGE_ANCHOR_PID" 600 || fail "a pane quiet for 241s with no worktree writes went silent"
  grep -Fx "stale: test:fm-ageanchor" "$AGE_ANCHOR_OUT" >/dev/null \
    || fail "a pane quiet for 241s did not escalate: $(cat "$AGE_ANCHOR_OUT")"
  age_anchor_finish old-quiet-pane
  pass "a 241s quiet pane escalates under FM_NOW and no file modification time changes"
}

expect_bounded() {  # <quiet-secs> <case-name> <description> [recent-write]
  local wakes
  age_anchor_case "$1" "$2" "${4:-}"
  wait_poll_cycle "$AGE_ANCHOR_STATE" "$AGE_ANCHOR_PID" || { reap "$AGE_ANCHOR_PID"; fail "[$2] the bounded successor exited"; }
  reap "$AGE_ANCHOR_PID"
  ack_stopped_cycle "$AGE_ANCHOR_STATE" || fail "[$2] could not acknowledge the bounded successor stop"
  [ ! -s "$AGE_ANCHOR_OUT" ] || fail "[$2] the bounded successor printed a stale wake: $(cat "$AGE_ANCHOR_OUT")"
  wakes=$(awk -F '\t' '$3 == "stale" && $4 == "test:fm-ageanchor" { n++ } END { print n + 0 }' "$AGE_ANCHOR_STATE/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 0 ] || fail "[$2] the bounded successor queued $wakes repeat wakes"
  age_anchor_finish "$2"
  pass "$3"
}

test_recent_status_keeps_the_bound() {
  expect_bounded 10 recent-status "a pane active 10s ago stays bounded under FM_NOW"
}

test_recent_worktree_write_keeps_the_bound() {
  expect_bounded 240 recent-write "a pane quiet 240s with a worktree file newer than the window stays bounded under FM_NOW" recent
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

fm_test_run \
  test_quiet_pane_past_the_window_escalates_without_touching_file_times \
  test_recent_status_keeps_the_bound \
  test_recent_worktree_write_keeps_the_bound
