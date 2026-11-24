#!/usr/bin/env bash
# fm-spawn.sh --machine <name>: the Mac side of an hc remote worker host.
# A fake `hc` runs `hc exec --on` and `hc file write --on` on this machine
# against a temporary host home, so the real bin/fm-worker-host.sh answers the
# doctor, sync-code, ensure-project and wait verbs. The host's own spawn and
# teardown are stubs, and the stub worker appends status lines and
# acknowledges inbox records. No real machine, VM or network is involved.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

unset TASKS_AXI_BACKEND || :

TMP_ROOT=$(fm_test_tmproot fm-spawn-machine)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

ORIGIN=https://github.com/OnePayPal/bqproxyserv.git

make_fake_hc() {  # <fakebin>
  cat > "$1/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
{
  printf 'HC_SESSION=%s' "${HC_SESSION:-}"
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$D/log"
case "${1:-}" in
  --version) printf 'hc 0.1.22\n' ;;
  server) printf '{"live":0}\n' ;;
  machine) cat "$D/machine.json" ;;
  get)
    printf '{"address":"t7","state":"live","labels":{"firstmate.home":"hosttag"}}\n'
    ;;
  file)
    if [ "${2:-}" = write ]; then
      path=${!#}
      [ ! -f "$D/write.exit" ] || { cat >/dev/null; exit "$(cat "$D/write.exit")"; }
      mkdir -p "$(dirname "$path")"
      cat > "$path"
    fi
    printf '{}\n'
    ;;
  exec)
    shift
    cwd=. stdin=0
    envs=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --on|--timeout) shift 2 ;;
        --cwd) cwd=$2; shift 2 ;;
        --env) envs+=("$2"); shift 2 ;;
        -i) stdin=1; shift ;;
        --) shift; break ;;
        *) shift ;;
      esac
    done
    cd "$cwd" || exit 1
    # The host clones from a local bare repo: no network.
    if [ -f "$D/origin.local" ]; then
      envs+=("GIT_CONFIG_COUNT=1" "GIT_CONFIG_KEY_0=url.$(cat "$D/origin.local").insteadOf" "GIT_CONFIG_VALUE_0=$FAKE_HC_ORIGIN")
    fi
    if [ "$stdin" = 1 ]; then
      exec env ${envs[@]+"${envs[@]}"} "$@"
    fi
    exec env ${envs[@]+"${envs[@]}"} "$@" </dev/null
    ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$1/hc"
}

