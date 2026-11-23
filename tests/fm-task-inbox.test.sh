#!/usr/bin/env bash
# tests/fm-task-inbox.test.sh - the per-task steering inbox
# (bin/fm-task-inbox-lib.sh) and the watcher's re-ring ladder.
#
# The inbox+doorbell design replaces typed steer payloads with durable
# sequenced records acknowledged by an atomic mv into handled/; the terminal
# carries only a constant doorbell line, and the watcher re-rings an
# unacknowledged message before escalating once as an ordinary stale wake.
# These tests pin the semantics with real processes:
#   1. A message is written durably and appears in the inbox, byte-exact
#      including newlines, with a doorbell naming the inbox glob, numeric order,
#      and handled/.
#   2. Sequencing dedups per worker lifetime: the handled mv retires a record,
#      re-acking it is a no-op, and an acknowledged sequence is never reissued.
#      The idempotent enqueue (the remote steer leg's primitive) additionally
#      dedups an exact-body re-run onto the existing record, handled or not.
#   3. Concurrent writers serialize on the sequence lock: no clobbered records.
#   4. The re-ring ladder: within grace is quiet, past grace rings, ring
#      spacing holds, a spent budget escalates exactly once, and an
#      acknowledgement resets the ladder for the next message.
#   5. A real fm-watch.sh subprocess re-rings the doorbell for an unhandled
#      aged message on an idle pane WITHOUT waking firstmate, waits on a busy
#      pane, stays silent on a healthy/empty inbox, surfaces unwritable ladder
#      bookkeeping only while its record remains unhandled, and emits exactly
#      one stale wake once the ring budget is spent.
#   6. Dead panes: the doorbell line is a shell no-op when executed by a bare
#      shell, the ring skips an agent the backend classifies dead, and the
#      watcher surfaces such a record exactly once instead of re-ringing.
#   7. A fire-and-forget record stays outside the ladder, but one whose first
#      ring did not land gets exactly one retry ring and never escalates. The
#      retry waits while the worker has an open decision of its own.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-inbox)
# The doorbell line canonicalizes its paths, so keep the fixture root
# canonical too (a trailing-slash TMPDIR otherwise yields a double slash).
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

# Run one library function against a state dir through a subshell that sources
# the production library, so the tests exercise the executable surface rather
# than re-implementing any format knowledge here.
inbox_lib() {  # <state> <function> [args...]
  local state=$1
  shift
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fn=$2
    shift 2
    "$fn" "$@"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$@"
}

# A fake tmux for the watcher cases: capture-pane replays FM_FAKE_TMUX_CAPTURE,
# display-message yields a numeric cursor row, and every literal send-keys is
# logged to FM_SEND_LOG so a doorbell ring is observable. With
# FM_FAKE_TMUX_AGENT set, the inventory lists window fm-t1 and its
# #{pane_current_command} answers with that value, so `zsh` makes
# fm_backend_tmux_agent_state read the pane as a dead bare shell.
make_watch_stubs() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    if [ "${FM_FAKE_TMUX_SEND_FAIL:-0}" = 1 ]; then
      printf 'send failed\n' >> "${FM_SEND_LOG:-/dev/null}"
      exit 1
    fi
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ]; then
      printf '%s\n' "${1:-}" >> "${FM_SEND_LOG:-/dev/null}"
      if [ -n "${FM_ACK_RECORD:-}" ] && [ -f "$FM_ACK_RECORD" ]; then
        mv "$FM_ACK_RECORD" "${FM_ACK_RECORD%/*}/handled/"
      fi
      # A concurrent fire-and-forget send marking its newer record mid-ring.
      if [ -n "${FM_RING_MARKS_RETRY:-}" ]; then
        printf '%s\n' "${FM_RING_MARKS_RETRY##*/}" > "${FM_RING_MARKS_RETRY%/*}/.retry-ring"
      fi
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) [ -z "${FM_FAKE_TMUX_AGENT:-}" ] || { printf '%s\n' "$FM_FAKE_TMUX_AGENT"; exit 0; } ;;
        *pane_tty*) [ -z "${FM_FAKE_TMUX_AGENT:-}" ] || { printf '\n'; exit 0; } ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -n "${FM_FAKE_TMUX_CAPTURE:-}" ] && [ -f "$FM_FAKE_TMUX_CAPTURE" ]; then
      cat "$FM_FAKE_TMUX_CAPTURE"
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows) [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] || printf 'fm-t1\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  make_fake_crew_state "$fb" >/dev/null
  printf '%s\n' "$fb"
}

