#!/usr/bin/env bash
# fm-control.sh relaunch (and the fm-spawn.sh --relaunch launch half) on
# backend=hc, against the shared fake hc CLI and no real agent.
# docs/agent-control.md owns the relaunch contract.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-control-hc-relaunch)
TASK_TMPS=()

hc_relaunch_cleanup() {
  local d
  for d in "${TASK_TMPS[@]:-}"; do
    [ -n "$d" ] && fm_test_remove_tree "$d"
  done
  fm_test_cleanup
}
trap hc_relaunch_cleanup EXIT

# A `send` that carries the replacement's launch brief turns the terminal's
# foreground from a shell into claude, which is what makes the post-launch
# agent-state read come up alive. Every send payload lands in <dir>/fake/sent.
write_send_handler() {  # <dir>
  cat > "$1/fake/send" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
payload=${!#}
case "$payload" in
  ". '"*"'") staged=${payload#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || payload=$(cat "$staged") ;;
esac
printf '%s\n' "$payload" >> "$D/sent"
case "$payload" in
  *'encode launch-brief'* | *'Firstmate operational input waiting: read'*)
    jq '.foreground = {name: "claude", argv: ["claude"], cwd: .cwd, pid: 1}' \
      "$D/t1a.json" > "$D/t1a.tmp" && mv "$D/t1a.tmp" "$D/t1a.json"
    ;;
esac
printf '{"started":true,"wait":{"status":"working"}}\n'
SH
  chmod +x "$1/fake/send"
}

# write_terminal <case-dir> <state> <foreground-name> <task-id> <worktree>
write_terminal() {
  local dir=$1 state=$2 fg=$3 id=$4 wt=$5 tag
  tag=$(fm_hc_hometag "$dir/home")
  jq -n --arg s "$state" --arg n "$fg" --arg t "fm-$id" --arg h "$tag" --arg cwd "$wt" '
    {address: "t1a", state: $s, cwd: $cwd,
     labels: {"firstmate.task": $t, "firstmate.home": $h},
     foreground: (if $n == "" then null else {name: $n, argv: [$n], cwd: $cwd, pid: 1} end)}' \
    > "$dir/fake/t1a.json"
}

# new_case <name> <id> <kind> [foreground] [state]: an hc task whose terminal
# sits at an idle shell (the post-core-restart shape) unless told otherwise.
new_case() {
  local dir="$TMP_ROOT/$1" id=$2 kind=$3 fg=${4:-zsh} state=${5:-live}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt"
  mkdir -p "$home/state" "$home/data/$id" "$dir/fake" "$dir/user-home"
  : > "$dir/fake/calls.log"
  fm_fake_hc "$(fm_fakebin "$dir")"
  write_send_handler "$dir"
  fm_git_worktree "$proj" "$wt" "task-$id"
  printf 'uncommitted work\n' > "$wt/WORK.txt"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise hc relaunch behavior for $id.

## Firstmate spec
Preserve the task while replacing its agent process.
EOF
  fm_write_meta "$home/state/$id.meta" \
    "window=fmtest:t1a" "endpoint_task_id=$id" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=$kind" "mode=no-mistakes" "yolo=off" "tasktmp=/tmp/fm-$id" \
    "model=default" "effort=default" "backend=hc" "hc_session=fmtest" "hc_terminal=t1a"
  if [ "$kind" = ship ]; then echo "branch=fm/$id" >> "$home/state/$id.meta"; fi
  meta_sum "$dir" "$id" > "$dir/meta.sum"
  write_terminal "$dir" "$state" "$fg" "$id" "$wt"
  TASK_TMPS+=("/tmp/fm-$id")
  printf '%s\n' "$dir"
}

hc_env() {  # <case-dir> <cmd...>
  local dir=$1; shift
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FAKE_HC_DIR="$dir/fake" \
    FM_HC_BIN="$dir/fakebin/hc" HC_SESSION=fmtest \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=2 \
    "$@" 2>&1
}

meta_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.meta" | tail -1 | cut -d= -f2-
}

meta_sum() { cksum < "$1/home/state/$2.meta"; }

