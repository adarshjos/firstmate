#!/usr/bin/env bash
# tests/fm-procevent-hc-machine.test.sh - fake-hc unit tests for the machine
# mirror adapter (bin/fm-procevent-hc-machine.sh) and the shared status ingest
# (bin/fm-status-ingest-lib.sh). No real hc, VM, network or file times.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-procevent-hc-machine)
FB="$TMP_ROOT/fakebin"
D="$TMP_ROOT/fake"
HOMEDIR="$TMP_ROOT/home"
STATE="$HOMEDIR/state"
ID=t1
HOST=/home/agent/firstmate
ADAPTER="$ROOT/bin/fm-procevent-hc-machine.sh"
mkdir -p "$FB" "$D" "$STATE" "$HOMEDIR/data" "$HOMEDIR/config"

cat > "$FB/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
{
  printf 'HC_SESSION=%s' "${HC_SESSION:-}"
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$D/log"
case "${1:-}" in
  exec)
    cat "$D/exec.out" 2>/dev/null
    exit "$(cat "$D/exec.exit" 2>/dev/null || echo 0)"
    ;;
  file)
    case "${2:-}" in
      write) cat > "$D/file.stdin"; exit "$(cat "$D/write.exit" 2>/dev/null || echo 0)" ;;
      read) cat "$D/file.read" 2>/dev/null; exit "$(cat "$D/read.exit" 2>/dev/null || echo 0)" ;;
    esac
    ;;
esac
exit 0
SH
chmod +x "$FB/hc"

sha_of() { printf '%s' "$1" | shasum -a 256 | awk '{print $1}'; }
HASH0=$(sha_of '')
ZERO64=$(printf '0%.0s' $(seq 64))
SNAP_A=$(sha_of snap-a)

reset_case() {
  rm -rf "${STATE:?}" "${D:?}" "${HOMEDIR:?}/data/$ID"
  mkdir -p "$STATE" "$D"
  : > "$D/log"
  {
    printf 'backend=hc\nharness=claude\nhc_session=fmtest\nhc_machine=agent-host\n'
    printf 'host_home=%s\nhost_hometag=hosttag\n' "$HOST"
  } > "$STATE/$ID.meta"
}

adapter() {
  FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$ROOT \
    FM_HC_MACHINE_NOW="${NOW:-1000}" "$ADAPTER" "$@"
}

# wait_json <status> <payload-text|-> <from> <to-hash> <snapshot-seed> [jq-filter]
wait_json() {
  local status=$1 text=$2 from=$3 to_hash=$4 seed=$5 filter=${6:-.} b64='' bytes=0 phash=$HASH0 to
  if [ "$text" != - ]; then
    b64=$(printf '%s' "$text" | base64 | tr -d '\n')
    bytes=$(printf '%s' "$text" | wc -c | tr -d ' ')
    phash=$(sha_of "$text")
  fi
  to=$((from + bytes))
  jq -nc --arg id "$ID" --arg status "$status" --arg snap "$(sha_of "$seed")" \
    --argjson from "$from" --argjson to "$to" --arg to_hash "$to_hash" --arg phash "$phash" \
    --argjson bytes "$bytes" --arg b64 "$b64" '
    {schema: "fm-worker-host-wait.v1", id: $id, status: $status, snapshot_sha: $snap,
     busy_state: null, turn_ended: null, acknowledged: [], report_exists: false,
     delta: (if $status == "snapshot" or $status == "idle" then null else
       {from_offset: $from, to_offset: $to, to_prefix_sha256: $to_hash, payload_sha256: $phash,
        payload_bytes: $bytes, reason: "x", payload_b64: $b64} end)} | '"$filter"
}

status_lines() { wc -l < "$STATE/$ID.status" | tr -d ' '; }
status_count() {
  [ -f "$STATE/$ID.status" ] || { printf '0\n'; return 0; }
  grep -c -- "$1" "$STATE/$ID.status" || true
}