watch_bg() {  # <state> <fakebin> <out> [extra env assignments...]
  local state=$1 fakebin=$2 out=$3
  shift 3
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_TASK_INBOX_GRACE_SECS=1 \
    env "$@" "$WATCH" > "$out" 2>/dev/null &
}

test_write_is_durable_and_exact() {
  local state rec rec2 doorbell doorbell2 doorbell3 expected actual expected2 actual2 last_byte text
  state="$TMP_ROOT/write/state"; mkdir -p "$state"
  text=$'line one\nline two with  spaces\n/slash body\n\n'
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text") \
    || fail "inbox write failed"
  [ -f "$rec" ] || fail "inbox write printed a path that does not exist: $rec"
  case "$rec" in
    "$state/t1.inbox/001.msg") : ;;
    *) fail "first record should be 001.msg under the task inbox, got $rec" ;;
  esac
  expected="$state/expected.body"
  actual="$state/actual.body"
  printf '%s' "$text" > "$expected"
  inbox_lib "$state" fm_task_inbox_body "$rec" > "$actual" \
    || fail "record body could not be read"
  cmp -s "$expected" "$actual" \
    || fail "record body did not preserve trailing and blank-line bytes"
  rec2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "no trailing newline") \
    || fail "second inbox write failed"
  last_byte=$(LC_ALL=C tail -c 1 "$rec2" | od -An -t x1 | tr -d '[:space:]')
  [ "$last_byte" = 0a ] \
    || fail "a newly written record must end with a newline, got final byte $last_byte"
  expected2="$state/expected-no-newline.body"
  actual2="$state/actual-no-newline.body"
  printf '%s' "no trailing newline" > "$expected2"
  inbox_lib "$state" fm_task_inbox_body "$rec2" > "$actual2" \
    || fail "second record body could not be read"
  cmp -s "$expected2" "$actual2" \
    || fail "record body added a trailing newline"
  printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nlegacy record without terminator' \
    > "$state/legacy.msg"
  expected="$state/expected-legacy.body"
  actual="$state/actual-legacy.body"
  printf '%s' 'legacy record without terminator' > "$expected"
  inbox_lib "$state" fm_task_inbox_body "$state/legacy.msg" > "$actual" \
    || fail "a legacy record without a final newline could not be read"
  cmp -s "$expected" "$actual" \
    || fail "legacy record body was not preserved byte-exact"
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  doorbell2=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec2")
  [ "$doorbell" = "$doorbell2" ] \
    || fail "every record in one inbox should ring the same drain-all doorbell"
  assert_contains "$doorbell" "list \"\$FM_TASK_INBOX\"/*.msg" "doorbell should list all unhandled records through FM_TASK_INBOX"
  assert_contains "$doorbell" "'t1.inbox' steering inbox" "doorbell should quote and name the inbox"
  assert_contains "$doorbell" "numeric order" "doorbell should require ordered processing"
  assert_contains "$doorbell" "handled/" "doorbell should name the handled dir"
  assert_contains "$doorbell" "Firstmate instruction waiting" "doorbell should be self-describing"
  case "$doorbell" in
    *$'\n'*) fail "the doorbell must be a single line" ;;
  esac
  mkdir -p "$state/t1.inbox/handled"
  mv -f "$rec2" "$state/t1.inbox/handled/${rec2##*/}"
  doorbell3=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$state/t1.inbox/handled/${rec2##*/}")
  [ "$doorbell3" = "$doorbell" ] \
    || fail "a record already acknowledged into handled/ must still ring its own inbox, got: $doorbell3"
  pass "inbox: a steer is written durably and round-trips byte-exact with a self-describing doorbell"
}