# assert_untouched <case-dir> <id> <message>
assert_untouched() {
  [ ! -s "$1/fake/sent" ] || fail "$3: nothing may be typed into the terminal"$'\n'"$(cat "$1/fake/sent")"
  assert_not_contains "$(cat "$1/fake/calls.log")" "hc run" "$3: no terminal may be created"
  [ "$(meta_sum "$1" "$2")" = "$(cat "$1/meta.sum")" ] || fail "$3: the task record must be unchanged"
  [ "$(cat "$1/wt/WORK.txt")" = 'uncommitted work' ] || fail "$2: the worktree must be left as it was"
}

test_idle_shell_is_adopted_and_relaunched_in_place() {
  local dir out rc
  dir=$(new_case ship rl1 ship)
  out=$(hc_env "$dir" "$CONTROL" rl1 relaunch --note "core restarted"); rc=$?
  expect_code 0 "$rc" "a relaunch onto an idle hc shell should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched rl1 harness=claude" "the outcome should name the relaunch"
  assert_contains "$out" "backend=hc endpoint=fmtest:t1a" "the same terminal should be reused"
  [ "$(meta_field "$dir" rl1 hc_session)" = fmtest ] || fail "hc_session must survive the relaunch"
  [ "$(meta_field "$dir" rl1 hc_terminal)" = t1a ] || fail "hc_terminal must survive the relaunch"
  [ "$(meta_field "$dir" rl1 window)" = fmtest:t1a ] || fail "the endpoint must be reused, not recreated"
  [ "$(meta_field "$dir" rl1 worktree)" = "$dir/wt" ] || fail "the worktree must be reused"
  assert_not_contains "$(cat "$dir/fake/calls.log")" "hc run" "a relaunch must not create a terminal"
  [ "$(cat "$dir/wt/WORK.txt")" = 'uncommitted work' ] || fail "uncommitted edits must survive"
  assert_grep "Firstmate operational input waiting: read" "$dir/fake/sent" "the replacement should have been launched"
  assert_no_grep "/exit" "$dir/fake/sent" "no exit command may be typed into an agent-free shell"
  pass "fm-control relaunch on hc: an idle shell is adopted and the replacement launches in place"
}

test_scout_relaunch_on_hc() {
  local dir out rc
  dir=$(new_case scout rl2 scout)
  out=$(hc_env "$dir" "$CONTROL" rl2 relaunch --note "core restarted"); rc=$?
  expect_code 0 "$rc" "a scout relaunch onto an idle hc shell should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl2 kind)" = scout ] || fail "kind must survive the relaunch"
  pass "fm-control relaunch on hc: a scout is relaunched too"
}

test_live_agent_refuses_before_anything_changes() {
  local dir out rc
  dir=$(new_case live rl3 ship claude)
  out=$(hc_env "$dir" "$CONTROL" rl3 relaunch --note "x"); rc=$?
  [ "$rc" -ne 0 ] || fail "a relaunch must refuse while an agent is live"$'\n'"$out"
  assert_contains "$out" "reads 'alive'" "the refusal should name the live agent"
  assert_untouched "$dir" rl3 "a live-agent refusal"
  pass "fm-control relaunch on hc: a live agent refuses and nothing changes"
}

test_unreadable_endpoint_refuses() {
  local dir out rc
  dir=$(new_case unreadable rl4 ship)
  printf '1' > "$dir/fake/t1a.exit"
  out=$(hc_env "$dir" "$CONTROL" rl4 relaunch --note "x"); rc=$?
  [ "$rc" -ne 0 ] || fail "an unreadable hc terminal must refuse"$'\n'"$out"
  assert_contains "$out" "reads 'unreadable'" "the refusal should name the unreadable terminal"
  assert_untouched "$dir" rl4 "an unreadable-endpoint refusal"
  pass "fm-control relaunch on hc: an unreadable terminal refuses"
}

test_unreadable_process_scan_refuses() {
  local dir out rc
  dir=$(new_case scan rl5 ship)
  cat > "$dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$dir/fakebin/ps"
  out=$(hc_env "$dir" "$CONTROL" rl5 relaunch --note "x"); rc=$?
  [ "$rc" -ne 0 ] || fail "a shell read while the process scan fails must not count as agent-free"$'\n'"$out"
  assert_contains "$out" "reads 'unreadable'" "the refusal should report the unreadable scan"
  assert_untouched "$dir" rl5 "an unreadable-scan refusal"
  pass "fm-control relaunch on hc: an unreadable process-group scan refuses"
}