test_replay_is_deduplicated() {
  reset_case
  local text=$'working [at=5]: one\nworking [at=6]: two\n' h1 h2 bytes
  h1=$(sha_of h1)
  h2=$(sha_of h2)
  bytes=$(printf '%s' "$text" | wc -c | tr -d ' ')
  wait_json delta "$text" 0 "$h1" snap-a > "$D/r1.json"
  adapter ingest "$ID" "$D/r1.json" 1 > /dev/null || fail "first ingest failed"
  [ "$(status_lines)" = 2 ] || fail "two lines should be mirrored"
  adapter ingest "$ID" "$D/r1.json" 1 > /dev/null || fail "same sequence replay failed"
  [ "$(status_lines)" = 2 ] || fail "a replay of the same capture must add nothing"
  rm -rf "${STATE:?}/hc-machine"
  adapter ingest "$ID" "$D/r1.json" 2 > /dev/null || fail "replay after a cursor reset failed"
  [ "$(status_lines)" = 2 ] || fail "source identities must survive a cursor reset"
  wait_json delta $'working [at=7]: three\n' "$bytes" "$h2" snap-a > "$D/r2.json"
  adapter ingest "$ID" "$D/r2.json" 3 > /dev/null || fail "the next delta failed"
  [ "$(status_lines)" = 3 ] || fail "the next delta appends one line"
  pass "replay of a captured delta is de-duplicated"
}

test_continuity_break_escalates_once() {
  reset_case
  local rc=0
  wait_json continuity-broken - 0 "$(sha_of any)" snap-a > "$D/b.json"
  adapter ingest "$ID" "$D/b.json" 1 > /dev/null || rc=$?
  [ "$rc" -eq 3 ] || fail "a continuity break must exit 3, got $rc"
  [ "$(status_count 'blocked \[key=hc-machine-continuity-t1\]')" = 1 ] || fail "one keyed blocked line expected"
  rc=0
  adapter ingest "$ID" "$D/b.json" 2 > /dev/null || rc=$?
  [ "$rc" -eq 3 ] || fail "the repeated break must exit 3"
  [ "$(status_count 'hc-machine-continuity')" = 1 ] || fail "a repeated break must not repeat the escalation"
  [ "$(grep -c '^offset=0$' "$STATE/hc-machine/$ID.cursor")" = 1 ] || fail "the cursor must not move on a break"
  pass "a continuity break escalates once and keeps the cursor"
}

test_handled_mirror_and_turn_and_busy() {
  reset_case
  mkdir -p "$STATE/$ID.inbox"
  printf 'steer one\n' > "$STATE/$ID.inbox/1.msg"
  printf 'steer two\n' > "$STATE/$ID.inbox/2.msg"
  "$ROOT/bin/fm-busy-event.sh" arm "$STATE" "$ID" --state idle > /dev/null || fail "busy arm failed"
  wait_json snapshot - 0 "$HASH0" snap-a '.acknowledged = ["1.msg", "9.msg"] | .turn_ended = 50
    | .busy_state = "v1 gen=zz seq=4 state=busy source=claude-hook event=UserPromptSubmit ts=1\n"' > "$D/s.json"
  adapter ingest "$ID" "$D/s.json" 1 > /dev/null || fail "snapshot ingest failed"
  [ -f "$STATE/$ID.inbox/handled/1.msg" ] && [ ! -e "$STATE/$ID.inbox/1.msg" ] || fail "acknowledged record must move to handled/"
  [ -f "$STATE/$ID.inbox/2.msg" ] || fail "an unacknowledged record must stay"
  grep -q 'state=busy ' "$STATE/$ID.busy-state" || fail "busy state must be applied through fm-busy-event"
  [ -f "$STATE/$ID.turn-ended" ] || fail "an advanced stamp must touch turn-ended"
  rm -f "${STATE:?}/$ID.turn-ended"
  adapter ingest "$ID" "$D/s.json" 2 > /dev/null || fail "repeat snapshot failed"
  [ ! -e "$STATE/$ID.turn-ended" ] || fail "an unchanged stamp must not touch turn-ended again"
  wait_json snapshot - 0 "$HASH0" snap-b '.turn_ended = 51' > "$D/s2.json"
  adapter ingest "$ID" "$D/s2.json" 3 > /dev/null || fail "advanced snapshot failed"
  [ -f "$STATE/$ID.turn-ended" ] || fail "a higher stamp must touch turn-ended"
  pass "handled mirror, busy apply and turn-ended touch follow the snapshot"
}

source_refused() { # <label>
  local rc=0 out
  out=$(adapter source "$ID" 2>/dev/null) || rc=$?
  [ "$rc" -ne 0 ] && [ -z "$out" ] || fail "$1"
}

