#!/usr/bin/env bash
# tests/fm-backend-hc.test.sh - fake-hc-CLI unit tests for the herdr-core
# session-provider adapter (bin/backends/hc.sh) and its dispatcher arms in
# bin/fm-backend.sh. tests/fm-backend-hc-smoke.test.sh drives a real isolated
# hc core; this suite pins selection, identity, keys, liveness, and close
# behavior with a stub so it runs everywhere.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-backend-hc-tests)

# `events` prints <dir>/events.out, then ends when <dir>/events.end exists
# (exits 1 at once when <dir>/events.fail exists) and otherwise holds the
# stream open, as the real core does. FAKE_HC_FEATURES lists hello.features.
# The stub answers `get` from <dir>/<address>.json (exit from <address>.exit,
# 3 = not_found when no file exists), `ls` from <dir>/ls.json, `run` with
# <dir>/run.json, `schema` with the methods and error kinds the adapter needs
# (FAKE_HC_SCHEMA_DROP_METHOD / _DROP_KIND remove one, _FAIL / _BAD break it),
# `interrupt` with <dir>/interrupt.json (exit from interrupt.exit), `machine ls`
# from <dir>/machine.json, `exec` from <dir>/exec.out (exit <dir>/exec.exit),
# and removes <address>.json on `rm` unless <dir>/rm-sticks exists. A '/' in a
# machine address becomes '+' in the file name. Every call is logged with its HC_SESSION and HC_SOCKET.
make_hc_fakebin() {  # <dir> -> echoes fakebin dir
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
{
  printf 'HC_SESSION=%s HC_SOCKET=%s' "${HC_SESSION:-}" "${HC_SOCKET:-}"
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$D/log"
cmd=${1:-}
last=""
for a in "$@"; do last=$a; done
key=${last//\//+}
case "$cmd" in
  --version) printf 'hc %s\n' "${FAKE_HC_VERSION:-0.1.14}" ;;
  server) printf '{"live":0}\n' ;;
  connect)
    IFS= read -r _req || true
    feats=""
    if [ -n "${FAKE_HC_FEATURES:-}" ]; then
      feats=$(printf '%s' "$FAKE_HC_FEATURES" | sed 's/[^,][^,]*/"&"/g')
      feats=",\"features\":[$feats]"
    fi
    printf '{"jsonrpc":"2.0","id":1,"result":{"generation":%s%s,"methods":%s}}\n' \
      "${FAKE_HC_GENERATION:-1}" "$feats" "${FAKE_HC_METHODS:-[\"hello\"]}"
    ;;
  wait) cat "$D/wait.json" 2>/dev/null || printf '{"reason":"timeout"}\n' ;;
  events)
    [ -e "$D/events.fail" ] && exit 1
    cat "$D/events.out" 2>/dev/null
    [ -e "$D/events.end" ] && exit 0
    exec sleep 30
    ;;
  ls) cat "$D/ls.json" 2>/dev/null || printf '{"terminals":[]}\n' ;;
  run) cat "$D/run.json" ;;
  machine) cat "$D/machine.json" 2>/dev/null || printf '{"machines":[]}\n' ;;
  exec)
    cat "$D/exec.out" 2>/dev/null
    exit "$(cat "$D/exec.exit" 2>/dev/null || echo 0)"
    ;;
  get)
    [ -f "$D/$key.exit" ] && exit "$(cat "$D/$key.exit")"
    [ -f "$D/$key.json" ] || { printf '{"error":{"kind":"not_found"}}\n' >&2; exit 3; }
    cat "$D/$key.json"
    ;;
  schema)
    [ -n "${FAKE_HC_SCHEMA_FAIL:-}" ] && exit 1
    [ -n "${FAKE_HC_SCHEMA_BAD:-}" ] && { printf 'not json\n'; exit 0; }
    jq -n --arg dm "${FAKE_HC_SCHEMA_DROP_METHOD:-}" --arg dk "${FAKE_HC_SCHEMA_DROP_KIND:-}" '
      ["hello","server.status","terminal.run","terminal.list","terminal.get","terminal.kill","terminal.rm","terminal.send","terminal.keys","terminal.interrupt","events.subscribe"]
      | map(select(. != $dm))
      | map({name: ., errors: (if . == "terminal.send"
          then (["not_found","blocked","finished","unavailable","status_mismatch"] | map(select(. != $dk)) | map({code: -32000, data: {kind: .}}))
          else [] end)})
      | {openrpc: "1.3.2", methods: .}'
    ;;
  interrupt)
    [ -f "$D/interrupt.exit" ] && exit "$(cat "$D/interrupt.exit")"
    cat "$D/interrupt.json" 2>/dev/null || printf '{"key":"esc","outcome":"stopped"}\n'
    ;;
  rm) [ -e "$D/rm-sticks" ] || rm -f "$D/$key.json"; printf '{}\n' ;;
  read) printf 'screen of %s\n' "$last" ;;
  send)
    if [ -f "$D/send.exit" ]; then
      printf '{"error":{"kind":"%s"}}\n' "$(cat "$D/send.kind" 2>/dev/null || echo blocked)" >&2
      exit "$(cat "$D/send.exit")"
    fi
    cat "$D/send.json" 2>/dev/null || printf '{"started":true,"wait":{"status":"working"}}\n'
    ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$fb/hc"
  printf '%s\n' "$fb"
}

# Each case runs in its own shell with a fresh stub directory and home.
setup_case() {  # <name> -> sets D, FB, HOMEDIR
  D="$TMP_ROOT/$1"
  mkdir -p "$D"
  FB=$(make_hc_fakebin "$D")
  HOMEDIR="$D/home"
  mkdir -p "$HOMEDIR"
}

# hc_shell <script>: run <script> in bash with the adapter sourced against the
# stub. FM_HC_BIN pins the stub so an inherited FM_HC_BIN or an installed
# herdr-core never wins; CASE_HC_BIN overrides it for binary-resolution cases.
# CASE_LAUNCHER is the launching terminal's HC_TERMINAL_ID, empty by default so
# a test run inside an hc terminal never inherits the real one.
# HOMETAG is exported so the script can build matching labels.
hc_shell() {  # <script>
  FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN=${CASE_HC_BIN:-$FB/hc} \
    FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    HC_SESSION=fmtest HC_TERMINAL_ID=${CASE_LAUNCHER:-} bash -c '
      . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
      fm_backend_source hc || { echo "source failed" >&2; exit 90; }
      HOMETAG=$(fm_backend_hometag)
      '"$1"
}

# terminal_json <address> <state> <task-label> <home> <fg-name> <fg-argv0>
write_terminal() {
  jq -n --arg a "$2" --arg s "$3" --arg t "$4" --arg h "$5" --arg n "$6" --arg v "$7" '
    {address: $a, state: $s, labels: {"firstmate.task": $t, "firstmate.home": $h},
     cwd: "/start", foreground: (if $n == "" then null else {name: $n, argv: [$v], cwd: "/live", pid: 1} end)}' \
    > "$1/$2.json"
}

# set_status <address> <state> [kind] [msg]: give a written terminal a native status.
set_status() {
  jq --arg s "$2" --arg k "${3:-}" --arg m "${4:-}" \
    '.status = ({app: "claude-code", state: $s} + (if $k == "" then {} else {kind: $k, msg: $m} end))' \
    "$D/$1.json" > "$D/$1.tmp" && mv "$D/$1.tmp" "$D/$1.json"
}

hometag_of() {
  FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_source hc; fm_backend_hometag'
}

# expect_refused <cmd...>: the command must exit nonzero.
expect_refused() {
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "expected a refusal from: ${*: -1}"
}

FM_TEST_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