# The doorbell may land in a pane whose agent has exited, where it is a shell
# command line. Execute the real line in real shells and assert it is inert:
# exit 0, no output, and nothing in the inbox touched.
test_doorbell_is_a_shell_noop() {
  local state task rec doorbell sh out before after marker
  state="$TMP_ROOT/noop/state"
  task="x; touch marker; #'s space"
  marker="$state/marker"
  mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" "$task" "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  case "$doorbell" in
    ': '*) ;;
    *) fail "the doorbell must start with the shell no-op prefix, got: $doorbell" ;;
  esac
  assert_contains "$doorbell" "'\\''s space.inbox'" \
    "the doorbell should escape an embedded single quote in its quoted inbox name"
  before=$(ls -R "$state/$task.inbox")
  for sh in sh bash zsh; do
    command -v "$sh" >/dev/null 2>&1 || continue
    out=$(cd "$state" && FM_TASK_INBOX="$state/$task.inbox" "$sh" -c "$doorbell" 2>&1) \
      || fail "$sh executed the hostile-path doorbell with a non-zero status: $out"
    [ -z "$out" ] || fail "$sh produced output while executing the hostile-path doorbell: $out"
    [ ! -e "$marker" ] || fail "$sh executed shell syntax embedded in the inbox name"
  done
  # An interactive-style zsh with the line fed on stdin, the closest portable
  # stand-in for a dead pane's login shell reading typed keystrokes.
  if command -v zsh >/dev/null 2>&1; then
    out=$(cd "$state" && printf '%s\n' "$doorbell" | FM_TASK_INBOX="$state/$task.inbox" zsh -s 2>&1) \
      || fail "zsh reading the hostile-path doorbell from stdin failed: $out"
    [ -z "$out" ] || fail "zsh printed while reading the hostile-path doorbell: $out"
    [ ! -e "$marker" ] || fail "zsh executed shell syntax from the stdin doorbell"
  fi
  after=$(ls -R "$state/$task.inbox")
  [ "$before" = "$after" ] || fail "executing the doorbell changed the inbox:"$'\n'"$after"
  [ -f "$rec" ] || fail "executing the doorbell removed the unhandled record"
  pass "inbox: a hostile-name doorbell executes as a no-op in bare shells"
}

test_doorbell_rejects_terminal_controls() {
  local dir state task rec doorbell control label log marker rc
  dir="$TMP_ROOT/control-path"
  state="$dir/state"
  marker="$dir/marker"
  mkdir -p "$state"
  make_watch_stubs "$dir" >/dev/null
  for label in etx esc; do
    case "$label" in
      etx) control=$'\003' ;;
      esc) control=$'\033' ;;
    esac
    task="${control}touch marker; # $label"
    rec=$(inbox_lib "$state" fm_task_inbox_write "$state" "$task" "please continue")
    doorbell=
    rc=0
    doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec") || rc=$?
    [ "$rc" -ne 0 ] || fail "a $label inbox name should make doorbell construction fail"
    [ -z "$doorbell" ] || fail "a rejected $label inbox name emitted doorbell bytes"
    log="$dir/$label.send.log"; : > "$log"
    rc=0
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" \
      inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
    [ "$rc" = 2 ] || fail "a rejected $label inbox name should return send-failed status 2, got $rc"
    [ ! -s "$log" ] || fail "a $label inbox name reached send-keys:"$'\n'"$(cat "$log")"
    [ ! -e "$marker" ] || fail "a $label inbox name executed its crafted command"
    [ -f "$rec" ] || fail "rejecting a $label inbox name removed the durable record"
  done
  pass "inbox: terminal-control inbox names are rejected without typing"
}

# fm_task_inbox_ring against a backend whose agent classifies dead or missing:
# nothing is typed and the distinct return code lets callers route to recovery.
# An unreadable endpoint still rings, so a blind classifier never starves a
# live worker.
test_ring_skips_dead_agent() {
  local dir state rec log rc
  dir="$TMP_ROOT/ring-dead"
  state="$dir/state"
  mkdir -p "$state"
  make_watch_stubs "$dir" >/dev/null
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  log="$dir/send.log"; : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_AGENT=zsh \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 3 ] || fail "a dead agent should return 3 from the ring, got $rc"
  [ ! -s "$log" ] || fail "a dead pane was typed into:"$'\n'"$(cat "$log")"
  [ -f "$rec" ] || fail "skipping the ring must leave the durable record in place"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_MISSING=1 \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 3 ] || fail "a missing endpoint should return 3 from the ring, got $rc"
  [ ! -s "$log" ] || fail "a missing endpoint was typed into:"$'\n'"$(cat "$log")"
  [ -f "$rec" ] || fail "skipping a missing endpoint must leave the durable record in place"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_AGENT=claude \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 0 ] || fail "a live agent should still be rung, got $rc"
  grep -qF 'Firstmate instruction waiting' "$log" || fail "a live agent did not receive the doorbell"
  : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 0 ] || fail "an endpoint the classifier cannot see should still be rung, got $rc"
  grep -qF 'Firstmate instruction waiting' "$log" || fail "an unclassifiable endpoint did not receive the doorbell"
  pass "inbox: the ring skips dead or missing endpoints and still rings live or unclassifiable endpoints"
}