make_host() {  # <host-dir> <maccode>
  local host=$1 code=$2
  mkdir -p "$host/bin" "$host/state" "$host/data" "$host/config" "$host/projects"
  printf 'machine=agent-host\nparent_tag=abc\n' > "$host/.fm-worker-host"
  ln -s "$ROOT"/bin/*.sh "$ROOT/bin/backends" "$host/bin/"
  rm -f "$host/bin/fm-spawn.sh" "$host/bin/fm-teardown.sh"
  cat > "$host/bin/stub-worker.sh" <<'SH'
#!/usr/bin/env bash
set -eu
verb=$1 id=$2
status="$FM_HOME/state/$id.status"
case "$verb" in
  start) printf 'working [at=1]: stub worker up\n' >> "$status" ;;
  ack)
    inbox="$FM_HOME/state/$id.inbox"
    mkdir -p "$inbox/handled"
    for f in "$inbox"/*.msg; do
      [ -e "$f" ] || continue
      mv "$f" "$inbox/handled/"
    done
    printf 'working [at=2]: stub acknowledged inbox\n' >> "$status"
    ;;
esac
SH
  cat > "$host/bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
set -eu
[ -f "$FM_HOME/.fm-worker-host" ] || { echo "no worker-host marker" >&2; exit 1; }
printf '%s\n' "$*" >> "$FM_HOME/spawn.args"
printf 'HC_SESSION=%s FM_HC_SPACE=%s\n' "${HC_SESSION:-}" "${FM_HC_SPACE:-}" >> "$FM_HOME/spawn.env"
[ -z "${STUB_SPAWN_FAIL:-}" ] || { echo "stub spawn failed" >&2; exit 1; }
id=$1
[ -s "$FM_HOME/data/$id/brief.md" ] || { echo "no brief on the host" >&2; exit 1; }
mkdir -p "$FM_HOME/state" "$FM_HOME/wt/$id"
printf 'hc_terminal=t7\nworktree=%s\nbranch=fm/%s\nkind=stub\n' "$FM_HOME/wt/$id" "$id" > "$FM_HOME/state/$id.meta"
"$FM_HOME/bin/stub-worker.sh" start "$id"
echo "spawned $id"
SH
  cat > "$host/bin/fm-teardown.sh" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$FM_HOME/teardown.args"
force=0
for a in "$@"; do [ "$a" = --force ] && force=1; done
if [ -n "${STUB_TEARDOWN_REFUSE:-}" ] && [ "$force" = 0 ]; then
  echo "REFUSED: stub teardown wants --force" >&2
  exit 1
fi
rm -f "$FM_HOME/state/$1.meta"
rm -rf "$FM_HOME/wt/$1"
SH
  chmod +x "$host/bin/stub-worker.sh" "$host/bin/fm-spawn.sh" "$host/bin/fm-teardown.sh"
  git clone -q "$code" "$host/code"
}

# world <name>: a Mac home, an allowed project clone, a code fixture and a
# loopback host. Sets W_DIR W_HOME W_HOST W_FB W_PROJ W_CODE.
world() {
  local name=$1
  W_DIR="$TMP_ROOT/$name"
  W_HOME="$W_DIR/mac"
  W_HOST="$W_DIR/host"
  W_PROJ="$W_HOME/projects/bqproxyserv"
  W_CODE="$W_DIR/maccode"
  W_FB=$(fm_test_make_spawn_fakebin "$W_DIR/fake" claude)
  fm_test_spawn_home "$W_HOME" claude
  fm_git_init_commit "$W_PROJ"
  git -C "$W_PROJ" remote add origin "$ORIGIN"
  git clone -q --bare "$W_PROJ" "$W_DIR/origin.git"
  fm_git_init_commit "$W_CODE"
  make_fake_hc "$W_FB"
  printf '#!/bin/sh\nexit 1\n' > "$W_FB/gh"
  chmod +x "$W_FB/gh"
  make_host "$W_HOST" "$W_CODE"
  mkdir -p "$W_DIR/hc" "$W_HOME/user-home/.claude"
  : > "$W_DIR/hc/log"
  printf '%s\n' "$W_DIR/origin.git" > "$W_DIR/hc/origin.local"
  printf '{"machines":[{"name":"agent-host","state":"connected","version":"0.1.22","keeps_running_after_logout":true}]}\n' \
    > "$W_DIR/hc/machine.json"
  printf '{"apiKeyHelper":"/bin/true"}\n' > "$W_HOME/user-home/.claude/settings.json"
  printf 'machine=agent-host projects=bqproxyserv,cloudprovisionservice host_home=%s host_session=fm-worker\n' \
    "$W_HOST" > "$W_HOME/config/hc-machines"
}

brief() {  # <id>
  mkdir -p "$W_HOME/data/$1"
  cat > "$W_HOME/data/$1/brief.md" <<EOF
# Task
## Captain's intent
Machine task $1.

## Firstmate spec
Append status to $W_HOME/state/$1.status when done.
Delivery contract: mode=${2:-direct-PR}
EOF
}

run_spawn() {  # <extra env words...> -- <spawn args...>
  FAKE_HC_DIR="$W_DIR/hc" FAKE_HC_ORIGIN="$ORIGIN" FM_HC_BIN="$W_FB/hc" HC_SESSION=fmtest \
    FM_HCM_CODE_ROOT="$W_CODE" FM_WORKER_HOST_CODE_ROOT="$W_HOST/code" \
    fm_test_run_spawn "$W_HOME" "$W_DIR/pane" "$W_FB" "$@"
}

run_scout() {  # <id>
  run_spawn "$1" "$W_PROJ" --scout --harness claude --machine agent-host
}

host_execs() { grep $'\x1fexec\x1f' "$W_DIR/hc/log" || true; }
host_writes() { grep $'\x1ffile\x1fwrite\x1f' "$W_DIR/hc/log" || true; }

assert_no_host_work() {  # <message>
  [ -z "$(host_execs)" ] || fail "$1: the host was asked to run something"$'\n'"$(host_execs)"
  [ -z "$(host_writes)" ] || fail "$1: the host was asked to write a file"
  [ ! -e "$W_HOST/spawn.args" ] || fail "$1: the host spawned"
}

# One scout spawn carries most assertions: each full spawn costs about forty
# seconds on a laptop with endpoint protection, so the checks share it.
test_scout_spawn_end_to_end() {
  local out rc=0 args env pushed meta json
  local l_ready l_doc l_sync l_proj l_brief l_spawn
  world scout
  brief mt1
  if command -v tasks-axi >/dev/null 2>&1; then backlog_home mt1; fi
  out=$(run_scout mt1) || rc=$?
  expect_code 0 "$rc" "a scout machine spawn must succeed"$'\n'"$out"
  assert_contains "$out" "spawned mt1" "the spawn reports success"

  l_ready=$(grep -n $'\x1fmachine\x1fls' "$W_DIR/hc/log" | head -1 | cut -d: -f1)
  l_doc=$(grep -n $'\x1fdoctor' "$W_DIR/hc/log" | head -1 | cut -d: -f1)
  l_sync=$(grep -n $'\x1fsync-code\x1f' "$W_DIR/hc/log" | head -1 | cut -d: -f1)
  l_proj=$(grep -n $'\x1fensure-project\x1f' "$W_DIR/hc/log" | head -1 | cut -d: -f1)
  l_brief=$(grep -n "$W_HOST/data/mt1/brief.md" "$W_DIR/hc/log" | head -1 | cut -d: -f1)
  l_spawn=$(grep -n 'bin/fm-spawn.sh' "$W_DIR/hc/log" | head -1 | cut -d: -f1)
  for v in "$l_ready" "$l_doc" "$l_sync" "$l_proj" "$l_brief" "$l_spawn"; do
    [ -n "$v" ] || fail "a host step is missing from the call log"$'\n'"$(cat "$W_DIR/hc/log")"
  done
  { [ "$l_ready" -lt "$l_doc" ] && [ "$l_doc" -lt "$l_sync" ] && [ "$l_sync" -lt "$l_proj" ] \
    && [ "$l_proj" -lt "$l_brief" ] && [ "$l_brief" -lt "$l_spawn" ]; } \
    || fail "host steps ran out of order: $l_ready $l_doc $l_sync $l_proj $l_brief $l_spawn"

  args=$(cat "$W_HOST/spawn.args")
  assert_contains "$args" "mt1 $W_HOST/projects/bqproxyserv --scout --harness claude" "the host spawn gets the host project path"
  assert_not_contains "$args" "mt1 mt1" "the task id is passed to the host spawn once"
  assert_contains "$args" "--dispatch-override" "the host spawn carries the parent's dispatch override"
  assert_not_contains "$args" "--machine" "the machine flag never reaches the host"
  env=$(cat "$W_HOST/spawn.env")
  assert_contains "$env" "HC_SESSION=fm-worker" "the host spawn runs in the host session"
  assert_contains "$env" "FM_HC_SPACE=fm-" "the host spawn gets the parent's space"
  assert_contains "$(host_execs)" $'\x1f--timeout\x1f600' "the host spawn uses the 600 second exec cap"
  assert_contains "$(host_execs)" "FM_HOME=$W_HOST" "the host spawn pins the host home"
  assert_present "$W_HOST/projects/bqproxyserv/.git" "ensure-project cloned the allowed project"

  pushed=$(cat "$W_HOST/data/mt1/brief.md")
  assert_contains "$pushed" "$W_HOST/state/mt1.status" "the Mac home root is mapped to the host home"
  assert_not_contains "$pushed" "$W_HOME" "no Mac home path reaches the host"

  meta="$W_HOME/state/mt1.meta"
  assert_line "$meta" 'backend=hc' "backend"
  assert_line "$meta" 'hc_session=fmtest' "the Mac session"
  assert_line "$meta" 'hc_terminal=agent-host/t7' "the machine address"
  assert_line "$meta" 'window=fmtest:agent-host/t7' "the window"
  assert_line "$meta" 'hc_machine=agent-host' "the machine"
  assert_line "$meta" "host_home=$W_HOST" "the host home"
  assert_line "$meta" 'host_hometag=hosttag' "the host tag read back from the terminal label"
  assert_line "$meta" "worktree=agent-host:$W_HOST/wt/mt1" "the prefixed host worktree"
  assert_line "$meta" 'kind=scout' "kind"
  assert_line "$meta" 'harness=claude' "harness"
  assert_grep 'spawn_gen=' "$meta" "spawn generation"
  # shellcheck disable=SC1091
  . "$ROOT/bin/fm-hc-machine-lib.sh"
  FM_HOME="$W_HOME" fm_hcm_record_read "$meta" >/dev/null || fail "the proxy record must round-trip through fm_hcm_record_read"
  [ ! -e "$W_HOME/wt" ] || fail "a machine spawn created a local worktree"
  if command -v tasks-axi >/dev/null 2>&1; then
    [ "$(row_state mt1)" = in_flight ] || fail "the backlog item must be In flight, got '$(row_state mt1)'"
  fi

  assert_contains "$(cat "$W_HOST/state/mt1.status")" "stub worker up" "the stub worker wrote its status line on the host"
  json=$(FM_HOME="$W_HOST" FM_WORKER_HOST_POLL_SECONDS=0.1 "$W_HOST/bin/fm-worker-host.sh" wait mt1 0 \
    0000000000000000000000000000000000000000000000000000000000000000 3) || fail "host wait failed"
  printf '%s' "$json" | jq -e '.status != null' >/dev/null || fail "wait returns a result object: $json"
  printf 'steer one\n' | FM_HOME="$W_HOST" "$W_HOST/bin/fm-worker-host.sh" inbox-put mt1 1.msg >/dev/null \
    || fail "inbox-put failed"
  FM_HOME="$W_HOST" "$W_HOST/bin/stub-worker.sh" ack mt1
  json=$(FM_HOME="$W_HOST" FM_WORKER_HOST_POLL_SECONDS=0.1 "$W_HOST/bin/fm-worker-host.sh" wait mt1 0 \
    0000000000000000000000000000000000000000000000000000000000000000 3) || fail "host wait failed"
  printf '%s' "$json" | jq -e '.acknowledged | index("1.msg")' >/dev/null || fail "the acknowledged record is reported: $json"
  pass "machine spawn e2e: host steps in order, mapped brief, proxy record, stub worker status and inbox ack"
}

test_ship_spawn_passes_delivery_flags() {
  local out rc=0 args
  world ship
  brief st1 direct-PR
  out=$(run_spawn st1 "$W_PROJ" --mode direct-PR --yolo off --harness claude --model sonnet --machine agent-host) || rc=$?
  expect_code 0 "$rc" "ship machine spawn"$'\n'"$out"
  args=$(cat "$W_HOST/spawn.args")
  assert_contains "$args" "--mode direct-PR --yolo off" "delivery contract reaches the host"
  assert_contains "$args" "--model sonnet" "model reaches the host"
  assert_line "$W_HOME/state/st1.meta" 'mode=direct-PR' "mode recorded"
  assert_line "$W_HOME/state/st1.meta" 'yolo=off' "yolo recorded"
  assert_line "$W_HOME/state/st1.meta" 'branch=fm/st1' "branch recorded"
  pass "machine spawn: a ship passes its delivery contract to the host"
}

refuse_case() {  # <name> <message> <spawn args...>
  local name=$1 msg=$2 out rc=0
  shift 2
  out=$(run_spawn "$@") || rc=$?
  [ "$rc" -ne 0 ] || fail "$name: the spawn must refuse"$'\n'"$out"
  assert_contains "$out" "$msg" "$name: the refusal names its reason"
  assert_no_host_work "$name"
  assert_absent "$W_HOME/state/$(printf '%s' "${1}").meta" "$name: a refused spawn publishes no record"
}

test_refusals_leave_the_host_untouched() {
  world refuse
  brief mt1
  refuse_case secondmate "never runs on a machine" mt1 --secondmate --machine agent-host
  refuse_case local-only "local-only" mt1 "$W_PROJ" --mode local-only --yolo off --harness claude --machine agent-host
  refuse_case harness "claude" mt1 "$W_PROJ" --scout --harness codex --machine agent-host
  refuse_case no-harness "claude" mt1 "$W_PROJ" --scout --machine agent-host
  refuse_case backend "hc" mt1 "$W_PROJ" --scout --harness claude --backend tmux --machine agent-host
  refuse_case relaunch "relaunch" mt1 "$W_PROJ" --relaunch --harness claude --machine agent-host
  refuse_case role "--role" mt1 "$W_PROJ" --scout --harness claude --role review --machine agent-host
  refuse_case account "--account" mt1 "$W_PROJ" --scout --harness claude --account x --machine agent-host
  refuse_case bad-machine "machine" mt1 "$W_PROJ" --scout --harness claude --machine 'bad name'
  refuse_case unknown-machine "not in the allow-list" mt1 "$W_PROJ" --scout --harness claude --machine other-host
  pass "machine spawn: refusals happen before any host call or record"
}

test_refuses_projects_off_the_allow_list() {
  world allow
  brief mt1
  fm_git_init_commit "$W_HOME/projects/vision-hq"
  git -C "$W_HOME/projects/vision-hq" remote add origin https://github.com/OnePayPal/vision-hq.git
  refuse_case not-allowed "not allowed on hc machine" mt1 "$W_HOME/projects/vision-hq" --scout --harness claude --machine agent-host
  pass "machine spawn: a project off the allow-list is refused"
}

test_refuses_the_firstmate_repository() {
  world selfrepo
  brief mt1
  printf 'machine=agent-host projects=%s host_home=%s\n' "$(basename "$ROOT")" "$W_HOST" > "$W_HOME/config/hc-machines"
  refuse_case firstmate-repo "firstmate repository" mt1 "$ROOT" --scout --harness claude --machine agent-host
  pass "machine spawn: the firstmate repository is refused even when listed"
}

test_refuses_a_local_origin() {
  world localorigin
  brief mt1
  git -C "$W_PROJ" remote set-url origin "$W_DIR/some/local/path"
  refuse_case local-origin "origin" mt1 "$W_PROJ" --scout --harness claude --machine agent-host
  git -C "$W_PROJ" remote set-url origin "https://user:secret@github.com/OnePayPal/bqproxyserv.git"
  refuse_case cred-origin "origin" mt1 "$W_PROJ" --scout --harness claude --machine agent-host
  pass "machine spawn: a local or credential-bearing origin is refused"
}

test_refuses_a_host_mode_home() {
  world hostmode
  brief mt1
  : > "$W_HOME/.fm-worker-host"
  refuse_case host-mode "worker host" mt1 "$W_PROJ" --scout --harness claude --machine agent-host
  pass "machine spawn: a worker-host home never forwards to another machine"
}

test_refuses_a_missing_brief_and_a_contract_mismatch() {
  world briefcheck
  refuse_case no-brief "brief" mt1 "$W_PROJ" --scout --harness claude --machine agent-host
  brief st1 no-mistakes
  refuse_case mismatch "Delivery contract" st1 "$W_PROJ" --mode direct-PR --yolo off --harness claude --machine agent-host
  pass "machine spawn: a missing brief or mismatched delivery contract is refused"
}

test_refuses_a_leftover_mac_root() {
  world leftover
  mkdir -p "$W_HOME/data/mt1"
  printf 'bad %s-old/x\n' "$W_HOME" > "$W_HOME/data/mt1/brief.md"
  refuse_case leftover "leftover" mt1 "$W_PROJ" --scout --harness claude --machine agent-host
  [ -z "$(host_writes)" ] || fail "an unmappable brief was pushed"
  pass "machine spawn: an unmappable brief is never pushed"
}

test_readiness_failures_stop_before_the_host() {
  world ready
  brief mt1
  printf '{"machines":[{"name":"agent-host","state":"offline","version":"0.1.22","keeps_running_after_logout":true}]}\n' > "$W_DIR/hc/machine.json"
  refuse_case offline "not connected" mt1 "$W_PROJ" --scout --harness claude --machine agent-host
  printf '{"machines":[{"name":"agent-host","state":"connected","version":"0.1.21","keeps_running_after_logout":true}]}\n' > "$W_DIR/hc/machine.json"
  refuse_case old "older than" mt1 "$W_PROJ" --scout --harness claude --machine agent-host
  printf '{"machines":[{"name":"agent-host","state":"connected","version":"0.1.22","keeps_running_after_logout":false}]}\n' > "$W_DIR/hc/machine.json"
  refuse_case linger "does not keep running" mt1 "$W_PROJ" --scout --harness claude --machine agent-host
  pass "machine spawn: a machine that is not ready stops the spawn before any host work"
}

test_doctor_failure_stops_before_sync() {
  local out rc=0
  world doctor
  brief mt1
  rm -f "$W_HOME/user-home/.claude/settings.json"
  out=$(run_scout mt1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failing doctor must stop the spawn"
  assert_contains "$out" "key-helper" "the doctor's own line is shown"
  assert_not_contains "$(host_execs)" "sync-code" "no code sync after a failed doctor"
  [ ! -e "$W_HOST/spawn.args" ] || fail "the host spawned after a failed doctor"
  assert_absent "$W_HOME/state/mt1.meta" "no record after a failed doctor"
  pass "machine spawn: a failing doctor stops the spawn before the code sync"
}

test_sync_failure_stops_before_spawn() {
  local out rc=0
  world syncfail
  brief mt1
  git -C "$W_HOST/code" checkout -q --detach
  : > "$W_HOST/code/dirty-tracked"
  git -C "$W_HOST/code" add dirty-tracked
  out=$(run_scout mt1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed code sync must stop the spawn"
  [ ! -e "$W_HOST/spawn.args" ] || fail "the host spawned after a failed sync"
  assert_absent "$W_HOME/state/mt1.meta" "no record after a failed sync"
  pass "machine spawn: a failed code sync stops the spawn before the host spawn"
}

test_host_spawn_failure_leaves_no_record() {
  local out rc=0
  world spawnfail
  brief mt1
  out=$(STUB_SPAWN_FAIL=1 run_scout mt1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed host spawn must fail the spawn"
  assert_contains "$out" "stub spawn failed" "the host's own error is shown"
  assert_absent "$W_HOME/state/mt1.meta" "no record after a failed host spawn"
  assert_contains "$(cat "$W_HOST/teardown.args")" "mt1" "a failed host spawn is cleaned up on the host"
  pass "machine spawn: a failed host spawn leaves no Mac record"
}

backlog_home() {  # <id>
  cat > "$W_HOME/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
EOF
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$W_HOME/data/backlog.md"
  tasks-axi add "$1" "item for $1" --kind scout --file "$W_HOME/data/backlog.md" >/dev/null
}

row_state() {  # <id>
  tasks-axi show "$1" --file "$W_HOME/data/backlog.md" 2>/dev/null | sed -n 's/^  state: *//p' | head -1
}