test_hc_is_spawn_capable_and_needs_app_signals() {
  local out
  # HC_TERMINAL_ID alone is never a selection: it reaches every process an hc
  # terminal starts. This env lacks the app-terminal claim defined in
  # docs/hc-backend.md "Runtime auto-detection"; an open window is irrelevant.
  out=$(bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_validate_spawn hc && echo spawn-ok
    unset TMUX HERDR_ENV CMUX_WORKSPACE_ID TERM_PROGRAM REX_BLOCK __CFBundleIdentifier HC_TERMINAL_SOCKET
    HC_TERMINAL_ID=t7 HC_SESSION=x HERDR_APP_HOME="'"$TMP_ROOT"'/no-app-home" fm_backend_detect >/dev/null && echo detected || echo not-detected
    fm_backend_required_tools hc' 2>&1)
  assert_contains "$out" spawn-ok "hc must be spawn-capable"
  assert_contains "$out" not-detected "bare HC_TERMINAL_* markers without an app signal must not select hc"
  assert_contains "$out" "hc jq treehouse" "hc needs hc, jq and treehouse"
  pass "hc: spawn-capable, detects only on the Herdr app signals, with its tool set"
}

test_create_task_is_independent_labeled_and_refuses_duplicates() {
  local out tag
  setup_case create
  printf '{"address":"t9"}\n' > "$D/run.json"
  out=$(hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj')
  assert_equals "$out" t9 "create_task prints the new address"
  tag=$(hometag_of)
  out=$(grep $'\x1frun\x1f' "$D/log")
  for want in HC_SESSION=fmtest --outlive-parent --no-notify $'--cwd\x1f/proj' \
    "firstmate.task=fm-a1" "firstmate.home=$tag" "herdr.space=fm-$tag" "herdr.tab=$tag-fm-a1"; do
    assert_contains "$out" "$want" "hc run must carry $want"
  done
  printf '{"terminals":[{"address":"t9"}]}\n' > "$D/ls.json"
  : > "$D/log"
  expect_refused hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj'
  assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "a live duplicate must not start a second terminal"
  pass "hc: create_task starts an independent labeled terminal and refuses a duplicate"
}

# run_args: the logged `hc run` line of the last create_task call.
run_args() { grep $'\x1frun\x1f' "$D/log"; }

# write_launcher <address> [task-label] [home]: a terminal the launcher could run in.
write_launcher() {
  jq -n --arg a "$1" --arg t "${2:-}" --arg h "${3:-}" '
    {address: $a, state: "live", labels: (if $t == "" then {} else {"firstmate.task": $t, "firstmate.home": $h} end)}' \
    > "$D/$1.json"
}

test_create_task_nests_under_the_launching_terminal() {
  local out
  setup_case parent-known
  printf '{"address":"t9"}\n' > "$D/run.json"
  write_launcher t3
  CASE_LAUNCHER=t3 hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj' >/dev/null
  out=$(run_args)
  assert_contains "$out" $'--parent\x1ft3\x1f' "a known launcher must become the parent"
  assert_not_contains "$out" --no-parent "a parented terminal must not also say --no-parent"
  assert_contains "$out" --outlive-parent "a child must outlive its parent"
  assert_contains "$out" --no-notify "a child must not type notes into its parent"
  pass "hc: create_task nests under the launching terminal and keeps --outlive-parent"
}

test_create_task_without_a_known_launcher_has_no_parent() {
  local out
  setup_case parent-unknown
  printf '{"address":"t9"}\n' > "$D/run.json"
  hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj' >/dev/null
  out=$(run_args)
  assert_contains "$out" --no-parent "no HC_TERMINAL_ID must give --no-parent"
  assert_not_contains "$out" --parent$'\x1f' "no HC_TERMINAL_ID must not name a parent"
  assert_contains "$out" --outlive-parent "--outlive-parent stays without a parent"
  : > "$D/log"
  CASE_LAUNCHER=t3 hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj' >/dev/null
  assert_contains "$(run_args)" --no-parent "a launcher that is not in the session must give --no-parent"
  write_launcher t3 fm-other "firstmate-deadbeef"
  : > "$D/log"
  CASE_LAUNCHER=t3 hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj' >/dev/null
  assert_contains "$(run_args)" --no-parent "another home's terminal must never become the parent"
  : > "$D/log"
  CASE_LAUNCHER='t3;x' hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj' >/dev/null
  assert_contains "$(run_args)" --no-parent "a malformed launcher address must give --no-parent"
  pass "hc: create_task falls back to --no-parent when the launcher is unknown or foreign"
}

test_secondmate_workers_nest_under_the_secondmate_terminal() {
  local out
  setup_case parent-secondmate
  printf '{"address":"t9"}\n' > "$D/run.json"
  printf 'edith\n' > "$HOMEDIR/.fm-secondmate-home"
  write_launcher t4 fm-edith firstmate-deadbeef
  write_launcher t5 fm-friday firstmate-deadbeef
  write_launcher t6
  CASE_LAUNCHER=t4 hc_shell 'fm_backend_hc_create_task fmtest fm-w1 /proj' >/dev/null
  assert_contains "$(run_args)" $'--parent\x1ft4\x1f' "a secondmate's worker nests under that secondmate's terminal"
  for other in t5 t6; do
    : > "$D/log"
    CASE_LAUNCHER=$other hc_shell 'fm_backend_hc_create_task fmtest fm-w1 /proj' >/dev/null
    out=$(run_args)
    assert_contains "$out" --no-parent "a secondmate home must not parent under terminal $other"
  done
  pass "hc: a secondmate's workers nest under its own terminal only"
}

test_control_interrupt_delivers_the_harness_keys() {
  local tag out rc=0 id=hcint1
  setup_case interrupt
  tag=$(hometag_of)
  write_terminal "$D" t2 live "fm-$id" "$tag" 2.1.312 claude
  mkdir -p "$HOMEDIR/state" "$HOMEDIR/data"
  printf 'window=fmtest:t2\nendpoint_task_id=%s\nworktree=%s\nproject=%s\nharness=claude\nkind=scout\nbackend=hc\nhc_session=fmtest\nhc_terminal=t2\n' \
    "$id" "$D" "$D" > "$HOMEDIR/state/$id.meta"
  out=$(FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    FM_STATE_OVERRIDE="$HOMEDIR/state" FM_DATA_OVERRIDE="$HOMEDIR/data" FM_CONTROL_POLL=0.05 \
    "$FM_TEST_ROOT/bin/fm-control.sh" "$id" interrupt 2>&1) || rc=$?
  expect_code 0 "$rc" "interrupt on an hc task should succeed"$'\n'"$out"
  assert_contains "$(grep $'\x1fkeys\x1f' "$D/log")" $'keys\x1f--json\x1ft2\x1f--\x1fesc' "interrupt must press Escape on the recorded terminal"
  pass "hc: fm-control interrupt delivers the harness's interrupt key"
}

test_foreign_or_unlabeled_terminal_gets_no_input_and_no_close() {
  local tag
  setup_case foreign
  tag=$(hometag_of)
  write_terminal "$D" t3 live fm-other "$tag" zsh /bin/zsh
  write_terminal "$D" t4 live fm-a1 other-home zsh /bin/zsh
  write_terminal "$D" t5 live "" "" zsh /bin/zsh
  expect_refused hc_shell 'fm_backend_send_key hc fmtest:t3 Enter fm-a1'
  expect_refused hc_shell 'fm_backend_send_key hc fmtest:t4 Enter fm-a1'
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t5'
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t4'
  assert_not_contains "$(cat "$D/log")" $'\x1fkeys\x1f' "no key may reach a foreign terminal"
  assert_not_contains "$(cat "$D/log")" $'\x1fkill\x1f' "no foreign terminal may be closed"
  pass "hc: another task's, another home's, or an unlabeled terminal gets no input and no close"
}

test_invalid_session_never_reaches_hc() {
  setup_case session
  expect_refused hc_shell 'fm_backend_hc_cli "" ls'
  expect_refused hc_shell 'fm_backend_send_key hc :t2 Enter'
  assert_equals "$(cat "$D/log" 2>/dev/null)" "" "an empty or malformed session must not call hc"
  pass "hc: an empty session never falls through to the ambient core"
}

# hc 0.1.14 lets an exported HC_SOCKET win over HC_SESSION, so an inherited one
# would send every call to another core.
test_inherited_socket_never_overrides_the_session() {
  setup_case socket
  HC_SOCKET=/elsewhere/other.sock hc_shell 'fm_backend_hc_cli fmtest ls' >/dev/null
  assert_contains "$(cat "$D/log")" "HC_SESSION=fmtest HC_SOCKET="$'\x1f'"ls" "hc must run with HC_SOCKET unset"
  pass "hc: an inherited HC_SOCKET never overrides the session pin"
}

test_agent_state_classifies_foreground_and_absence() {
  local tag out
  setup_case state
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" 2.1.312 claude
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  write_terminal "$D" t3 finished fm-a1 "$tag" "" ""
  write_terminal "$D" t4 live fm-a1 "$tag" node node
  write_terminal "$D" t5 live fm-a1 "$tag" "" ""
  printf '1\n' > "$D/t6.exit"
  # shellcheck disable=SC2016 # the inner shell expands it
  out=$(hc_shell 'for a in t1 t2 t3 t4 t5 t6 t7; do printf "%s=%s " $a "$(fm_backend_agent_state hc fmtest:$a)"; done')
  assert_equals "$out" "t1=alive t2=dead t3=missing t4=ambiguous t5=unreadable t6=unreadable t7=missing " \
    "agent_state over claude, shell, finished, other, no foreground, core error, not found"
  pass "hc: agent_state maps foreground, finished, not_found and core errors onto the shared vocabulary"
}

test_agent_state_reads_a_shell_wrappers_group() {
  local tag out wrapper
  setup_case wrapper
  tag=$(hometag_of)
  # A shell wrapper in its own process group, waiting on a harness child.
  set -m
  bash -c '(exec -a claude sleep 30); :' &
  wrapper=$!
  set +m
  write_terminal "$D" t9 live fm-a1 "$tag" bash bash
  jq --argjson p "$wrapper" '.foreground.pid = $p' "$D/t9.json" > "$D/t9.tmp" && mv "$D/t9.tmp" "$D/t9.json"
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -g "$wrapper" -f '^claude' >/dev/null && break; sleep 0.1; done
  out=$(hc_shell 'fm_backend_agent_state hc fmtest:t9')
  kill -- "-$wrapper" 2>/dev/null || true
  wait "$wrapper" 2>/dev/null || true
  assert_equals "$out" alive "a shell wrapper running a harness child is alive"
  pass "hc: agent_state reads a shell wrapper's process group before calling it dead"
}

test_kill_proves_the_terminal_is_gone() {
  local tag
  setup_case kill
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  hc_shell 'fm_backend_kill hc fmtest:t1' || fail "closing a live own terminal must succeed"
  assert_contains "$(cat "$D/log")" $'\x1fkill\x1f--json\x1ft1' "kill must end the program"
  assert_contains "$(cat "$D/log")" $'\x1frm\x1f--json\x1ft1' "kill must remove the terminal"
  hc_shell 'fm_backend_kill hc fmtest:t1' || fail "an already-gone terminal is a silent success"
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  touch "$D/rm-sticks"
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t2'
  pass "hc: kill ends and removes the terminal and refuses when it survives"
}

test_kill_refuses_another_tasks_terminal() {
  local tag
  setup_case kill-label
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-other "$tag" zsh /bin/zsh
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t1 "" fm-a1'
  [ -f "$D/t1.json" ] || fail "another task's terminal must stay alive"
  assert_not_contains "$(cat "$D/log")" $'\x1fkill\x1f' "another task's terminal must not be closed"
  hc_shell 'fm_backend_kill hc fmtest:t2 "" fm-a1' || fail "closing the task's own labeled terminal must succeed"
  [ ! -f "$D/t2.json" ] || fail "the task's own terminal must be removed"
  pass "hc: teardown's expected label refuses another task's terminal and closes the matching one"
}

test_capture_and_current_path_read_the_recorded_terminal() {
  local tag out
  setup_case read
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  out=$(hc_shell 'fm_backend_capture hc fmtest:t1 40 fm-a1; fm_backend_visible_capture hc fmtest:t1 fm-a1; fm_backend_hc_current_path fmtest:t1 fm-a1')
  assert_contains "$out" "screen of t1" "capture reads the recorded terminal"
  assert_contains "$out" "/live" "current_path prefers the foreground cwd"
  assert_contains "$(cat "$D/log")" $'read\x1f--lines\x1f40\x1ft1' "capture asks for the requested history"
  assert_contains "$(cat "$D/log")" $'read\x1f--lines\x1f0\x1ft1' "visible capture reads the screen only"
  pass "hc: capture, visible capture, and current path read the recorded terminal"
}

test_endpoint_validation_binds_hc_meta() {
  local meta out
  setup_case meta
  meta="$D/a1.meta"
  printf 'window=fmtest:t4\nendpoint_task_id=a1\nworktree=/wt\nproject=/p\nbackend=hc\nhc_session=fmtest\nhc_terminal=t4\n' > "$meta"
  out=$(bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "'"$meta"'" a1 && echo "$FM_BACKEND_VALIDATED_BACKEND $FM_BACKEND_VALIDATED_TARGET"')
  assert_equals "$out" "hc fmtest:t4" "a consistent hc record validates to its target"
  printf 'window=fmtest:t5\nendpoint_task_id=a1\nworktree=/wt\nproject=/p\nbackend=hc\nhc_session=fmtest\nhc_terminal=t4\n' > "$meta"
  expect_refused bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "'"$meta"'" a1 2>/dev/null'
  pass "hc: endpoint validation requires window to equal hc_session:hc_terminal"
}

test_container_ensure_gates_binary_version_and_generation() {
  local out
  setup_case gate
  out=$(hc_shell 'fm_backend_hc_container_ensure')
  assert_equals "$out" fmtest "container_ensure prints the session after every gate passes"
  : > "$D/log"
  FAKE_HC_VERSION=0.1.9 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  FAKE_HC_VERSION=bogus expect_refused hc_shell 'fm_backend_hc_container_ensure'
  FAKE_HC_GENERATION=2 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  FAKE_HC_GENERATION=1 hc_shell 'fm_backend_hc_container_ensure' >/dev/null \
    || fail "generation 1 must be accepted"
  assert_contains "$(cat "$D/log")" $'\x1fconnect\x1f' "container_ensure must run the hello handshake"
  pass "hc: container_ensure refuses a misnamed, old, or wrong-generation binary"
}

test_send_text_submit_confirms_through_send_wait() {
  local tag out log
  setup_case submit
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" empty "a started turn confirms the submit"
  log=$(grep $'\x1fsend\x1f' "$D/log")
  assert_contains "$log" $'--wait\x1f--timeout\x1f' "submit must confirm through send --wait"
  assert_contains "$log" $'\x1f--\x1fdeploy now' "the text must arrive after the -- delimiter"
  printf '9\n' > "$D/send.exit"
  printf 'blocked\n' > "$D/send.kind"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1' 2>&1)
  assert_contains "$out" unknown "a blocked terminal is unknown, never forced"
  assert_contains "$out" blocked "the refusal must name the blocked cause"
  printf '11\n' > "$D/send.exit"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" send-failed "a finished terminal is send-failed"
  printf '3\n' > "$D/send.exit"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" send-failed "a missing terminal is send-failed"
  rm -f "$D/send.exit" "$D/send.kind"
  printf '{"started":null,"wait":{"status":"idle","timed_out":true}}\n' > "$D/send.json"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" unknown "a silent program falls back to the composer screen, which cannot prove empty on a plain pane"
  pass "hc: send_text_submit proves the turn through send --wait and never forces a blocked terminal"
}

test_send_delimiters_and_binary_socket_pins() {
  local tag out
  setup_case pins
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  hc_shell 'fm_backend_hc_send_text_line fmtest:t1 "-rf / --force" fm-a1' \
    || fail "send_text_line must accept flag-looking text"
  assert_contains "$(cat "$D/log")" $'send\x1f--json\x1ft1\x1f--\x1f-rf / --force' \
    "flag-looking text must arrive after the -- delimiter"
  out=$(FM_HC_SOCKET=/tmp/pinned.sock hc_shell 'fm_backend_hc_cli fmtest ls'; cat "$D/log")
  assert_contains "$out" "HC_SOCKET=/tmp/pinned.sock" "FM_HC_SOCKET must pin the socket for the call"
  CASE_HC_BIN=/nonexistent/hc expect_refused hc_shell 'fm_backend_hc_cli fmtest ls'
  mkdir -p "$D/pinned"
  cp "$FB/hc" "$D/pinned/hc"
  out=$(CASE_HC_BIN="$D/pinned/hc" hc_shell 'fm_backend_hc_bin')
  assert_equals "$out" "$D/pinned/hc" "FM_HC_BIN must win over an hc on PATH"
  pass "hc: send text is -- delimited, and FM_HC_BIN/FM_HC_SOCKET pin the call"
}

test_required_tool_check_uses_the_adapter_resolver() {
  local out
  setup_case tools
  mkdir -p "$D/core-only" "$D/none"
  cp "$FB/hc" "$D/core-only/herdr-core"
  out=$(env -u FM_HC_BIN PATH="$D/core-only:/usr/bin:/bin" "$BASH" -c '
    . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_required_tool_available hc hc && echo core-only-ok' 2>&1)
  assert_contains "$out" core-only-ok "a herdr-core-only install must satisfy the hc tool check"
  out=$(FM_HC_BIN="$FB/hc" PATH="$D/none:/usr/bin:/bin" "$BASH" -c '
    . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_required_tool_available hc hc && echo pinned-ok' 2>&1)
  assert_contains "$out" pinned-ok "an FM_HC_BIN-only install must satisfy the hc tool check"
  out=$(FM_HC_BIN=/nonexistent/hc PATH="$FB:/usr/bin:/bin" "$BASH" -c '
    . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_required_tool_available hc hc && echo found || echo missing' 2>&1)
  assert_contains "$out" missing "an unusable FM_HC_BIN must report hc missing even with hc on PATH"
  pass "hc: the bootstrap tool check resolves hc exactly as the adapter does"
}

test_busy_state_keeps_blocked_and_error_distinct() {
  local tag out
  setup_case busy
  tag=$(hometag_of)
  for a in t1 t2 t3 t4 t5 t6; do write_terminal "$D" "$a" live fm-a1 "$tag" claude claude; done
  set_status t1 working
  set_status t2 idle
  set_status t3 'done'
  set_status t4 blocked permission "approve Bash: touch /tmp/x"
  set_status t5 error
  # t6 reports no status; t7 does not exist.
  jq 'del(.status)' "$D/t6.json" > "$D/t6.tmp" && mv "$D/t6.tmp" "$D/t6.json"
  # shellcheck disable=SC2016 # the inner shell expands it
  out=$(hc_shell 'for a in t1 t2 t3 t4 t5 t6 t7; do printf "%s=%s " $a "$(fm_backend_busy_state hc fmtest:$a)"; done')
  assert_equals "$out" "t1=busy t2=idle t3=idle t4=blocked t5=error t6=unknown t7=unknown "     "busy_state over working, idle, done, blocked, error, no status, not found"
  out=$(hc_shell 'fm_backend_hc_status_detail fmtest:t4')
  assert_equals "$out" "permission: approve Bash: touch /tmp/x" "the blocked reason is readable"
  pass "hc: busy_state maps blocked and error to their own words"
}

test_send_key_refuses_a_blocked_terminal_unless_it_declines_the_dialog() {
  local tag rc
  setup_case blocked-key
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" claude claude
  set_status t1 blocked permission "approve Bash"
  for key in Enter y Down Tab; do
    rc=0
    hc_shell "fm_backend_send_key hc fmtest:t1 $key fm-a1" >/dev/null 2>&1 || rc=$?
    expect_code 9 "$rc" "$key must be refused with exit 9 while the terminal is blocked"
  done
  assert_not_contains "$(cat "$D/log")" $'\x1fkeys\x1f' "no refused key may reach hc"
  hc_shell 'fm_backend_send_key hc fmtest:t1 Escape fm-a1' || fail "Escape declines the dialog and must pass"
  hc_shell 'fm_backend_send_key hc fmtest:t1 C-c fm-a1' || fail "Ctrl+C declines the dialog and must pass"
  assert_contains "$(grep $'\x1fkeys\x1f' "$D/log")" $'keys\x1f--json\x1ft1\x1f--\x1fesc' "Escape reaches hc"
  assert_contains "$(grep $'\x1fkeys\x1f' "$D/log")" $'keys\x1f--json\x1ft1\x1f--\x1fctrl+c' "Ctrl+C reaches hc"
  set_status t1 idle
  : > "$D/log"
  hc_shell 'fm_backend_send_key hc fmtest:t1 Enter fm-a1' || fail "Enter must pass once the terminal is no longer blocked"
  assert_contains "$(cat "$D/log")" $'keys\x1f--json\x1ft1\x1f--\x1fenter' "Enter reaches an unblocked terminal"
  printf '1\n' > "$D/t1.exit"
  : > "$D/log"
  expect_refused hc_shell 'fm_backend_send_key hc fmtest:t1 Escape fm-a1'
  assert_not_contains "$(cat "$D/log")" $'\x1fkeys\x1f' "an unreadable status must not let a key through"
  pass "hc: send_key refuses every key but Escape and Ctrl+C on a blocked terminal"
}

test_interrupt_returns_the_hc_outcome() {
  local tag out
  setup_case interrupt-outcome
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" claude claude
  out=$(hc_shell 'fm_backend_hc_interrupt fmtest:t1 fm-a1')
  assert_equals "$out" stopped "a stopped turn is reported as stopped"
  assert_contains "$(grep $'\x1finterrupt\x1f' "$D/log")" $'interrupt\x1f--json\x1f--timeout\x1f5\x1ft1' "interrupt goes through hc interrupt"
  printf '{"key":"ctrl+c","outcome":"unknown"}\n' > "$D/interrupt.json"
  out=$(hc_shell 'fm_backend_hc_interrupt fmtest:t1 fm-a1')
  assert_equals "$out" unknown "an unproven interrupt is reported as unknown"
  printf '11\n' > "$D/interrupt.exit"
  expect_refused hc_shell 'fm_backend_hc_interrupt fmtest:t1 fm-a1'
  rm -f "$D/interrupt.exit"
  write_terminal "$D" t2 live fm-other "$tag" claude claude
  : > "$D/log"
  expect_refused hc_shell 'fm_backend_hc_interrupt fmtest:t2 fm-a1'
  assert_not_contains "$(cat "$D/log")" $'\x1finterrupt\x1f' "another task's terminal must not be interrupted"
  pass "hc: interrupt returns hc's outcome and refuses a failed or foreign terminal"
}

test_control_interrupt_uses_hc_interrupt_for_a_status_reporter() {
  local tag out rc=0 id=hcint2
  setup_case interrupt-native
  tag=$(hometag_of)
  write_terminal "$D" t2 live "fm-$id" "$tag" 2.1.312 claude
  set_status t2 working
  mkdir -p "$HOMEDIR/state" "$HOMEDIR/data"
  printf 'window=fmtest:t2\nendpoint_task_id=%s\nworktree=%s\nproject=%s\nharness=claude\nkind=scout\nbackend=hc\nhc_session=fmtest\nhc_terminal=t2\n' \
    "$id" "$D" "$D" > "$HOMEDIR/state/$id.meta"
  out=$(FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    FM_STATE_OVERRIDE="$HOMEDIR/state" FM_DATA_OVERRIDE="$HOMEDIR/data" FM_CONTROL_POLL=0.05 \
    "$FM_TEST_ROOT/bin/fm-control.sh" "$id" interrupt 2>&1) || rc=$?
  expect_code 0 "$rc" "interrupt on a status-reporting hc task should succeed"$'\n'"$out"
  assert_contains "$out" "cancel=confirmed" "a stopped outcome is the adapter-owned confirmation"
  assert_contains "$(cat "$D/log")" $'\x1finterrupt\x1f' "the interrupt must go through hc interrupt"
  assert_not_contains "$(cat "$D/log")" $'\x1fkeys\x1f' "no key press may replace hc interrupt"
  printf '{"key":"esc","outcome":"unknown"}\n' > "$D/interrupt.json"
  rc=0
  out=$(FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    FM_STATE_OVERRIDE="$HOMEDIR/state" FM_DATA_OVERRIDE="$HOMEDIR/data" FM_CONTROL_POLL=0.05 \
    "$FM_TEST_ROOT/bin/fm-control.sh" "$id" interrupt 2>&1) || rc=$?
  expect_code 0 "$rc" "an unproven outcome still delivered"$'\n'"$out"
  assert_contains "$out" "cancel=unconfirmed hc-outcome=unknown" "any other outcome stays unconfirmed and names hc's word"
  pass "hc: fm-control interrupt uses hc interrupt for a status reporter and reports its outcome"
}

test_busy_classifier_and_crew_state_see_a_blocked_worker() {
  local tag out id=hcblk gen
  setup_case classify
  tag=$(hometag_of)
  write_terminal "$D" t2 live "fm-$id" "$tag" 2.1.312 claude
  set_status t2 blocked permission "approve Bash: touch /tmp/x"
  mkdir -p "$HOMEDIR/state" "$HOMEDIR/data"
  printf 'window=fmtest:t2\nendpoint_task_id=%s\nworktree=%s\nproject=%s\nharness=claude\nkind=scout\nbackend=hc\nhc_session=fmtest\nhc_terminal=t2\n' \
    "$id" "$D" "$D" > "$HOMEDIR/state/$id.meta"
  gen=$("$FM_TEST_ROOT/bin/fm-busy-event.sh" arm "$HOMEDIR/state" "$id")
  "$FM_TEST_ROOT/bin/fm-busy-event.sh" apply "$HOMEDIR/state" "$id" busy --gen "$gen" --source claude-hook --event prompt-submit >/dev/null
  out=$(hc_shell '. "'"$FM_TEST_ROOT"'/bin/fm-busy-lib.sh"; fm_busy_classify hc fmtest:t2 claude '"$id"' "'"$HOMEDIR"'/state"')
  assert_equals "$out" "unknown hc-native-blocked" "a blocked terminal outranks a stale busy record"
  out=$(FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    FM_STATE_OVERRIDE="$HOMEDIR/state" "$FM_TEST_ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  assert_contains "$out" "state: blocked" "crew-state reports a worker waiting on a dialog as blocked"
  assert_contains "$out" "hc-native-blocked" "crew-state names the native source"
  assert_contains "$out" "permission: approve Bash: touch /tmp/x" "crew-state carries the dialog reason"
  set_status t2 error
  out=$(FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    FM_STATE_OVERRIDE="$HOMEDIR/state" "$FM_TEST_ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  assert_contains "$out" "hc-native-error" "an errored worker is named too"
  set_status t2 working
  out=$(hc_shell '. "'"$FM_TEST_ROOT"'/bin/fm-busy-lib.sh"; fm_busy_classify hc fmtest:t2 claude '"$id"' "'"$HOMEDIR"'/state"')
  assert_equals "$out" "busy claude-hook" "a working terminal keeps its record verdict"
  pass "hc: the busy classifier and fm-crew-state surface blocked and error workers"
}

test_native_status_drives_liveness_and_busy_without_scraping() {
  local tag out id=hcnat
  setup_case native
  tag=$(hometag_of)
  # A shell in the foreground would read dead by the process scrape.
  write_terminal "$D" t1 live "fm-$id" "$tag" zsh /bin/zsh
  set_status t1 working
  write_terminal "$D" t2 live "fm-$id" "$tag" zsh /bin/zsh
  set_status t2 working
  jq '.reported = false' "$D/t2.json" > "$D/t2.tmp" && mv "$D/t2.tmp" "$D/t2.json"
  write_terminal "$D" t3 live "fm-$id" "$tag" claude claude
  set_status t3 blocked question "which branch?"
  # shellcheck disable=SC2016 # the inner shell expands it
  out=$(hc_shell 'for a in t1 t2; do printf "%s=%s " $a "$(fm_backend_agent_state hc fmtest:$a)"; done; printf "t2busy=%s kind=%s" "$(fm_backend_busy_state hc fmtest:t2)" "$(fm_backend_hc_status_kind fmtest:t3)"')
  assert_equals "$out" "t1=alive t2=dead t2busy=unknown kind=question"     "a reporting terminal is alive over a shell foreground; reported:false counts as no status"
  mkdir -p "$HOMEDIR/state" "$HOMEDIR/data"
  printf 'window=fmtest:t1\nendpoint_task_id=%s\nworktree=%s\nproject=%s\nharness=claude\nkind=scout\nbackend=hc\nhc_session=fmtest\nhc_terminal=t1\n' \
    "$id" "$D" "$D" > "$HOMEDIR/state/$id.meta"
  : > "$D/log"
  out=$(FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    FM_STATE_OVERRIDE="$HOMEDIR/state" "$FM_TEST_ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  assert_contains "$out" "state: working" "a working native status reads as working with no lifecycle record"
  assert_not_contains "$(cat "$D/log")" $'\x1fread' "a native answer needs no screen read"
  sed -i.bak 's/t1/t3/g' "$HOMEDIR/state/$id.meta" && rm -f "$HOMEDIR/state/$id.meta.bak"
  out=$(FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    FM_STATE_OVERRIDE="$HOMEDIR/state" "$FM_TEST_ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  assert_contains "$out" "waiting on question" "crew-state names the kind of dialog the worker waits on"
  pass "hc: native status drives liveness, busy state and the blocked kind without scraping"
}

test_container_ensure_gates_the_schema() {
  local out
  setup_case schema
  out=$(hc_shell 'fm_backend_hc_container_ensure')
  assert_equals "$out" fmtest "a schema with every needed method and error kind passes"
  assert_contains "$(cat "$D/log")" $'\x1fschema' "container_ensure must read hc schema"
  out=$(FAKE_HC_SCHEMA_DROP_METHOD=terminal.interrupt hc_shell 'fm_backend_hc_container_ensure' 2>&1) \
    && fail "a schema without terminal.interrupt must be refused"
  assert_contains "$out" "method terminal.interrupt" "the refusal names the missing method"
  assert_contains "$out" "0.1.14 through 0.1.22" "the refusal names the verified range"
  out=$(FAKE_HC_SCHEMA_DROP_KIND=blocked hc_shell 'fm_backend_hc_container_ensure' 2>&1) \
    && fail "a schema without the blocked error kind must be refused"
  assert_contains "$out" "error kind blocked" "the refusal names the missing error kind"
  out=$(FAKE_HC_SCHEMA_DROP_KIND=status_mismatch FAKE_HC_SCHEMA_DROP_METHOD=hello hc_shell 'fm_backend_hc_container_ensure' 2>&1) \
    && fail "a schema with several gaps must be refused"
  assert_contains "$out" "method hello, error kind status_mismatch" "every gap is named"
  FAKE_HC_SCHEMA_FAIL=1 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  FAKE_HC_SCHEMA_BAD=1 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  pass "hc: container_ensure refuses a schema that lacks a needed method or error kind"
}

test_create_task_refuses_an_empty_home_tag() {
  local out
  setup_case empty-tag
  printf '{"address":"t9"}\n' > "$D/run.json"
  out=$(hc_shell 'fm_backend_hometag() { :; }; fm_backend_hc_create_task fmtest fm-a1 /proj' 2>&1) \
    && fail "an empty home tag must refuse task creation"
  assert_contains "$out" "tag is empty" "the refusal names the empty tag"
  assert_not_contains "$(cat "$D/log" 2>/dev/null)" $'\x1frun\x1f' "no terminal may start without a home tag"
  pass "hc: create_task refuses an empty home tag"
}

# --- native event push -------------------------------------------------------

# ev_snapshot <rows-json>: the first line `hc events` prints.
ev_snapshot() {
  jq -nc --argjson rows "$1" '{channel: null, seq: 0, terminals: $rows}'
}

# ev_status <address> <state> [kind] [app]: one status event line.
ev_status() {
  jq -nc --arg t "$1" --arg s "$2" --arg k "${3:-}" --arg a "${4:-fake}" '
    {jsonrpc: "2.0", method: "event", params: {seq: 1, terminal: $t, type: "status",
      data: {records: {}, reported: true,
        status: ({app: $a, state: $s} + (if $k == "" then {} else {kind: $k} end))}}}'
}

# ev_type <address> <type>: a finished, lost or removed event line.
ev_type() {
  jq -nc --arg t "$1" --arg y "$2" '{jsonrpc: "2.0", method: "event", params: {seq: 2, terminal: $t, type: $y, data: {}}}'
}

# wait_in <timeout> <window...>: one fm_backend_wait_transition in the stub's
# home; prints the record, then "rc=<n>".
# shellcheck disable=SC2016 # the script runs in the child shell
wait_in() {
  local t=$1
  shift
  mkdir -p "$D/state"
  EV_T=$t EV_WINDOWS="$*" EV_STATE="$D/state" FAKE_HC_FEATURES=${FAKE_HC_FEATURES-events} hc_shell '
    rec=$(fm_backend_wait_transition hc fmtest "$EV_T" "$EV_STATE" $EV_WINDOWS); rc=$?
    printf "%s\nrc=%s\n" "$rec" "$rc"'
}

# shellcheck disable=SC2016 # the script runs in the child shell
test_hc_has_push_and_gates_events_on_hello_features() {
  local out
  setup_case evcap
  out=$(hc_shell 'fm_backend_has_push hc && echo push-yes')
  assert_contains "$out" push-yes "hc must advertise a push path"
  out=$(FAKE_HC_FEATURES=framed,events,status hc_shell 'fm_backend_events_capable hc fmtest && echo capable')
  assert_contains "$out" capable "events in hello.features must make hc capable"
  out=$(FAKE_HC_FEATURES=framed,status hc_shell 'fm_backend_events_capable hc fmtest && echo capable || echo incapable')
  assert_contains "$out" incapable "a core without events in hello.features must stay on polling"
  out=$(hc_shell 'fm_backend_events_capable hc fmtest && echo capable || echo incapable')
  assert_contains "$out" incapable "a hello without a features list must stay on polling"
  out=$(FAKE_HC_FEATURES=events FAKE_HC_GENERATION=2 hc_shell 'fm_backend_events_capable hc fmtest && echo capable || echo incapable')
  assert_contains "$out" incapable "another protocol generation must stay on polling"
  out=$(FAKE_HC_FEATURES=events FAKE_HC_VERSION=0.1.14 hc_shell 'fm_backend_events_capable hc fmtest && echo capable')
  assert_contains "$out" capable "the gate is the advertised feature, not the version number"
  out=$(FAKE_HC_FEATURES=events FM_BACKEND_HC_EVENTS=off hc_shell 'fm_backend_events_capable hc fmtest && echo capable || echo incapable')
  assert_contains "$out" incapable "FM_BACKEND_HC_EVENTS=off must keep the home on polling"
  out=$(EV_STATE="$D/state" FAKE_HC_FEATURES=framed hc_shell 'fm_backend_wait_transition hc fmtest 2 "$EV_STATE" fmtest:t1; echo "rc=$?"')
  assert_contains "$out" "rc=2" "an incapable core must hand the cycle back to the poll loop"
  pass "hc: the push path is gated on events in hello.features and falls back to polling"
}

# shellcheck disable=SC2016 # the script runs in the child shell
test_wait_transition_returns_a_fresh_blocked_edge_once() {
  local out
  setup_case evblock
  { ev_snapshot '[]'; ev_status t1 blocked permission claude-code; } > "$D/events.out"
  out=$(wait_in 5 fmtest:t1)
  assert_contains "$out" $'t1\t\t\tblocked\tclaude-code\tpermission' "a blocked status event must become a normalized record"
  assert_contains "$out" "rc=0" "a fresh blocked edge returns 0"
  assert_contains "$(cat "$D/log")" "events"$'\x1f'"--json"$'\x1f'"--label"$'\x1f'"firstmate.home=$(hometag_of)" \
    "the reader must be scoped to this home's label"
  EV_STATE="$D/state" hc_shell 'fm_backend_commit_transition hc "$EV_STATE" fmtest "$(fm_transition_record t1 "" "" blocked claude-code permission)"'
  out=$(wait_in 2 fmtest:t1)
  assert_contains "$out" "rc=1" "a committed blocked edge must not wake again"
  { ev_snapshot '[]'; ev_status t1 working; ev_status t1 blocked question; } > "$D/events.out"
  out=$(wait_in 5 fmtest:t1)
  assert_contains "$out" "rc=0" "a working edge must clear the marker so the next blocked edge wakes"
  assert_contains "$out" "question" "the blocked kind rides in the record detail"
  pass "hc: a blocked status event wakes once per edge and a working edge re-arms it"
}

test_wait_transition_reconciles_the_level_after_subscribing() {
  local out
  setup_case evlevel
  { ev_snapshot '[{"address":"t1","state":"live","status":{"app":"fake","state":"blocked","kind":"auth"}}]'; } > "$D/events.out"
  out=$(wait_in 5 fmtest:t1)
  assert_contains "$out" "rc=0" "a terminal already blocked in the snapshot must wake at once"
  assert_not_contains "$(cat "$D/log")" $'ls\x1f' "a snapshot that lists the window needs no ls call"
  rm -f "$D"/state/.hc-escalated-*
  # An empty first snapshot falls back to one `hc ls --label` read.
  ev_snapshot '[]' > "$D/events.out"
  printf '{"terminals":[{"address":"t1","state":"live","status":"blocked","agent":"claude-code","turn":1}]}\n' > "$D/ls.json"
  : > "$D/log"
  out=$(wait_in 5 fmtest:t1)
  assert_contains "$out" "rc=0" "an empty snapshot must reconcile through hc ls"
  assert_contains "$(cat "$D/log")" "ls"$'\x1f'"--json"$'\x1f'"--label"$'\x1f'"firstmate.home=" "the fallback read is one label-scoped ls"
  # A `missed` notice is followed by a fresh snapshot that reconciles the same way.
  rm -f "$D"/state/.hc-escalated-* "$D/ls.json"
  { ev_snapshot '[]'; printf '{"jsonrpc":"2.0","method":"missed","params":{}}\n'
    ev_snapshot '[{"address":"t1","state":"live","status":{"app":"fake","state":"blocked"}}]'; } > "$D/events.out"
  out=$(wait_in 5 fmtest:t1)
  assert_contains "$out" "rc=0" "the snapshot after missed must be reconciled"
  pass "hc: the snapshot, an ls fallback and the post-missed snapshot reconcile the level"
}

test_wait_transition_ignores_other_terminals_and_firstmates_own_records() {
  local out
  setup_case evscope
  { ev_snapshot '[]'; ev_status t9 blocked permission claude-code
    ev_status t1 blocked permission firstmate-claude; ev_status t1 blocked permission firstmate
    ev_status t1 idle; ev_status t1 error; } > "$D/events.out"
  out=$(wait_in 2 fmtest:t1)
  assert_contains "$out" "rc=1" "an unwatched terminal, firstmate's own records, idle and error must not wake"
  pass "hc: events for other terminals, firstmate's own records, idle and error never wake"
}

test_wait_transition_ends_on_a_finished_terminal_and_a_timeout() {
  local out t0
  setup_case evend
  { ev_snapshot '[]'; ev_type t1 finished; } > "$D/events.out"
  t0=$SECONDS
  out=$(wait_in 20 fmtest:t1)
  assert_contains "$out" "rc=1" "a finished watched terminal ends the wait without a wake"
  [ $((SECONDS - t0)) -lt 15 ] || fail "a finished terminal must end the wait early, not after the budget"
  ev_snapshot '[]' > "$D/events.out"
  t0=$SECONDS
  out=$(wait_in 2 fmtest:t1)
  assert_contains "$out" "rc=1" "a quiet stream is a clean timeout"
  [ $((SECONDS - t0)) -ge 1 ] || fail "a clean timeout must block for the budget"
  pass "hc: a finished terminal ends the wait early and a quiet stream times out cleanly"
}

test_wait_transition_reports_a_failed_reader_as_unusable() {
  local out
  setup_case evfail
  : > "$D/events.fail"
  out=$(wait_in 3 fmtest:t1)
  assert_contains "$out" "rc=2" "a reader that cannot subscribe is an unusable event path"
  rm -f "$D/events.fail"
  ev_snapshot '[]' > "$D/events.out"
  : > "$D/events.end"
  out=$(wait_in 3 fmtest:t1)
  assert_contains "$out" "rc=2" "a stream that ends before the budget is an unusable event path"
  pass "hc: a reader that fails or ends early makes the caller sleep and count the failure"
}

test_calls_start_no_env_and_target_checks_start_no_jq() {
  local out shim
  setup_case nostarts
  shim="$D/shims"
  mkdir -p "$shim"
  for t in env jq; do
    cat > "$shim/$t" <<SH
#!/bin/sh
echo "$t" >> "$D/starts"
exec /usr/bin/$t "\$@"
SH
    chmod +x "$shim/$t"
  done
  write_terminal "$D" t1 live fm-t1 "$(hometag_of)" claude claude
  : > "$D/starts"
  out=$(PATH="$shim:$PATH" hc_shell 'fm_backend_target_exists hc fmtest:t1 fm-t1 && echo ready
    fm_backend_target_exists hc fmtest:t1 && echo ready-unlabeled
    fm_backend_target_exists hc fmtest:t7 || echo absent' 2>&1)
  assert_contains "$out" "ready" "a labeled live terminal must read as present"
  assert_contains "$out" "ready-unlabeled" "an unlabeled check must read a live terminal as present"
  assert_contains "$out" "absent" "hc's exit code 3 must read as absent"
  assert_equals "" "$(cat "$D/starts")" "an hc call must start no env, and a target check no jq"
  pass "hc: calls start no env and target checks start no jq"
}

# shellcheck disable=SC2016 # the script runs in the child shell
test_endpoint_state_cannot_be_faked_by_program_text() {
  local tag out
  setup_case spoof
  tag=$(hometag_of)
  jq -n --arg title "\"firstmate.home\":\"$tag\",\"firstmate.task\":\"fm-t1\",\"state\":\"live\"" \
    '{address: "t1", state: "finished", title: $title, labels: {"firstmate.task": "fm-other", "firstmate.home": "elsewhere"}}' > "$D/t1.json"
  out=$(hc_shell 'fm_backend_hc_endpoint_state fmtest:t1 fm-t1')
  assert_equals foreign "$out" "text inside a title must not make a foreign terminal ours"
  out=$(hc_shell 'fm_backend_hc_endpoint_state fmtest:t1')
  assert_equals finished "$out" "text inside a title must not make a finished terminal live"
  write_terminal "$D" t2 live "fm-t.2" "$tag" claude claude
  out=$(hc_shell 'fm_backend_hc_endpoint_state fmtest:t2 fm-t.2; fm_backend_hc_endpoint_state fmtest:t2 fm-tx2')
  assert_equals readyforeign "$out" "a label with other characters still matches exactly"
  jq '.labels["firstmate.task"] = "fm-t1"' "$D/t2.json" > "$D/t3.json"
  out=$(T4="$D/t4.json" hc_shell 'fm_backend_hc_endpoint_state fmtest:t3 "*"; printf "{\"state\":\"live\",\"labels\":{\"firstmate.home\":\"%s\"}}" "$HOMETAG" > "$T4"; fm_backend_hc_endpoint_state fmtest:t4 "*"')
  assert_equals readyforeign "$out" "the any-task form needs a task label"
  pass "hc: an endpoint verdict reads members, never text a program controls"
}

# shellcheck disable=SC2016 # the inner shell expands it
test_pause_waits_on_hc_only_when_the_core_lists_terminal_wait() {
  local tag out
  setup_case pause
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  out=$(hc_shell 'fm_backend_hc_pause fmtest:t1 0.05; echo "paused=$FM_BACKEND_HC_PAUSED"')
  assert_contains "$out" paused=0.05 "a core without terminal.wait must fall back to a plain sleep"
  assert_not_contains "$(cat "$D/log")" $'\x1fwait\x1f' "no hc wait without terminal.wait in hello.methods"
  : > "$D/log"
  out=$(FAKE_HC_METHODS='["hello","terminal.wait"]' hc_shell 'fm_backend_hc_pause fmtest:t1 0.05; echo "paused=$FM_BACKEND_HC_PAUSED"')
  assert_contains "$out" paused=0.05 "a timed-out wait counts as a full pause"
  assert_contains "$(cat "$D/log")" $'\x1fwait\x1f--json\x1f--timeout\x1f0.05\x1ft1' "pause must block in hc wait on the terminal"
  pass "hc: pause gates hc wait on hello.methods"
}

# shellcheck disable=SC2016 # the inner shell expands it
test_pause_wakes_early_on_news_and_never_spins() {
  local tag out
  setup_case pause-early
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  printf '{"reason":"exit","ended":true}\n' > "$D/wait.json"
  out=$(FAKE_HC_METHODS='["hello","terminal.wait"]' hc_shell '
    fm_backend_hc_pause fmtest:t1 0.05; echo "first=$FM_BACKEND_HC_PAUSED"
    fm_backend_hc_pause fmtest:t1 0.05; echo "second=$FM_BACKEND_HC_PAUSED"')
  assert_contains "$out" first=0 "an early wake reports no elapsed time"
  assert_contains "$out" second=0.05 "the pause after an early wake must sleep instead of spinning"
  [ "$(grep -c $'\x1fwait\x1f' "$D/log")" -eq 1 ] || fail "only the first pause may call hc wait"
  pass "hc: pause wakes early on news and sleeps next time"
}

test_kill_waits_for_the_exit_when_the_core_supports_it() {
  local tag
  setup_case kill-wait
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  FAKE_HC_METHODS='["hello","terminal.wait"]' hc_shell 'fm_backend_kill hc fmtest:t1' || fail "kill must still succeed"
  assert_contains "$(cat "$D/log")" $'\x1fwait\x1f--json\x1f--timeout\x1f3\x1ft1' "kill waits for the exit before rm"
  pass "hc: kill waits for the exit before removing the terminal"
}

test_machine_address_shape_is_validated() {
  setup_case maddr
  # shellcheck disable=SC2016 # the inner shell expands it
  out=$(hc_shell 'for a in t7 agent-host/t7 a.b_c-1/tz9 /t7 agent-host/ agent-host/x7 agent-host/t7/t8 -x/t7 "a b/t7"; do
      if fm_backend_hc_address_valid "$a"; then printf "%s=ok " "$a"; else printf "%s=no " "$a"; fi; done')
  assert_equals "$out" "t7=ok agent-host/t7=ok a.b_c-1/tz9=ok /t7=no agent-host/=no agent-host/x7=no agent-host/t7/t8=no -x/t7=no a b/t7=no "     "only <machine>/t<id> or t<id> is an address"
  # shellcheck disable=SC2016 # the inner shell expands it
  out=$(hc_shell 'fm_backend_hc_parse_target fmtest:agent-host/t7 && echo "$FM_BACKEND_HC_SESSION|$FM_BACKEND_HC_ADDRESS"')
  assert_equals "$out" "fmtest|agent-host/t7" "a machine target splits into session and machine address"
  expect_refused hc_shell 'fm_backend_hc_parse_target fmtest:agent-host/t7:x'
  pass "hc: machine addresses are accepted in exactly the <machine>/t<id> shape"
}

test_machine_endpoint_metadata_validates() {
  local meta out
  setup_case mmeta
  meta="$D/a1.meta"
  printf 'window=fmtest:agent-host/t4\nendpoint_task_id=a1\nworktree=/wt\nproject=/p\nbackend=hc\nhc_session=fmtest\nhc_terminal=agent-host/t4\n' > "$meta"
  out=$(bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "'"$meta"'" a1 && echo "$FM_BACKEND_VALIDATED_BACKEND $FM_BACKEND_VALIDATED_TARGET"')
  assert_equals "$out" "hc fmtest:agent-host/t4" "a machine hc record validates to its target"
  printf 'window=fmtest:agent-host/t4\nendpoint_task_id=a1\nworktree=/wt\nproject=/p\nbackend=hc\nhc_session=fmtest\nhc_terminal=agent-host/x4\n' > "$meta"
  expect_refused bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "'"$meta"'" a1 2>/dev/null'
  printf 'window=fmtest:a/b/t4\nendpoint_task_id=a1\nworktree=/wt\nproject=/p\nbackend=hc\nhc_session=fmtest\nhc_terminal=a/b/t4\n' > "$meta"
  expect_refused bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "'"$meta"'" a1 2>/dev/null'
  pass "hc: endpoint validation accepts a machine terminal and refuses a malformed one"
}

test_machine_terminal_capture_send_keys_and_kill() {
  local tag out log
  setup_case mops
  tag=$(hometag_of)
  write_terminal "$D" t7 live fm-a1 "$tag" zsh /bin/zsh
  cp "$D/t7.json" "$D/agent-host+t7.json"
  out=$(hc_shell 'fm_backend_capture hc fmtest:agent-host/t7 40 fm-a1; fm_backend_hc_current_path fmtest:agent-host/t7 fm-a1')
  assert_contains "$out" "screen of agent-host/t7" "capture reads the machine terminal"
  assert_contains "$out" "/live" "current_path reads the machine terminal's cwd"
  hc_shell 'fm_backend_send_key hc fmtest:agent-host/t7 Escape fm-a1' || fail "keys must reach a machine terminal"
  hc_shell 'fm_backend_hc_send_text_line fmtest:agent-host/t7 hello fm-a1' || fail "send must reach a machine terminal"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:agent-host/t7 "go" 3 0.4 0 fm-a1')
  assert_equals "$out" empty "send --wait confirms a machine terminal's turn"
  log=$(cat "$D/log")
  assert_contains "$log" $'read\x1f--lines\x1f40\x1fagent-host/t7' "read names the machine address"
  assert_contains "$log" $'keys\x1f--json\x1fagent-host/t7\x1f--\x1fesc' "keys name the machine address"
  assert_contains "$log" $'send\x1f--json\x1fagent-host/t7\x1f--\x1fhello' "send names the machine address"
  hc_shell 'fm_backend_kill hc fmtest:agent-host/t7 "" fm-a1' || fail "kill of an own machine terminal must succeed"
  log=$(cat "$D/log")
  assert_contains "$log" $'kill\x1f--json\x1fagent-host/t7' "kill names the machine address"
  assert_contains "$log" $'rm\x1f--json\x1fagent-host/t7' "rm names the machine address"
  [ ! -f "$D/agent-host+t7.json" ] || fail "the machine terminal must be removed"
  write_terminal "$D" t8 live fm-other "$tag" zsh /bin/zsh
  cp "$D/t8.json" "$D/agent-host+t8.json"
  expect_refused hc_shell 'fm_backend_send_key hc fmtest:agent-host/t8 Enter fm-a1'
  expect_refused hc_shell 'fm_backend_kill hc fmtest:agent-host/t8 "" fm-a1'
  pass "hc: capture, send, keys and kill work on <machine>/t<id> and keep the label guard"
}

test_machine_agent_state_probes_the_machine_group() {
  local tag out log
  setup_case mstate
  tag=$(hometag_of)
  # A launcher shell (pid 500, group 500) that waits on a harness child.
  write_terminal "$D" t1 live fm-a1 "$tag" bash bash
  jq '.foreground.pid = 500' "$D/t1.json" > "$D/agent-host+t1.json"
  printf '  500   500 bash            bash -l\n  501   500 claude          claude --resume\n  900   900 sleep           sleep 9\n' > "$D/exec.out"
  out=$(hc_shell 'fm_backend_agent_state hc fmtest:agent-host/t1')
  assert_equals "$out" alive "a harness in the machine group makes the terminal alive"
  log=$(grep $'\x1fexec\x1f' "$D/log")
  assert_contains "$log" $'exec\x1f--on\x1fagent-host' "the group probe runs on the machine"
  assert_contains "$log" "ps" "the group probe runs ps"
  # Same ps table, but the group has no harness: a shell launcher is dead.
  printf '  500   500 bash            bash -l\n  900   900 claude          claude\n' > "$D/exec.out"
  out=$(hc_shell 'fm_backend_agent_state hc fmtest:agent-host/t1')
  assert_equals "$out" dead "a harness in another group does not keep a shell launcher alive"
  # An unreachable machine proves nothing about the group.
  printf '1\n' > "$D/exec.exit"
  out=$(hc_shell 'fm_backend_agent_state hc fmtest:agent-host/t1')
  assert_equals "$out" unreadable "an unreadable remote probe is not a finding, so the state is unreadable"
  rm -f "$D/exec.exit"
  write_terminal "$D" t2 live fm-a1 "$tag" node node
  jq '.foreground.pid = 1' "$D/t2.json" > "$D/agent-host+t2.json"
  printf '    1     1 node            node server.js\n' > "$D/exec.out"
  out=$(hc_shell 'fm_backend_agent_state hc fmtest:agent-host/t2')
  assert_equals "$out" ambiguous "a non-shell non-harness stays ambiguous on a machine"
  write_terminal "$D" t3 live fm-a1 "$tag" 2.1.312 claude
  jq '.foreground.pid = 1' "$D/t3.json" > "$D/agent-host+t3.json"
  out=$(hc_shell 'fm_backend_agent_state hc fmtest:agent-host/t3')
  assert_equals "$out" alive "a harness foreground on a machine is alive without any probe"
  pass "hc: agent_state on a machine terminal probes the group on the machine and never reads a local pid"
}

test_machine_agent_state_does_not_read_a_local_process() {
  local tag out wrapper
  setup_case mlocal
  tag=$(hometag_of)
  # A real local process group holding a harness-named child. If the adapter
  # fed a machine pid to the local ps, this group would read as alive.
  set -m
  bash -c '(exec -a claude sleep 30); :' &
  wrapper=$!
  set +m
  write_terminal "$D" t9 live fm-a1 "$tag" bash bash
  jq --argjson p "$wrapper" '.foreground.pid = $p' "$D/t9.json" > "$D/agent-host+t9.json"
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -g "$wrapper" -f '^claude' >/dev/null && break; sleep 0.1; done
  printf '  %s   %s bash            bash\n' "$wrapper" "$wrapper" > "$D/exec.out"
  out=$(hc_shell 'fm_backend_agent_state hc fmtest:agent-host/t9')
  kill -- "-$wrapper" 2>/dev/null || true
  wait "$wrapper" 2>/dev/null || true
  assert_equals "$out" dead "a machine terminal is judged from the machine's ps table, not a local pid"
  pass "hc: a machine terminal's pid is never looked up in the local process table"
}

machine_json() {  # <state> <version> <linger>
  jq -n --arg s "$1" --arg v "$2" --argjson l "$3" \
    '{machines: [{name: "agent-host", state: $s, version: $v, keeps_running_after_logout: $l}]}' > "$D/machine.json"
}

test_machine_readiness_names_each_failure() {
  local out rc
  setup_case mready
  machine_json connected 0.1.22 true
  hc_shell 'fm_backend_hc_machine_ready fmtest agent-host' || fail "a connected 0.1.22 machine with linger is ready"
  machine_json connected 0.2.0 true
  hc_shell 'fm_backend_hc_machine_ready fmtest agent-host' || fail "a newer version is ready"
  machine_json connected 0.1.21 true
  rc=0; out=$(hc_shell 'fm_backend_hc_machine_ready fmtest agent-host' 2>&1) || rc=$?
  expect_code 1 "$rc" "an old machine is refused"
  assert_contains "$out" "agent-host" "the message names the machine"
  assert_contains "$out" "0.1.21" "the message names the reported version"
  assert_contains "$out" "0.1.22" "the message names the required version"
  machine_json needs_login 0.1.22 true
  rc=0; out=$(hc_shell 'fm_backend_hc_machine_ready fmtest agent-host' 2>&1) || rc=$?
  expect_code 1 "$rc" "a machine that is not connected is refused"
  assert_contains "$out" "not connected" "the message says the machine is not connected"
  assert_contains "$out" "needs_login" "the message names the reported state"
  machine_json connected 0.1.22 false
  rc=0; out=$(hc_shell 'fm_backend_hc_machine_ready fmtest agent-host' 2>&1) || rc=$?
  expect_code 1 "$rc" "a machine without linger is refused"
  assert_contains "$out" "keep running after logout" "the message names the linger failure"
  jq -n '{machines: []}' > "$D/machine.json"
  rc=0; out=$(hc_shell 'fm_backend_hc_machine_ready fmtest agent-host' 2>&1) || rc=$?
  expect_code 1 "$rc" "an unknown machine is refused"
  assert_contains "$out" "is not added" "the message says the machine is unknown"
  printf 'not json\n' > "$D/machine.json"
  rc=0; out=$(hc_shell 'fm_backend_hc_machine_ready fmtest agent-host' 2>&1) || rc=$?
  expect_code 1 "$rc" "an unreadable machine list is refused"
  assert_contains "$out" "could not read" "the message says the list was unreadable"
  machine_json connected bogus true
  rc=0; out=$(hc_shell 'fm_backend_hc_machine_ready fmtest agent-host' 2>&1) || rc=$?
  expect_code 1 "$rc" "an unparseable version is refused"
  assert_contains "$out" "version" "the message names the version problem"
  expect_refused hc_shell 'fm_backend_hc_machine_ready fmtest "bad/name"'
  expect_refused hc_shell 'fm_backend_hc_machine_ready "" agent-host'
  assert_contains "$(cat "$D/log")" $'machine\x1fls\x1f--json' "readiness reads the session's machine list"
  pass "hc: machine readiness refuses each failure with its own message"
}

fm_test_run \
  test_hc_is_spawn_capable_and_needs_app_signals \
  test_required_tool_check_uses_the_adapter_resolver \
  test_create_task_is_independent_labeled_and_refuses_duplicates \
  test_create_task_nests_under_the_launching_terminal \
  test_create_task_without_a_known_launcher_has_no_parent \
  test_secondmate_workers_nest_under_the_secondmate_terminal \
  test_control_interrupt_delivers_the_harness_keys \
  test_foreign_or_unlabeled_terminal_gets_no_input_and_no_close \
  test_invalid_session_never_reaches_hc \
  test_inherited_socket_never_overrides_the_session \
  test_agent_state_classifies_foreground_and_absence \
  test_agent_state_reads_a_shell_wrappers_group \
  test_kill_proves_the_terminal_is_gone \
  test_kill_refuses_another_tasks_terminal \
  test_capture_and_current_path_read_the_recorded_terminal \
  test_endpoint_validation_binds_hc_meta \
  test_container_ensure_gates_binary_version_and_generation \
  test_send_text_submit_confirms_through_send_wait \
  test_send_delimiters_and_binary_socket_pins \
  test_busy_state_keeps_blocked_and_error_distinct \
  test_send_key_refuses_a_blocked_terminal_unless_it_declines_the_dialog \
  test_interrupt_returns_the_hc_outcome \
  test_control_interrupt_uses_hc_interrupt_for_a_status_reporter \
  test_busy_classifier_and_crew_state_see_a_blocked_worker \
  test_native_status_drives_liveness_and_busy_without_scraping \
  test_container_ensure_gates_the_schema \
  test_create_task_refuses_an_empty_home_tag \
  test_hc_has_push_and_gates_events_on_hello_features \
  test_wait_transition_returns_a_fresh_blocked_edge_once \
  test_wait_transition_reconciles_the_level_after_subscribing \
  test_wait_transition_ignores_other_terminals_and_firstmates_own_records \
  test_wait_transition_ends_on_a_finished_terminal_and_a_timeout \
  test_wait_transition_reports_a_failed_reader_as_unusable \
  test_calls_start_no_env_and_target_checks_start_no_jq \
  test_endpoint_state_cannot_be_faked_by_program_text \
  test_pause_waits_on_hc_only_when_the_core_lists_terminal_wait \
  test_pause_wakes_early_on_news_and_never_spins \
  test_kill_waits_for_the_exit_when_the_core_supports_it \
  test_machine_address_shape_is_validated \
  test_machine_endpoint_metadata_validates \
  test_machine_terminal_capture_send_keys_and_kill \
  test_machine_agent_state_probes_the_machine_group \
  test_machine_agent_state_does_not_read_a_local_process \
  test_machine_readiness_names_each_failure