test_finished_terminal_refuses_without_creating_one() {
  local dir out rc
  dir=$(new_case finished rl6 ship zsh finished)
  out=$(hc_env "$dir" "$CONTROL" rl6 relaunch --note "x"); rc=$?
  [ "$rc" -ne 0 ] || fail "a finished hc terminal must refuse"$'\n'"$out"
  assert_contains "$out" "reads 'missing'" "the refusal should name the finished terminal"
  assert_untouched "$dir" rl6 "a finished-terminal refusal"
  pass "fm-control relaunch on hc: a finished terminal refuses and nothing is recreated"
}

test_vanished_terminal_refuses_without_creating_one() {
  local dir out rc
  dir=$(new_case vanished rl7 ship)
  rm -f "$dir/fake/t1a.json"
  out=$(hc_env "$dir" "$CONTROL" rl7 relaunch --note "x"); rc=$?
  [ "$rc" -ne 0 ] || fail "a vanished hc terminal must refuse"$'\n'"$out"
  assert_contains "$out" "reads 'missing'" "the refusal should name the vanished terminal"
  assert_untouched "$dir" rl7 "a vanished-terminal refusal"
  pass "fm-control relaunch on hc: a vanished terminal refuses and nothing is recreated"
}

test_secondmate_is_out_of_scope() {
  local dir out rc
  dir=$(new_case mate rl8 secondmate)
  out=$(hc_env "$dir" "$CONTROL" rl8 relaunch); rc=$?
  [ "$rc" -ne 0 ] || fail "a secondmate relaunch on hc must refuse"$'\n'"$out"
  assert_contains "$out" "secondmate" "the refusal should name the secondmate scope"
  assert_untouched "$dir" rl8 "a secondmate refusal"
  out=$(hc_env "$dir" "$SPAWN" rl8 --relaunch); rc=$?
  [ "$rc" -ne 0 ] || fail "fm-spawn --relaunch of a secondmate on hc must refuse"$'\n'"$out"
  assert_contains "$out" "does not support relaunching secondmate" "the spawn refusal should name the secondmate scope"
  assert_untouched "$dir" rl8 "a secondmate spawn refusal"
  pass "fm-control relaunch on hc: a secondmate refuses"
}

test_exit_still_refuses_on_hc() {
  local dir out rc
  dir=$(new_case exit rl9 ship claude)
  out=$(hc_env "$dir" "$CONTROL" rl9 exit); rc=$?
  [ "$rc" -ne 0 ] || fail "exit must still refuse on hc"$'\n'"$out"
  assert_contains "$out" "recovery-grade" "exit should keep its classifier refusal"
  assert_untouched "$dir" rl9 "an exit refusal"
  pass "fm-control exit on hc: unchanged, still refuses"
}

test_direct_spawn_relaunch_refuses_a_live_agent() {
  local dir out rc
  dir=$(new_case spawnlive rl10 ship claude)
  out=$(hc_env "$dir" "$SPAWN" rl10 --relaunch); rc=$?
  [ "$rc" -ne 0 ] || fail "fm-spawn --relaunch must refuse a live hc agent"$'\n'"$out"
  assert_contains "$out" "reads 'alive'" "the spawn refusal should name the live agent"
  assert_untouched "$dir" rl10 "a direct spawn refusal"
  pass "fm-spawn --relaunch on hc: a live agent refuses"
}

fm_test_run \
  test_idle_shell_is_adopted_and_relaunched_in_place \
  test_scout_relaunch_on_hc \
  test_live_agent_refuses_before_anything_changes \
  test_unreadable_endpoint_refuses \
  test_unreadable_process_scan_refuses \
  test_finished_terminal_refuses_without_creating_one \
  test_vanished_terminal_refuses_without_creating_one \
  test_secondmate_is_out_of_scope \
  test_exit_still_refuses_on_hc \
  test_direct_spawn_relaunch_refuses_a_live_agent