# A fake tmux whose pane is a Claude-style composer that keeps its content in
# FM_FAKE_COMPOSER: literal input appends to it, capture renders it wrapped
# between rules, and Enter submits it (logged as SUBMIT) unless
# FM_FAKE_DROP_ENTERS still holds a count of Enters to swallow.
make_composer_stub() {  # <dir>
  mkdir -p "$1/fakebin"
  cat > "$1/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ]; then
      printf '%s' "$1" >> "$FM_FAKE_COMPOSER"
    elif [ "${1:-}" = Enter ]; then
      drops=$(cat "$FM_FAKE_DROP_ENTERS" 2>/dev/null || echo 0)
      if [ "$drops" -gt 0 ]; then
        echo $((drops - 1)) > "$FM_FAKE_DROP_ENTERS"
      elif [ -s "$FM_FAKE_COMPOSER" ]; then
        printf 'SUBMIT: %s\n' "$(cat "$FM_FAKE_COMPOSER")" >> "$FM_SEND_LOG"
        : > "$FM_FAKE_COMPOSER"
      fi
    fi
    exit 0 ;;
  display-message)
    case "$*" in *cursor_y*) printf '2\n'; exit 0 ;; esac
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    rule=$(printf '─%.0s' $(seq 64))
    printf '● done\n%s\n' "$rule"
    if [ -s "$FM_FAKE_COMPOSER" ]; then
      fold -w 60 "$FM_FAKE_COMPOSER" | awk 'NR == 1 { print "❯ " $0; next } { print "  " $0 }'
    else
      printf '❯ \n'
    fi
    printf '%s\n  ? for shortcuts\n' "$rule"
    exit 0 ;;
  list-windows) printf 'fm-t1\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$1/fakebin/tmux"
}

# The stuck-doorbell deadlock: a doorbell whose Enter never landed sits in the
# composer, and a ring that skipped every pending composer blocked all later
# rings. Our own exact doorbell is submitted instead; any other pending text
# still skips untouched; and a lost Enter after typing gets one retry.
test_ring_submits_its_own_stuck_doorbell() {
  local dir state rec doorbell log composer drops rc other
  dir="$TMP_ROOT/ring-stuck"
  state="$dir/state"
  mkdir -p "$state"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"; drops="$dir/drops"
  ring() {
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_FAKE_DROP_ENTERS="$drops" inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1
  }

  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a composer holding our own stuck doorbell should be submitted, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the stuck doorbell should be submitted exactly once, not retyped:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "the stuck doorbell was left in the composer"

  : > "$log"; printf '%s' "$doorbell" > "$composer"; echo 1 > "$drops"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a stuck doorbell whose first Enter is lost should still report rung, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the retry Enter should submit the stuck doorbell once, not retype it:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "a lost Enter left the stuck doorbell unsubmitted"

  for other in 'a half-typed draft' "$doorbell and a draft"; do
    : > "$log"; printf '%s' "$other" > "$composer"
    rc=0; ring || rc=$?
    [ "$rc" = 1 ] || fail "other pending text should skip the ring, got rc $rc for: $other"
    [ ! -s "$log" ] || fail "other pending text was submitted:"$'\n'"$(cat "$log")"
    [ "$(cat "$composer")" = "$other" ] || fail "other pending text was changed: $(cat "$composer")"
  done

  : > "$log"; : > "$composer"; echo 1 > "$drops"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a ring whose first Enter is lost should still report rung, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the retry Enter should submit the doorbell once:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "a lost Enter left the doorbell unsubmitted"
  pass "inbox: the ring submits its own stuck doorbell, skips other pending text, and retries a lost Enter once on both paths"
}

