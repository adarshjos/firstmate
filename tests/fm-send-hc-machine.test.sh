#!/usr/bin/env bash
# tests/fm-send-hc-machine.test.sh - fm-send's steering push for a task whose
# record carries hc_machine. A fake hc runs the host's own fm-worker-host.sh
# against a temp host home, so the push, the host's acknowledgement, the
# mirror's handled/ move and the ring ladder are the real code. No real hc,
# VM, network or file times.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SEND="$ROOT/bin/fm-send.sh"
ADAPTER="$ROOT/bin/fm-procevent-hc-machine.sh"
TMP_ROOT=$(fm_test_tmproot fm-send-hc-machine)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
ID=t1
MACHINE=agent-host

# exec runs the argv locally (the "VM"), honouring --cwd, --env and -i, and
# fails while <dir>/exec.fail exists. get answers a live claude terminal.
make_fakebin() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
{
  for a in "$@"; do printf '%s\x1f' "$a"; done
  printf '\n'
} >> "$D/log"
case "${1:-}" in
  exec)
    shift
    cwd='' stdin=0 envs=()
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
    [ ! -e "$D/exec.fail" ] || exit 7
    [ -z "$cwd" ] || cd "$cwd" || exit 8
    if [ "$stdin" = 1 ]; then
      env ${envs[@]+"${envs[@]}"} "$@"
    else
      env ${envs[@]+"${envs[@]}"} "$@" </dev/null
    fi
    exit $?
    ;;
  get) cat "$D/term.json" ;;
  read) printf '$ \n' ;;
  send) printf '{"started":true,"wait":{"status":"working"}}\n' ;;
  schema) exit 1 ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$fb/hc"
}

sha_empty=$(printf '' | shasum -a 256 | awk '{print $1}')
ZERO64=$(printf '0%.0s' $(seq 64))

setup_case() {  # <name> -> sets D HOMEDIR STATE HOSTHOME
  D="$TMP_ROOT/$1"
  HOMEDIR="$D/home"
  STATE="$HOMEDIR/state"
  HOSTHOME="$D/host"
  mkdir -p "$D" "$STATE" "$HOMEDIR/data" "$HOMEDIR/config" "$HOSTHOME/state" "$HOSTHOME/data" "$HOSTHOME/config"
  ln -s "$ROOT/bin" "$HOSTHOME/bin"
  printf 'machine=%s\nparent_tag=abc123\n' "$MACHINE" > "$HOSTHOME/.fm-worker-host"
  make_fakebin "$D"
  : > "$D/log"
  printf 'hc\n' > "$HOMEDIR/config/backend"
  local tag
  tag=$(FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$ROOT bash -c '. "'"$ROOT"'/bin/fm-backend.sh"; fm_backend_source hc; fm_backend_hometag')
  jq -n --arg t "fm-$ID" --arg h "$tag" \
    '{address: "agent-host/t7", state: "live", labels: {"firstmate.task": $t, "firstmate.home": $h},
      cwd: "/wt", status: {app: "claude-code", state: "idle"}, foreground: {name: "claude", argv: ["claude"], cwd: "/wt", pid: 1}}' \
    > "$D/term.json"
  {
    printf 'backend=hc\nharness=claude\nhc_session=fmtest\nhc_terminal=%s/t7\nwindow=fmtest:%s/t7\n' "$MACHINE" "$MACHINE"
    printf 'endpoint_task_id=%s\nhc_machine=%s\nhost_home=%s\nhost_hometag=hosttag\n' "$ID" "$MACHINE" "$HOSTHOME"
    printf 'worktree=%s:%s/wt\nproject=/p\n' "$MACHINE" "$HOSTHOME"
  } > "$STATE/$ID.meta"
}

send() {  # <text...>
  FAKE_HC_DIR=$D PATH="$D/fakebin:$PATH" FM_HC_BIN="$D/fakebin/hc" HC_SESSION=fmtest \
    FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$ROOT FM_TEST_ROOT=$ROOT "$SEND" "fm-$ID" "$@"
}

adapter() {
  FAKE_HC_DIR=$D PATH="$D/fakebin:$PATH" FM_HC_BIN="$D/fakebin/hc" \
    FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$ROOT FM_HC_MACHINE_NOW=1000 "$ADAPTER" "$@"
}