test_hostile_results_are_refused() {
  reset_case
  local rc
  printf 'not json\n' > "$D/exec.out"
  source_refused "invalid JSON must produce no result"
  wait_json snapshot - 0 "$HASH0" snap-a '.id = "other"' > "$D/exec.out"
  source_refused "another task's id must be refused"
  wait_json snapshot - 0 "$HASH0" snap-a '.acknowledged = ["../x.msg"]' > "$D/exec.out"
  source_refused "a path-like acknowledgement must be refused"
  wait_json delta $'working: x\n' 0 "$(sha_of h)" snap-a '.delta.payload_bytes = 999999' > "$D/exec.out"
  source_refused "an oversize payload claim must be refused"
  wait_json delta $'working: x\n' 0 "$(sha_of h)" snap-a '.delta.payload_sha256 = ("0" * 64)' > "$D/r.json"
  rc=0
  adapter ingest "$ID" "$D/r.json" 1 > /dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a payload that fails its digest must be refused"
  [ ! -s "$STATE/$ID.status" ] || fail "a refused payload must write nothing"
  wait_json continuity-broken - 0 "$(sha_of any)" snap-a '.delta.reason = "bad\nblocked [key=forged]: x"' > "$D/r4.json"
  adapter ingest "$ID" "$D/r4.json" 5 > /dev/null 2>&1 || true
  [ "$(status_count 'hc-machine-continuity')" = 1 ] || fail "the break must be escalated once"
  if grep -q '^blocked \[key=forged\]' "$STATE/$ID.status"; then fail "a hostile reason must not forge a status line"; fi
  wait_json delta $'working: a\001b\n' 0 "$(sha_of h)" snap-a > "$D/r2.json"
  adapter ingest "$ID" "$D/r2.json" 2 > /dev/null || fail "a control byte must be normalized, not fatal"
  grep -q 'working: a?b' "$STATE/$ID.status" || fail "control bytes must become ?"
  pass "hostile or malformed host output is refused or neutralized"
}

test_source_calls_the_host_wait() {
  reset_case
  local rc=0 out
  wait_json idle - 0 "$HASH0" snap-a > "$D/exec.out"
  adapter source "$ID" > /dev/null 2>&1 || rc=$?
  [ "$rc" -eq 75 ] || fail "an idle window must return 75, got $rc"
  grep -q "exec.*--on.*agent-host.*--timeout.*70.*FM_HOME=$HOST.*fm-worker-host.sh.*wait.*$ID.*0.*$HASH0.*55.*$ZERO64" "$D/log" \
    || fail "wait must name the machine, host home, cursor and a zero baseline: $(cat "$D/log")"
  grep -q 'HC_SESSION=fmtest' "$D/log" || fail "the call must use the task's own session"
  wait_json snapshot - 0 "$HASH0" snap-a > "$D/exec.out"
  out=$(adapter source "$ID") || fail "a snapshot result must be emitted"
  [ "$(printf '%s' "$out" | jq -r .status)" = snapshot ] || fail "the emitted result keeps its status"
  printf '%s\n' "$out" > "$D/r.json"
  [ "$(adapter classify "$D/r.json")" = snapshot ] || fail "classify must name the status"
  adapter ingest "$ID" "$D/r.json" 1 > /dev/null || fail "ingest failed"
  : > "$D/log"
  adapter source "$ID" > /dev/null 2>&1 || true
  grep -q "$SNAP_A" "$D/log" || fail "the next wait must carry the applied snapshot as its baseline"
  pass "source asks the host to wait from the cursor and the applied snapshot"
}

test_unreachable_notifies_once_after_ten_minutes() {
  reset_case
  local rc=0
  printf '1\n' > "$D/exec.exit"
  NOW=1000 adapter source "$ID" > /dev/null 2>&1 || true
  NOW=1599 adapter source "$ID" > /dev/null 2>&1 || true
  [ "$(status_count unreachable)" = 0 ] || fail "nothing before ten minutes"
  NOW=1601 adapter source "$ID" > /dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "an unreachable machine must return a failure status"
  NOW=1900 adapter source "$ID" > /dev/null 2>&1 || true
  [ "$(status_count 'blocked \[key=hc-machine-unreachable-t1\]')" = 1 ] || fail "exactly one notification"
  rm -f "${D:?}/exec.exit"
  wait_json idle - 0 "$HASH0" snap-a > "$D/exec.out"
  NOW=2000 adapter source "$ID" > /dev/null 2>&1 || true
  [ "$(status_count 'resolved \[key=hc-machine-unreachable-t1\]')" = 1 ] || fail "recovery must close the notification"
  pass "an unreachable machine notifies once after ten minutes and resolves"
}