test_idempotent_write_dedups_exact_body() {
  local state r1 r2 r3 r4 count text
  state="$TMP_ROOT/idem/state"; mkdir -p "$state"
  text=$'re-runnable steer\nsecond line'
  r1=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent write failed"
  [ "$r1" = "$state/t1.inbox/001.msg" ] || fail "first idempotent write should create 001.msg, got $r1"
  # Re-running the same enqueue (the safe recovery after an ambiguous remote
  # transport failure) lands on the SAME record, never a duplicate.
  r2=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent re-run failed"
  [ "$r2" = "$r1" ] || fail "an identical re-run should return the existing record, got $r2"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "an identical re-run must not enqueue a duplicate, found $count records"
  # A different body - two logical requests differ at least by their embedded
  # correlation token - still enqueues normally.
  r3=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'re-runnable steer\nsecond line changed') \
    || fail "idempotent write of a different body failed"
  [ "$r3" = "$state/t1.inbox/002.msg" ] || fail "a different body should enqueue a new record, got $r3"
  # A body the worker already acknowledged still dedups: the re-run reports
  # the handled record rather than re-delivering an instruction that was
  # already acted on.
  mv "$r1" "$state/t1.inbox/handled/"
  r4=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent re-run after the ack failed"
  [ "$r4" = "$state/t1.inbox/handled/001.msg" ] \
    || fail "a re-run of an acknowledged steer should land on the handled record, got $r4"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "a re-run of an acknowledged steer must not re-enqueue it, found $count unhandled records"
  pass "inbox: the idempotent enqueue dedups an exact re-run onto the same record, handled or not"
}

# Count expensive operations through the real public enqueue path, including
# subprocesses, rather than asserting how the prefilter is implemented.
counted_idempotent_write() {  # <state> <text> <delivery-mode> <log>
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1"
    for fn in fm_task_inbox_body fm_task_inbox_is_fire_and_forget; do
      eval "$(declare -f "$fn" | sed "1s/$fn/_original_$fn/")"
    done
    fm_task_inbox_body() {
      printf "body\n" >> "$operation_log"
      _original_fm_task_inbox_body "$@"
    }
    fm_task_inbox_is_fire_and_forget() {
      printf "mode\n" >> "$operation_log"
      _original_fm_task_inbox_is_fire_and_forget "$@"
    }
    cmp() {
      printf "cmp\n" >> "$operation_log"
      command cmp "$@"
    }
    operation_log=$5
    fm_task_inbox_write_idempotent "$2" t1 "$3" "$4"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$@"
}

test_idempotent_write_prefilters_history() {
  local state dir i dest mode location text rec result log kind count before after
  state="$TMP_ROOT/idem-scale/state"
  dir="$state/t1.inbox"
  mkdir -p "$dir/handled"
  # Most records have unrelated first lines, in both pending and handled history.
  for ((i=1; i<=1000; i++)); do
    dest="$dir"
    [ "$i" -le 500 ] || dest="$dir/handled"
    printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nunrelated %s\n' "$i" > "$dest/$i.msg"
  done
  text=$'-literal [.*] needle\nsecond line\n\n'
  for mode in '' fire-and-forget; do
    for location in pending handled; do
      rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text" "$mode")
      if [ "$location" = handled ]; then
        mv "$rec" "$dir/handled/"
        rec="$dir/handled/${rec##*/}"
      fi
      before=$(find "$dir" -name '*.msg' -exec cksum {} + | LC_ALL=C sort)
      log="$state/operations"
      : > "$log"
      result=$(counted_idempotent_write "$state" "$text" "$mode" "$log") \
        || fail "large-history retry failed ($mode/$location)"
      [ "$result" = "$rec" ] || fail "large-history retry returned $result instead of $rec"
      for kind in mode body cmp; do
        count=$(grep -cFx "$kind" "$log" || true)
        [ "$count" -le 4 ] || fail "unrelated history caused $count $kind operations"
      done
      after=$(find "$dir" -name '*.msg' -exec cksum {} + | LC_ALL=C sort)
      [ "$before" = "$after" ] || fail "retry changed or pruned durable history"
      # Keep each exact target unique while exercising both locations and modes.
      text="${text}next"$'\n'
    done
  done
  pass "inbox: unrelated pending and handled history avoids per-record parsing and comparison"
}