host_records() { find "$HOSTHOME/state/$ID.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | sort -V; }
mac_records() { find "$STATE/$ID.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | sort -V; }
sends_logged() { grep -c "^send" "$D/log" || true; }

test_push_then_ring() {
  setup_case push
  local out rec
  out=$(send $'steer one\nline two' 2>&1) || fail "send failed: $out"
  [ "$(mac_records | wc -l | tr -d ' ')" = 1 ] || fail "the Mac record must exist"
  [ "$(host_records | wc -l | tr -d ' ')" = 1 ] || fail "the steer must arrive on the host"
  rec=$(host_records)
  assert_equals $'steer one\nline two' "$(. "$ROOT/bin/fm-task-inbox-lib.sh"; fm_task_inbox_body "$rec")" "the host copy keeps the exact body"
  assert_grep 'inbox-put' "$D/log" "the push must go through fm-worker-host.sh inbox-put"
  assert_grep "FM_HOME=$HOSTHOME" "$D/log" "the push must select the host home"
  [ "$(sends_logged)" = 1 ] || fail "exactly one doorbell must ring through the adapter"
  assert_grep "agent-host/t7" "$D/log" "the ring must name the machine address"
  # The push runs before the ring.
  [ "$(grep -n 'inbox-put' "$D/log" | head -1 | cut -d: -f1)" -lt "$(grep -n '^send' "$D/log" | head -1 | cut -d: -f1)" ] \
    || fail "the push must come before the ring"
  pass "a machine steer writes the Mac record, pushes it to the host, then rings"
}

test_two_steers_stay_separate() {
  setup_case two
  send "first" >/dev/null 2>&1 || fail "first send failed"
  send "second" >/dev/null 2>&1 || fail "second send failed"
  [ "$(host_records | wc -l | tr -d ' ')" = 2 ] || fail "both steers must reach the host"
  [ "$(mac_records | wc -l | tr -d ' ')" = 2 ] || fail "both Mac records must exist"
  pass "consecutive steers push as separate host records"
}

test_failed_push_keeps_record_and_skips_ring() {
  setup_case fail
  local out rc=0
  : > "$D/exec.fail"
  out=$(send "steer" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a failed push must not fail the send (record is durable): $out"
  [ "$(mac_records | wc -l | tr -d ' ')" = 1 ] || fail "the Mac record must stay for the next mirror round"
  [ "$(host_records | wc -l | tr -d ' ')" = 0 ] || fail "nothing may reach the host"
  [ "$(sends_logged)" = 0 ] || fail "no doorbell may ring for a record the host does not hold"
  assert_contains "$out" "durably recorded" "the notice must say the record is kept"
  pass "a failed push leaves the Mac record, rings nothing, and exits 0"
}

test_repush_is_idempotent_and_ack_mirrors_back() {
  setup_case ack
  local out rec recname wait_out
  send "steer" >/dev/null 2>&1 || fail "send failed"
  rec=$(mac_records)
  recname=${rec##*/}
  body=$(. "$ROOT/bin/fm-task-inbox-lib.sh"; fm_task_inbox_body "$rec"; printf x)
  body=${body%x}
  # The next mirror round pushes again: the host must not write a second record.
  printf '%s' "$body" | FM_HOME=$HOSTHOME "$ROOT/bin/fm-worker-host.sh" inbox-put "$ID" "$recname" >/dev/null \
    || fail "repeat inbox-put failed"
  [ "$(host_records | wc -l | tr -d ' ')" = 1 ] || fail "a repeat push must not duplicate the host record"
  # The stub worker acknowledges on the host.
  mv "$(host_records)" "$HOSTHOME/state/$ID.inbox/handled/" || fail "stub acknowledge failed"
  wait_out="$D/wait.json"
  FM_HOME=$HOSTHOME "$ROOT/bin/fm-worker-host.sh" wait "$ID" 0 "$sha_empty" 2 "$ZERO64" > "$wait_out" \
    || fail "host wait failed"
  adapter ingest "$ID" "$wait_out" 1 >/dev/null 2>&1 || fail "mirror ingest failed"
  [ "$(mac_records | wc -l | tr -d ' ')" = 0 ] || fail "the Mac copy must leave the inbox root"
  [ -e "$STATE/$ID.inbox/handled/$recname" ] || fail "the Mac copy must move to handled/"
  out=$(FM_HOME=$HOMEDIR bash -c '. "'"$ROOT"'/bin/fm-wake-lib.sh"; . "'"$ROOT"'/bin/fm-task-inbox-lib.sh"; fm_task_inbox_due_action "'"$STATE"'" "'"$ID"'"')
  assert_equals quiet "$out" "nothing may re-ring after the acknowledgement"
  [ "$(sends_logged)" = 1 ] || fail "the doorbell must have rung only once"
  pass "an acknowledged steer moves to handled/ on the Mac and nothing re-rings"
}

test_local_record_does_not_push() {
  setup_case local
  grep -v -e '^hc_machine=' -e '^host_' "$STATE/$ID.meta" > "$STATE/$ID.meta.new" && mv "$STATE/$ID.meta.new" "$STATE/$ID.meta"
  printf 'window=fmtest:t7\n' >> "$STATE/$ID.meta"
  sed -i.bak -e '/^hc_terminal=/d' -e '/^window=fmtest:agent-host/d' -e '/^worktree=/d' "$STATE/$ID.meta"
  rm -f "$STATE/$ID.meta.bak"
  printf 'hc_terminal=t7\nworktree=/wt\n' >> "$STATE/$ID.meta"
  jq '.address = "t7"' "$D/term.json" > "$D/term.tmp" && mv "$D/term.tmp" "$D/term.json"
  send "local steer" >/dev/null 2>&1 || fail "local send failed"
  ! grep -q 'inbox-put' "$D/log" || fail "a local record must never push to a host"
  pass "a local hc record does not push"
}

fm_test_run \
  test_push_then_ring \
  test_two_steers_stay_separate \
  test_failed_push_keeps_record_and_skips_ring \
  test_repush_is_idempotent_and_ack_mirrors_back \
  test_local_record_does_not_push