test_token_refresh_every_forty_minutes() {
  reset_case
  wait_json idle - 0 "$HASH0" snap-a > "$D/exec.out"
  export FM_HC_MACHINE_TOKEN_CMD='printf %s fake-token-value'
  NOW=1000 adapter source "$ID" > /dev/null 2>&1 || true
  [ "$(cat "$D/file.stdin" 2>/dev/null)" = fake-token-value ] || fail "the token must reach the host on stdin"
  grep -q "file.*write.*--on.*agent-host.*$HOST/state/gateway-token" "$D/log" || fail "the token file path must be the host's"
  if grep -q fake-token-value "$D/log"; then fail "the token must never appear in argv"; fi
  rm -f "${D:?}/file.stdin"
  NOW=2399 adapter source "$ID" > /dev/null 2>&1 || true
  [ ! -e "$D/file.stdin" ] || fail "no refresh inside forty minutes"
  NOW=3400 adapter source "$ID" > /dev/null 2>&1 || true
  [ -e "$D/file.stdin" ] || fail "a refresh is due after forty minutes"
  unset FM_HC_MACHINE_TOKEN_CMD
  pass "gateway token refresh runs every forty minutes through stdin only"
}

test_report_pull_after_done() {
  reset_case
  printf '# Report\nbody\n' > "$D/file.read"
  wait_json snapshot - 0 "$HASH0" snap-a '.report_exists = true' > "$D/s.json"
  adapter ingest "$ID" "$D/s.json" 1 > /dev/null || fail "ingest failed"
  [ ! -e "$HOMEDIR/data/$ID/report.md" ] || fail "no pull before a done line"
  wait_json delta $'done [at=9]: finished\n' 0 "$(sha_of h)" snap-b '.report_exists = true' > "$D/d.json"
  adapter ingest "$ID" "$D/d.json" 2 > /dev/null || fail "done ingest failed"
  [ "$(cat "$HOMEDIR/data/$ID/report.md")" = "$(printf '# Report\nbody')" ] || fail "the report must be pulled into data/<id>/report.md"
  grep -q "file.*read.*--on.*agent-host.*$HOST/data/$ID/report.md" "$D/log" || fail "the pull must read the host report path"
  pass "the report is pulled once a done line has arrived"
}

test_failed_ingest_releases_its_lock() {
  reset_case
  wait_json delta $'working: x\n' 0 "$(sha_of h)" snap-a '.delta.payload_sha256 = ("0" * 64)' > "$D/r.json"
  if adapter ingest "$ID" "$D/r.json" 1 > /dev/null 2>&1; then fail "a bad digest must be refused"; fi
  wait_json delta $'working: y\n' 0 "$(sha_of h)" snap-a > "$D/r2.json"
  adapter ingest "$ID" "$D/r2.json" 2 > /dev/null 2>&1 || fail "a refused ingest must not leave the lock held"
  pass "a refused ingest releases the per-task lock"
}

test_unsafe_records_are_refused() {
  reset_case
  printf 'backend=hc\nhc_session=fmtest\n' > "$STATE/$ID.meta"
  if adapter source "$ID" > /dev/null 2>&1; then fail "a record without hc_machine must be refused"; fi
  printf 'backend=hc\nhc_session=fmtest\nhc_machine=agent-host\nhost_home=relative/path\n' > "$STATE/$ID.meta"
  if adapter source "$ID" > /dev/null 2>&1; then fail "a relative host_home must be refused"; fi
  if adapter source '../evil' > /dev/null 2>&1; then fail "a bad task id must be refused"; fi
  pass "records and ids are validated before any host call"
}

fm_test_run \
  test_replay_is_deduplicated \
  test_continuity_break_escalates_once \
  test_handled_mirror_and_turn_and_busy \
  test_hostile_results_are_refused \
  test_source_calls_the_host_wait \
  test_unreachable_notifies_once_after_ten_minutes \
  test_token_refresh_every_forty_minutes \
  test_report_pull_after_done \
  test_failed_ingest_releases_its_lock \
  test_unsafe_records_are_refused