test_idempotent_write_prefilter_preserves_exact_bodies() {
  local state mode text rec result previous count
  state="$TMP_ROOT/idem-prefilter-bodies/state"
  mkdir -p "$state/t1.inbox/handled"
  # Legacy records include an empty body and an unterminated final line.
  printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\n' > "$state/t1.inbox/handled/001.msg"
  printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nlegacy\nunterminated' > "$state/t1.inbox/002.msg"
  result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 '')
  [ "$result" = "$state/t1.inbox/handled/001.msg" ] || fail "empty legacy retry did not dedup"
  result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'legacy\nunterminated')
  [ "$result" = "$state/t1.inbox/002.msg" ] || fail "unterminated legacy retry did not dedup"
  for text in '' $'\n' $'\nleading blank' 'same first line' $'same first line\ndifferent body' $'same first line\ndifferent body\n\n' '--' 'schema=fm-task-inbox.v1'; do
    previous=''
    for mode in '' fire-and-forget; do
      rec=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode") \
        || fail "exact-body fixture write failed"
      [ "$rec" != "$previous" ] || fail "different delivery modes collapsed"
      result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode")
      [ "$result" = "$rec" ] || fail "exact-body pending retry did not dedup"
      case "$rec" in
        */handled/*) ;;
        *) mv "$rec" "$state/t1.inbox/handled/" ;;
      esac
      previous="$state/t1.inbox/handled/${rec##*/}"
      result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode")
      [ "$result" = "$state/t1.inbox/handled/${rec##*/}" ] || fail "exact-body handled retry did not dedup"
    done
  done
  count=$(find "$state/t1.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 17 ] || fail "distinct bodies or modes collapsed: found $count records"
  pass "inbox: prefilter preserves multiline, blank, legacy and delivery-mode exact matching"
}

test_idempotent_write_prefilter_error_preserves_retry() {
  local state rec result
  state="$TMP_ROOT/idem-prefilter-error/state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 'retry after grep error')
  result=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    grep() {
      case "$1" in
        -lFx) return 2 ;;
        *) command grep "$@" ;;
      esac
    }
    fm_task_inbox_write_idempotent "$2" t1 "retry after grep error"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state") \
    || fail "prefilter error prevented a safe retry"
  [ "$result" = "$rec" ] || fail "prefilter error duplicated the request"
  pass "inbox: a prefilter error falls back without duplicating an exact retry"
}

test_idempotent_write_follows_ack_before_prefilter_open() {
  local state dir mode rec handled result text log before after count
  text=$'acknowledge before grep opens pending\nexact body\n\n'
  for mode in '' fire-and-forget; do
    state="$TMP_ROOT/idem-ack-before-grep-${mode:-ordinary}/state"
    dir="$state/t1.inbox"
    mkdir -p "$dir/handled"
    rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text" "$mode") \
      || fail "prefilter race fixture write failed"
    handled="$dir/handled/${rec##*/}"
    # Keep unrelated history in both directories so even a reversed scan has
    # real files to inspect. Compare record bytes independently of the ack move.
    inbox_lib "$state" fm_task_inbox_write "$state" t1 'unrelated pending' >/dev/null
    result=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 'unrelated handled')
    mv "$result" "$dir/handled/"
    before=$(find "$dir" -name '*.msg' -exec cksum {} + | awk '{print $1, $2}' | LC_ALL=C sort)
    log="$state/prefilter-order"
    result=$(FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      pending=$4
      inbox=${pending%/*}
      handled="$inbox/handled/${pending##*/}"
      log=$6
      grep() {
        [ "${1:-}" = -lFx ] || { command grep "$@"; return $?; }
        local arg location= saw_pending=0 rc=0
        for arg in "$@"; do
          case "${arg%/*}" in
            "$inbox") location=pending ;;
            "$inbox/handled") location=handled ;;
          esac
          [ "$arg" != "$pending" ] || saw_pending=1
        done
        printf "%s\n" "$location" >> "$log"
        if [ "$location" = pending ]; then
          # The actual grep argument list already contains the pending path,
          # but command grep has not opened it yet. Acknowledge at that boundary.
          [ "$saw_pending" = 1 ] && [ -f "$pending" ] && [ ! -e "$handled" ] || return 99
          mv "$pending" "$handled" || return 99
          printf "ack-before-open\n" >> "$log"
        fi
        command grep "$@" || rc=$?
        if [ "$location" = pending ] && [ "$rc" = 2 ] && [ ! -e "$pending" ] && [ -f "$handled" ]; then
          printf "pending-open-missed\n" >> "$log"
        fi
        return "$rc"
      }
      fm_task_inbox_write_idempotent "$2" t1 "$3" "$5"
    ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$text" "$rec" "$mode" "$log") \
      || fail "retry failed during acknowledgement before prefilter open ($mode)"
    [ "$(cat "$log")" = $'pending\nack-before-open\npending-open-missed\nhandled' ] \
      || fail "prefilter did not scan pending before handled across the ack boundary ($mode): $(cat "$log")"
    [ "$result" = "$handled" ] || fail "retry did not return the acknowledged record ($mode): $result"
    inbox_lib "$state" fm_task_inbox_body "$handled" > "$state/body"
    printf '%s' "$text" > "$state/expected-body"
    cmp -s "$state/expected-body" "$state/body" || fail "ack race changed the exact body ($mode)"
    count=$(find "$dir" -name '*.msg' | wc -l | tr -d ' ')
    [ "$count" = 3 ] || fail "ack race created or removed a record ($mode): $count"
    after=$(find "$dir" -name '*.msg' -exec cksum {} + | awk '{print $1, $2}' | LC_ALL=C sort)
    [ "$before" = "$after" ] || fail "ack race changed durable record history ($mode)"
  done
  pass "inbox: pending prefilter precedes handled and finds an ack before grep opens the record in both modes"
}

