#!/usr/bin/env bash
# fm-control.sh relaunch (and the fm-spawn.sh --relaunch launch half) on
# backend=hc, against a stateful fake hc CLI (FM_HC_BIN) and no real agent.
#
# hc has a recovery-grade agent-state reading but, unlike tmux and herdr, only
# a relaunch may act on it: `exit` and `interrupt` still refuse on hc. A relaunch
# restarts an agent only where the endpoint is POSITIVELY agent-free:
#   1. an idle shell (`dead`) is adopted as-is and the replacement launches into
#      the same terminal and the untouched worktree, for crewmates and scouts;
#   2. a live agent, an unreadable terminal, a finished or vanished terminal,
#      an unreadable process-group scan, and a secondmate all refuse before
#      anything is typed, created, or changed.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-control-hc-relaunch)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
TASK_TMPS=()

hc_relaunch_cleanup() {
  local d
  for d in "${TASK_TMPS[@]:-}"; do
    [ -n "$d" ] && fm_test_remove_tree "$d"
  done
  fm_test_cleanup
}
trap hc_relaunch_cleanup EXIT

# The stub keeps one terminal in <dir>/fake/<address>.json. A `send` that
# carries the replacement's launch brief turns its foreground from a shell into
# claude, which is what makes the post-launch agent-state read come up alive.
# Every send is logged; `run` is logged too, so a test can prove nothing was
# created.
make_hc_stub() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
cmd=${1:-}
last=""
for a in "$@"; do last=$a; done
case "$cmd" in
  --version) printf 'hc 0.1.18\n' ;;
  server) printf '{"live":0}\n' ;;
  connect)
    IFS= read -r _req || true
    printf '{"jsonrpc":"2.0","id":1,"result":{"generation":1}}\n'
    ;;
  schema)
    jq -n '
      ["hello","server.status","terminal.run","terminal.list","terminal.get","terminal.kill","terminal.rm","terminal.send","terminal.keys","terminal.interrupt","events.subscribe"]
      | map({name: ., errors: (if . == "terminal.send"
          then (["not_found","blocked","finished","unavailable","status_mismatch"] | map({code: -32000, data: {kind: .}}))
          else [] end)})
      | {openrpc: "1.3.2", methods: .}'
    ;;
  get)
    [ -f "$D/get.exit" ] && exit "$(cat "$D/get.exit")"
    [ -f "$D/$last.json" ] || { printf '{"error":{"kind":"not_found"}}\n' >&2; exit 3; }
    cat "$D/$last.json"
    ;;
  run) printf 'run\n' >> "$D/runs"; printf '{"address":"t9z"}\n' ;;
  send)
    addr=
    payload=
    for a in "$@"; do
      case "$a" in
        --json|--wait|--timeout) ;;
        t[0-9a-z]*) [ -n "$addr" ] || addr=$a ;;
      esac
    done
    payload=$last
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
    ;;
  read) printf 'screen\n' ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$fb/hc"
}

hometag_for() {  # <home>
  FM_HOME=$1 bash -c '. "'"$ROOT"'/bin/fm-backend.sh"; fm_backend_source hc; fm_backend_hometag'
}

# write_terminal <case-dir> <state> <foreground-name> <task-id> <worktree>
write_terminal() {
  local dir=$1 state=$2 fg=$3 id=$4 wt=$5 tag
  tag=$(hometag_for "$dir/home")
  jq -n --arg s "$state" --arg n "$fg" --arg t "fm-$id" --arg h "$tag" --arg cwd "$wt" '
    {address: "t1a", state: $s, cwd: $cwd,
     labels: {"firstmate.task": $t, "firstmate.home": $h},
     foreground: (if $n == "" then null else {name: $n, argv: [$n], cwd: $cwd, pid: 1} end)}' \
    > "$dir/fake/t1a.json"
}