test_missing_backlog_item_refuses_before_the_host() {
  local out rc=0
  command -v tasks-axi >/dev/null 2>&1 || { pass "skipped (tasks-axi is not installed)"; return 0; }
  world nobacklogrow
  brief mt1
  backlog_home other
  out=$(run_scout mt1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a task with no backlog item must be refused"
  assert_contains "$out" "no backlog item" "the refusal names the missing item"
  assert_no_host_work "missing backlog item"
  pass "machine spawn: a task with no backlog item is refused before any host call"
}

break_start() {  # <real tasks-axi>
  cat > "$W_FB/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = start ]; then
  echo 'error: "backlog is unwritable"' >&2
  exit 1
fi
exec "$1" "\$@"
SH
  chmod +x "$W_FB/tasks-axi"
}

test_failed_commit_removes_the_record_and_cleans_the_host() {
  local out rc=0 real
  command -v tasks-axi >/dev/null 2>&1 || { pass "skipped (tasks-axi is not installed)"; return 0; }
  real=$(command -v tasks-axi)
  world commitfail
  brief mt1
  backlog_home mt1
  break_start "$real"
  out=$(run_scout mt1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed backlog commit must fail the spawn"
  assert_contains "$out" "could not be moved to In flight" "the failure names the backlog commit"
  assert_absent "$W_HOME/state/mt1.meta" "the provisional record is removed"
  assert_absent "$W_HOME/state/mt1.busy-state" "the armed busy state is removed"
  [ "$(row_state mt1)" = queued ] || fail "the backlog item must stay queued, got '$(row_state mt1)'"
  [ -s "$W_HOST/teardown.args" ] || fail "the host task must be cleaned up through the host teardown"
  assert_contains "$(cat "$W_HOST/teardown.args")" "mt1" "the host teardown names the task"
  assert_absent "$W_HOST/state/mt1.meta" "the host task record is gone"
  pass "machine spawn: a failed commit removes the Mac record and cleans up the host task"
}

test_failed_cleanup_is_reported_and_never_forced_for_a_ship() {
  local out rc=0 real
  command -v tasks-axi >/dev/null 2>&1 || { pass "skipped (tasks-axi is not installed)"; return 0; }
  real=$(command -v tasks-axi)
  world cleanupship
  brief st1 direct-PR
  backlog_home st1
  tasks-axi rm st1 --file "$W_HOME/data/backlog.md" >/dev/null 2>&1 || true
  tasks-axi add st1 "item for st1" --kind ship --file "$W_HOME/data/backlog.md" >/dev/null
  break_start "$real"
  out=$(STUB_TEARDOWN_REFUSE=1 run_spawn st1 "$W_PROJ" --mode direct-PR --yolo off --harness claude --machine agent-host) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed backlog commit must fail the spawn"
  assert_not_contains "$(cat "$W_HOST/teardown.args")" "--force" "a ship's host task is never force-removed"
  assert_contains "$out" "host task" "the leftover host task is named for the operator"
  assert_present "$W_HOST/state/st1.meta" "the refused teardown leaves the host task for inspection"
  pass "machine spawn: a refused host cleanup for a ship is reported, never forced"
}

test_failed_commit_discards_a_scratch_scout_but_keeps_a_reported_one() {
  local out rc=0 real
  command -v tasks-axi >/dev/null 2>&1 || { pass "skipped (tasks-axi is not installed)"; return 0; }
  real=$(command -v tasks-axi)
  world scratchscout
  brief mt1
  backlog_home mt1
  break_start "$real"
  out=$(STUB_TEARDOWN_REFUSE=1 run_scout mt1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed backlog commit must fail the spawn"
  assert_contains "$(cat "$W_HOST/teardown.args")" "--force" "a scout with no report is scratch and is discarded"
  assert_absent "$W_HOST/state/mt1.meta" "the scratch scout's host record is gone"
  assert_contains "$out" "scratch host task" "the discard is reported"

  rc=0
  world reportedscout
  brief mt1
  backlog_home mt1
  break_start "$real"
  mkdir -p "$W_HOST/data/mt1"
  printf '# report\n' > "$W_HOST/data/mt1/report.md"
  out=$(STUB_TEARDOWN_REFUSE=1 run_scout mt1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed backlog commit must fail the spawn"
  assert_not_contains "$(cat "$W_HOST/teardown.args")" "--force" "a scout that wrote a report is never discarded"
  assert_present "$W_HOST/state/mt1.meta" "the reported scout's host task is kept"
  pass "machine spawn: a failed commit discards a scratch scout and keeps a reported one"
}

fm_test_run \
  test_scout_spawn_end_to_end \
  test_ship_spawn_passes_delivery_flags \
  test_refusals_leave_the_host_untouched \
  test_refuses_projects_off_the_allow_list \
  test_refuses_the_firstmate_repository \
  test_refuses_a_local_origin \
  test_refuses_a_host_mode_home \
  test_refuses_a_missing_brief_and_a_contract_mismatch \
  test_refuses_a_leftover_mac_root \
  test_readiness_failures_stop_before_the_host \
  test_doctor_failure_stops_before_sync \
  test_sync_failure_stops_before_spawn \
  test_host_spawn_failure_leaves_no_record \
  test_missing_backlog_item_refuses_before_the_host \
  test_failed_commit_removes_the_record_and_cleans_the_host \
  test_failed_cleanup_is_reported_and_never_forced_for_a_ship \
  test_failed_commit_discards_a_scratch_scout_but_keeps_a_reported_one