test_idempotent_write_follows_concurrent_ack() {
  local state rec result count text
  state="$TMP_ROOT/idem-ack-race/state"; mkdir -p "$state"
  text="acknowledge while dedup scans"
  rec=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "race fixture write failed"
  result=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    eval "$(declare -f fm_task_inbox_body | sed "1s/fm_task_inbox_body/_original_fm_task_inbox_body/")"
    fm_task_inbox_body() {
      candidate=$1
      case "$candidate" in
        */handled/*) ;;
        *) mv "$candidate" "${candidate%/*}/handled/" || return 1
           candidate="${candidate%/*}/handled/${candidate##*/}" ;;
      esac
      _original_fm_task_inbox_body "$candidate"
    }
    fm_task_inbox_write_idempotent "$2" t1 "$3"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$text") \
    || fail "idempotent enqueue failed while acknowledgement moved its candidate"
  [ "$result" = "$state/t1.inbox/handled/${rec##*/}" ] \
    || fail "dedup did not follow the concurrently acknowledged record: $result"
  count=$(find "$state/t1.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "acknowledgement racing dedup created a duplicate record"
  pass "inbox: idempotent enqueue follows a record concurrently moved to handled"
}

test_handled_mv_dedups_by_sequence() {
  local state r1 r2 oldest r3
  state="$TMP_ROOT/dedup/state"; mkdir -p "$state"
  r1=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "first")
  r2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "second")
  [ "$r2" = "$state/t1.inbox/002.msg" ] || fail "second record should be 002.msg, got $r2"
  oldest=$(inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1)
  [ "$oldest" = "$r1" ] || fail "oldest unhandled should be 001, got $oldest"
  mv "$r1" "$state/t1.inbox/handled/"
  oldest=$(inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1)
  [ "$oldest" = "$r2" ] || fail "after the ack mv the oldest should advance to 002, got $oldest"
  # Re-acking the same message is a no-op: the record is already retired and
  # nothing re-lists it as unhandled.
  mv "$state/t1.inbox/001.msg" "$state/t1.inbox/handled/" 2>/dev/null \
    && fail "a second mv of an acked record should find nothing to move"
  mv "$r2" "$state/t1.inbox/handled/"
  if inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1 >/dev/null; then
    fail "a fully handled inbox should report no unhandled record"
  fi
  # An acknowledged sequence is never reissued, so a message is processed at
  # most once per worker lifetime even if every doorbell is duplicated.
  r3=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "third")
  [ "$r3" = "$state/t1.inbox/003.msg" ] || fail "a handled sequence was reissued: $r3"
  pass "inbox: the handled mv is the idempotent ack and sequences are never reissued"
}