# new_case <name> <id> <kind> [foreground] [state]: an hc task whose terminal
# sits at an idle shell (the post-core-restart shape) unless told otherwise.
new_case() {
  local dir="$TMP_ROOT/$1-$RANDOM" id=$2 kind=$3 fg=${4:-zsh} state=${5:-live}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt"
  mkdir -p "$home/state" "$home/data/$id" "$dir/fake" "$dir/user-home"
  make_hc_stub "$dir"
  fm_git_worktree "$proj" "$wt" "task-$id"
  printf 'uncommitted work\n' > "$wt/WORK.txt"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise hc relaunch behavior for $id.

## Firstmate spec
Preserve the task while replacing its agent process.
EOF
  {
    echo "window=fmtest:t1a"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=claude"
    echo "kind=$kind"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
    echo "backend=hc"
    echo "hc_session=fmtest"
    echo "hc_terminal=t1a"
    [ "$kind" != ship ] || echo "branch=fm/$id"
  } > "$home/state/$id.meta"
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

assert_untouched() {  # <case-dir> <message>
  [ ! -s "$1/fake/sent" ] || fail "$2: nothing may be typed into the terminal"$'\n'"$(cat "$1/fake/sent")"
  [ ! -e "$1/fake/runs" ] || fail "$2: no terminal may be created"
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
  [ ! -e "$dir/fake/runs" ] || fail "a relaunch must not create a terminal"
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
  local dir out rc before
  dir=$(new_case live rl3 ship claude)
  before=$(meta_sum "$dir" rl3)
  out=$(hc_env "$dir" "$CONTROL" rl3 relaunch --note "x"); rc=$?
  [ "$rc" -ne 0 ] || fail "a relaunch must refuse while an agent is live"$'\n'"$out"
  assert_contains "$out" "reads 'alive'" "the refusal should name the live agent"
  assert_untouched "$dir" "a live-agent refusal"
  [ "$(meta_sum "$dir" rl3)" = "$before" ] || fail "the task record must be unchanged"
  pass "fm-control relaunch on hc: a live agent refuses and nothing changes"
}

test_unreadable_endpoint_refuses() {
  local dir out rc
  dir=$(new_case unreadable rl4 ship)
  printf '1' > "$dir/fake/get.exit"
  out=$(hc_env "$dir" "$CONTROL" rl4 relaunch --note "x"); rc=$?
  [ "$rc" -ne 0 ] || fail "an unreadable hc terminal must refuse"$'\n'"$out"
  assert_untouched "$dir" "an unreadable-endpoint refusal"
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
  assert_untouched "$dir" "an unreadable-scan refusal"
  pass "fm-control relaunch on hc: an unreadable process-group scan refuses"
}

test_finished_terminal_refuses_without_creating_one() {
  local dir out rc
  dir=$(new_case finished rl6 ship zsh finished)
  out=$(hc_env "$dir" "$CONTROL" rl6 relaunch --note "x"); rc=$?
  [ "$rc" -ne 0 ] || fail "a finished hc terminal must refuse"$'\n'"$out"
  assert_contains "$out" "reads 'missing'" "the refusal should name the finished terminal"
  assert_untouched "$dir" "a finished-terminal refusal"
  pass "fm-control relaunch on hc: a finished terminal refuses and nothing is recreated"
}

test_vanished_terminal_refuses_without_creating_one() {
  local dir out rc
  dir=$(new_case vanished rl7 ship)
  rm -f "$dir/fake/t1a.json"
  out=$(hc_env "$dir" "$CONTROL" rl7 relaunch --note "x"); rc=$?
  [ "$rc" -ne 0 ] || fail "a vanished hc terminal must refuse"$'\n'"$out"
  assert_untouched "$dir" "a vanished-terminal refusal"
  pass "fm-control relaunch on hc: a vanished terminal refuses and nothing is recreated"
}

test_secondmate_is_out_of_scope() {
  local dir out rc
  dir=$(new_case mate rl8 secondmate)
  out=$(hc_env "$dir" "$CONTROL" rl8 relaunch); rc=$?
  [ "$rc" -ne 0 ] || fail "a secondmate relaunch on hc must refuse"$'\n'"$out"
  assert_contains "$out" "secondmate" "the refusal should name the secondmate scope"
  assert_untouched "$dir" "a secondmate refusal"
  out=$(hc_env "$dir" "$SPAWN" rl8 --relaunch); rc=$?
  [ "$rc" -ne 0 ] || fail "fm-spawn --relaunch of a secondmate on hc must refuse"$'\n'"$out"
  assert_contains "$out" "does not support relaunching secondmate" "the spawn refusal should name the secondmate scope"
  assert_untouched "$dir" "a secondmate spawn refusal"
  pass "fm-control relaunch on hc: a secondmate refuses"
}

test_exit_and_interrupt_still_refuse_on_hc() {
  local dir out rc
  dir=$(new_case exit rl9 ship claude)
  out=$(hc_env "$dir" "$CONTROL" rl9 exit); rc=$?
  [ "$rc" -ne 0 ] || fail "exit must still refuse on hc"$'\n'"$out"
  assert_contains "$out" "recovery-grade" "exit should keep its classifier refusal"
  assert_untouched "$dir" "an exit refusal"
  pass "fm-control exit on hc: unchanged, still refuses"
}

test_direct_spawn_relaunch_refuses_a_live_agent() {
  local dir out rc
  dir=$(new_case spawnlive rl10 ship claude)
  out=$(hc_env "$dir" "$SPAWN" rl10 --relaunch); rc=$?
  [ "$rc" -ne 0 ] || fail "fm-spawn --relaunch must refuse a live hc agent"$'\n'"$out"
  assert_untouched "$dir" "a direct spawn refusal"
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
  test_exit_and_interrupt_still_refuse_on_hc \
  test_direct_spawn_relaunch_refuses_a_live_agent