test_concurrent_writers_never_clobber() {
  local state i pids=() count
  state="$TMP_ROOT/race/state"; mkdir -p "$state"
  for i in 1 2 3 4 5 6; do
    inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer number $i" >/dev/null &
    pids+=($!)
  done
  for i in "${pids[@]}"; do
    wait "$i" || fail "a concurrent inbox write failed"
  done
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 6 ] || fail "6 concurrent writes should yield 6 records, got $count:"$'\n'"$(ls "$state/t1.inbox")"
  for i in 1 2 3 4 5 6; do
    grep -rqF "steer number $i" "$state/t1.inbox" \
      || fail "steer number $i was lost in the concurrent write race"
  done
  pass "inbox: concurrent writers serialize on the sequence lock and lose nothing"
}

test_writer_retries_after_a_vanished_lock_collision() {
  local state fakebin marker rec real_ln
  state="$TMP_ROOT/vanished-lock-race/state"
  fakebin="$TMP_ROOT/vanished-lock-race/fakebin"
  marker="$TMP_ROOT/vanished-lock-race/first-ln-failed"
  mkdir -p "$state" "$fakebin"
  real_ln=$(command -v ln)
  cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
set -u
if [ ! -e "$FM_FAKE_LN_MARKER" ]; then
  : > "$FM_FAKE_LN_MARKER"
  exit 1
fi
exec "$FM_REAL_LN" "$@"
SH
  chmod +x "$fakebin/ln"

  rec=$(PATH="$fakebin:$PATH" FM_REAL_LN="$real_ln" FM_FAKE_LN_MARKER="$marker" \
    inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer after collision") \
    || fail "a writer abandoned an acquisition whose competing lock had already vanished"
  [ -f "$rec" ] || fail "the retry after a vanished lock collision did not write its record"
  pass "inbox: a writer retries when a competing lock vanishes after its failed claim"
}

test_ladder_writes_ignore_vanished_inbox() {
  local state rec
  state="$TMP_ROOT/vanished/state"; mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "retired task")
  rm -rf "$state/t1.inbox"
  inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec" \
    || fail "ring bookkeeping should ignore a concurrently removed inbox"
  inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$rec" \
    || fail "escalation bookkeeping should ignore a concurrently removed inbox"
  [ ! -e "$state/t1.inbox" ] || fail "bookkeeping recreated a retired task inbox"
  pass "inbox: ladder bookkeeping ignores a concurrently removed inbox"
}

setup_watch_case() {  # <name> -> echoes case dir; state in <dir>/state
  local name=$1 dir
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/state"
  make_watch_stubs "$dir" >/dev/null
  fm_write_meta "$dir/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=grok"
  printf '%s\n' "$dir"
}

idle_capture() {  # <dir>
  printf '╭────╮\n│    │\n╰────╯\n' > "$1/idle.capture"
  printf '%s\n' "$1/idle.capture"
}

test_watcher_quiet_on_healthy_inbox() {
  local dir state out log pid
  dir=$(setup_watch_case healthy)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  mkdir -p "$state/t1.inbox/handled"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  sleep 4
  kill -0 "$pid" 2>/dev/null || fail "the watcher exited on a healthy empty inbox:"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ ! -s "$log" ] || fail "an empty inbox rang a doorbell:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] || fail "an empty inbox queued a wake:"$'\n'"$(cat "$state/.wake-queue")"
  pass "watcher: a healthy or empty inbox stays completely silent"
}

test_write_is_durable_and_exact
test_doorbell_is_a_shell_noop
test_doorbell_rejects_terminal_controls
test_ring_skips_dead_agent
test_ring_submits_its_own_stuck_doorbell
test_idempotent_write_dedups_exact_body
test_idempotent_write_prefilters_history
test_idempotent_write_prefilter_preserves_exact_bodies
test_idempotent_write_prefilter_error_preserves_retry
test_idempotent_write_follows_ack_before_prefilter_open
test_idempotent_write_follows_concurrent_ack
test_handled_mv_dedups_by_sequence
test_concurrent_writers_never_clobber
test_writer_retries_after_a_vanished_lock_collision
test_ladder_writes_ignore_vanished_inbox
test_watcher_quiet_on_healthy_inbox
