#!/usr/bin/env bash
# Behavior tests for the worker error classifier (bin/fm-worker-error-lib.sh)
# and its watcher integration (bin/fm-watch.sh worker_error_tick). Fixtures live
# in tests/fixtures/worker-errors/<harness>.<class>.<name>.txt; the file name is
# the expectation. Time comes from FM_NOW and the episode state file, so no test
# sets a file time.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"
# shellcheck source=bin/fm-worker-error-lib.sh
. "$ROOT/bin/fm-worker-error-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-worker-error-tests)
FIXTURES="$ROOT/tests/fixtures/worker-errors"

test_every_fixture_is_classified_by_its_file_name() {
  local f base harness rest class got count=0
  for f in "$FIXTURES"/*.txt; do
    base=$(basename "$f" .txt)
    harness=${base%%.*}
    rest=${base#*.}
    class=${rest%%.*}
    got=$(fm_worker_error_class "$harness" "$f")
    [ "$got" = "$class" ] || fail "$base: expected $class, got $got"
    count=$((count + 1))
  done
  [ "$count" -gt 0 ] || fail "no fixtures found"
  pass "all $count fixtures classify as their file names say"
}

test_a_harness_scopes_its_permission_prompt() {
  [ "$(fm_worker_error_class claude "$FIXTURES/pi.permission_wait.bash.txt")" = none ] \
    || fail "a Claude pane was classified by the Pi permission prompt"
  [ "$(fm_worker_error_class pi "$FIXTURES/pi.permission_wait.bash.txt")" = permission_wait ] \
    || fail "a Pi pane did not classify its own permission prompt"
  pass "the permission prompt belongs to the harness that renders it"
}

test_an_unknown_harness_uses_the_generic_patterns() {
  [ "$(fm_worker_error_class futureharness "$FIXTURES/claude.transport.dns.txt")" = transport ] \
    || fail "the generic transport pattern did not apply to an unknown harness"
  pass "an unknown harness falls back to the generic patterns"
}

test_a_missing_or_empty_tail_is_none() {
  : > "$TMP_ROOT/empty.txt"
  [ "$(fm_worker_error_class claude "$TMP_ROOT/empty.txt")" = none ] || fail "an empty tail was not none"
  [ "$(fm_worker_error_class claude "$TMP_ROOT/absent.txt")" = none ] || fail "a missing tail was not none"
  pass "an empty or missing tail is none"
}

test_a_permission_line_names_the_prompt_tool_and_command() {
  local line
  line=$(fm_worker_error_line pi "$FIXTURES/pi.permission_wait.bash.txt")
  case "$line" in
    *"Permission Required"*"Tool: bash"*"Command: git push origin main"*) ;;
    *) fail "the prompt line did not name the tool and command: $line" ;;
  esac
  pass "the permission line names the prompt, tool and command"
}

test_a_repeated_retry_line_is_counted_once_per_identity() {
  local n
  n=$(fm_worker_error_repeat_count claude "$FIXTURES/claude.transport.repeated.txt")
  [ "$n" -ge 3 ] || fail "three identical error lines counted as $n"
  n=$(fm_worker_error_repeat_count claude "$FIXTURES/claude.transport.single.txt")
  [ "$n" -eq 1 ] || fail "one error line counted as $n"
  n=$(fm_worker_error_repeat_count claude "$FIXTURES/claude.none.healthy.txt")
  [ "$n" -eq 0 ] || fail "a healthy tail counted $n error lines"
  pass "repeat counting ignores retry counters and counts identical lines"
}

test_the_signature_ignores_digits() {
  local a b
  a=$(fm_worker_error_signature claude "$FIXTURES/claude.server.internal.txt")
  sed 's/500/502/' "$FIXTURES/claude.server.internal.txt" > "$TMP_ROOT/sig.txt"
  b=$(fm_worker_error_signature claude "$TMP_ROOT/sig.txt")
  [ -n "$a" ] || fail "no signature for a server error"
  [ "$a" = "$b" ] || fail "digits changed the signature: $a / $b"
  pass "the signature is stable across counters and status digits"
}

# --- watcher integration ----------------------------------------------------

WERR_T0=1800000000
WERR_NUDGE='Continue. The last model call failed with a transient API error. Resume the task where it stopped and do not repeat any step that already completed.'
WERR_NO_BUSY_LIMIT=999999

# One worker with <harness> <pane-file>. State file <state-body> is written as
# .werr-<key>. Env: backoff 60 180 600, FM_NOW=<now>.
werr_case() {  # <name> <harness> <command> <pane-fixture> <now> [state-body]
  local name=$1 harness=$2 command=$3 pane=$4 now=$5 body=${6:-} dir state fakebin window key
  dir=$(make_case "$name"); state="$dir/state"; fakebin="$dir/fakebin"
  window="test:fm-$name"
  cp "$pane" "$dir/pane.txt"
  mkdir -p "$dir/wt"
  printf 'window=%s\nkind=ship\nharness=%s\nbackend=tmux\nworktree=%s\n' \
    "$window" "$harness" "$dir/wt" > "$state/$name.meta"
  printf 'working: editing\n' > "$state/$name.status"
  printf '%s' "$(seen_sig "$state/$name.status")" > "$state/.seen-${name}_status"
  key=$(watch_window_key "$window")
  [ -z "$body" ] || printf '%s\n' "$body" > "$state/.werr-$key"
  export FM_NOW=$now FM_WORKER_ERROR_BACKOFF="60 180 600" FM_BUSY_TURN_MAX_SECS=$WERR_NO_BUSY_LIMIT
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · fake'
  export FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_FAKE_TMUX_CURRENT_COMMAND=$command
  WERR_DIR=$dir WERR_STATE=$state WERR_KEY=$key WERR_FAKEBIN=$fakebin WERR_TASK=$name WERR_WINDOW=$window
}

# Append status lines and re-prime the seen marker, so the watcher's signal scan
# does not wake on them and end the poll before the stale loop runs.
werr_status_append() {  # <line>...
  local statusf="$WERR_STATE/$WERR_TASK.status"
  printf '%s\n' "$@" >> "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$WERR_STATE/.seen-${WERR_TASK}_status"
}

werr_env_clear() {
  unset FM_NOW FM_WORKER_ERROR_BACKOFF FM_BUSY_TURN_MAX_SECS FM_FAKE_CREW_STATE \
    FM_FAKE_TMUX_WINDOW FM_FAKE_TMUX_CAPTURE FM_FAKE_TMUX_CURRENT_COMMAND FM_CONFIG_OVERRIDE
}

# Run the watcher for one full poll cycle, or until it exits with a wake.
werr_run() {
  local out="$WERR_DIR/watch.out" pid
  : > "$out"
  watch_bg "$WERR_STATE" "$WERR_FAKEBIN" "$out"
  pid=$!
  wait_poll_cycle "$WERR_STATE" "$pid" || true
  reap "$pid"
  ack_stopped_cycle "$WERR_STATE" || true
  WERR_OUT=$out
}

werr_records() {  # count of steering records for the task
  find "$WERR_STATE/$WERR_TASK.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' '
}

werr_field() {  # <field>
  sed -n "s/^$1=//p" "$WERR_STATE/.werr-$WERR_KEY" 2>/dev/null | tail -1
}

werr_state_body() {  # <class> <since> <nudges> <last> [blocked] [sig] [polls]
  printf 'class=%s\nsince=%s\nnudges=%s\nlast=%s\nblocked=%s\nsig=%s\npolls=%s' \
    "$1" "$2" "$3" "$4" "${5:-0}" "${6:-}" "${7:-0}"
}

test_the_first_sight_of_a_transport_error_starts_an_episode_without_a_nudge() {
  werr_case first-sight claude claude "$FIXTURES/claude.transport.dns.txt" "$WERR_T0"
  werr_run
  [ "$(werr_records)" -eq 0 ] || fail "a nudge went out on first sight"
  [ "$(werr_field class)" = transport ] || fail "no episode recorded: $(cat "$WERR_STATE/.werr-$WERR_KEY" 2>/dev/null)"
  [ "$(werr_field since)" = "$WERR_T0" ] || fail "episode start is not the injected clock"
  werr_env_clear
  pass "first sight of a transport error starts an episode and does not nudge"
}

test_a_transport_error_is_nudged_when_the_first_backoff_has_elapsed() {
  werr_case nudge-one claude claude "$FIXTURES/claude.transport.dns.txt" $((WERR_T0 + 60)) \
    "$(werr_state_body transport "$WERR_T0" 0 "$WERR_T0")"
  werr_run
  [ "$(werr_records)" -eq 1 ] || fail "no nudge after 60s: $(werr_records) records"
  [ "$(werr_field nudges)" = 1 ] || fail "nudge count not advanced: $(werr_field nudges)"
  [ "$(werr_field last)" = $((WERR_T0 + 60)) ] || fail "last action not recorded"
  [ "$(sed '1,/^--$/d' "$WERR_STATE/$WERR_TASK.inbox/"*.msg)" = "$WERR_NUDGE" ] || fail "the nudge text changed"
  werr_env_clear
  pass "a 60s old transport error gets one continue nudge"
}

test_a_transport_error_inside_the_backoff_is_not_nudged() {
  werr_case nudge-early claude claude "$FIXTURES/claude.transport.dns.txt" $((WERR_T0 + 59)) \
    "$(werr_state_body transport "$WERR_T0" 0 "$WERR_T0")"
  werr_run
  [ "$(werr_records)" -eq 0 ] || fail "nudged at 59s"
  werr_env_clear
  pass "a transport error 59s old is not nudged"
}

test_the_second_and_third_backoffs_are_180_and_600() {
  # <nudges done> <last action offset> <now offset> <expected records>
  local row n last now want nudges_at_end
  for row in "1 60 239 0" "1 60 240 1" "2 100 699 0" "2 100 700 1"; do
    read -r n last now want <<< "$row"
    werr_case "backoff-$n-$now" claude claude "$FIXTURES/claude.server.overloaded.txt" $((WERR_T0 + now)) \
      "$(werr_state_body server "$WERR_T0" "$n" $((WERR_T0 + last)))"
    werr_run
    [ "$(werr_records)" -eq "$want" ] || fail "nudge $((n + 1)) at +${now}s: expected $want records, got $(werr_records)"
    nudges_at_end=$(werr_field nudges)
    [ "$nudges_at_end" = $((n + want)) ] || fail "nudge count after +${now}s is $nudges_at_end"
    werr_env_clear
  done
  pass "server errors follow the 60, 180 and 600 second backoff"
}

test_an_exhausted_transport_episode_blocks_once_and_never_nudges_again() {
  local statusf
  werr_case exhausted claude claude "$FIXTURES/claude.transport.lost.txt" $((WERR_T0 + 2000)) \
    "$(werr_state_body transport "$WERR_T0" 3 $((WERR_T0 + 1000)))"
  werr_run
  statusf="$WERR_STATE/$WERR_TASK.status"
  grep -Eq '^blocked \[key=worker-transport\] \[at=[0-9]+\]: ' "$statusf" \
    || fail "no keyed blocked line: $(cat "$statusf")"
  [ "$(werr_records)" -eq 0 ] || fail "a fourth nudge went out"
  [ "$(werr_field blocked)" = 1 ] || fail "block not remembered"
  grep -F "stale: $WERR_WINDOW (worker transport:" "$WERR_OUT" >/dev/null || fail "the block did not wake firstmate: $(cat "$WERR_OUT")"
  werr_run
  [ "$(grep -c '^blocked ' "$statusf")" -eq 1 ] || fail "the block repeated"
  [ "$(werr_records)" -eq 0 ] || fail "a nudge followed the block"
  werr_env_clear
  pass "an exhausted transport episode blocks once and sends nothing more"
}

test_an_auth_error_blocks_at_once_naming_the_key() {
  local statusf
  werr_case auth claude claude "$FIXTURES/claude.auth.expired.txt" "$WERR_T0"
  werr_run
  statusf="$WERR_STATE/$WERR_TASK.status"
  grep -Eq '^blocked \[key=worker-auth\] \[at=[0-9]+\]: ' "$statusf" \
    || fail "no worker-auth blocked line: $(cat "$statusf")"
  [ "$(werr_records)" -eq 0 ] || fail "an auth error was nudged"
  werr_env_clear
  pass "an auth error blocks at once under the worker-auth key"
}

test_a_permission_prompt_blocks_naming_the_prompt() {
  local statusf
  werr_case perm pi pi "$FIXTURES/pi.permission_wait.bash.txt" "$WERR_T0"
  werr_run
  statusf="$WERR_STATE/$WERR_TASK.status"
  grep -Eq '^blocked \[key=worker-permission\] \[at=[0-9]+\]: .*Permission Required.*git push origin main' "$statusf" \
    || fail "no permission blocked line naming the prompt: $(cat "$statusf")"
  [ "$(werr_records)" -eq 0 ] || fail "a permission prompt was nudged"
  werr_env_clear
  pass "a permission prompt blocks and names the prompt and command"
}

test_a_rate_limit_is_classified_but_left_to_ordinary_triage() {
  local statusf
  werr_case ratelimit claude claude "$FIXTURES/claude.rate_limit.429.txt" $((WERR_T0 + 5000))
  werr_run
  statusf="$WERR_STATE/$WERR_TASK.status"
  [ "$(grep -c '^blocked ' "$statusf")" -eq 0 ] || fail "a rate limit was blocked"
  [ "$(werr_records)" -eq 0 ] || fail "a rate limit was nudged"
  [ ! -e "$WERR_STATE/.werr-$WERR_KEY" ] || fail "a rate limit opened an episode"
  werr_env_clear
  pass "a rate limit opens no episode and sends nothing"
}

test_a_clean_pane_clears_a_stale_episode() {
  werr_case cleared claude claude "$FIXTURES/claude.none.healthy.txt" $((WERR_T0 + 5000)) \
    "$(werr_state_body transport "$WERR_T0" 2 $((WERR_T0 + 100)) 1)"
  werr_run
  [ ! -e "$WERR_STATE/.werr-$WERR_KEY" ] || fail "episode survived a clean pane"
  [ "$(werr_records)" -eq 0 ] || fail "a clean pane was nudged"
  werr_env_clear
  pass "a clean pane clears the episode so a later error starts fresh"
}

test_a_worker_that_already_reported_a_blocker_is_not_nudged() {
  werr_case already-blocked claude claude "$FIXTURES/claude.transport.dns.txt" $((WERR_T0 + 60)) \
    "$(werr_state_body transport "$WERR_T0" 0 "$WERR_T0")"
  werr_status_append 'blocked [key=own-question] [at=1]: waiting on a call'
  werr_run
  [ "$(werr_records)" -eq 0 ] || fail "a worker with its own open blocker was nudged"
  werr_env_clear
  pass "a worker that already reported a blocker is not nudged"
}

# A grok pane renders busy when it shows the cancel hint, so these cases prove
# the busy verdict and the repeat override apart.
busy_pane() {  # <fixture> <out>
  { cat "$1"; printf 'working\nCtrl+c:cancel\n'; } > "$2"
}

test_a_busy_pane_with_one_error_line_still_counts_as_busy() {
  local pane="$TMP_ROOT/busy-single.txt"
  busy_pane "$FIXTURES/claude.transport.single.txt" "$pane"
  werr_case busy-single grok grok "$pane" $((WERR_T0 + 700)) \
    "$(werr_state_body transport "$WERR_T0" 0 "$WERR_T0")"
  werr_run
  [ "$(werr_records)" -eq 0 ] || fail "a busy pane with one error line was nudged"
  werr_env_clear
  pass "one error line on a busy pane does not stop it counting as busy"
}

test_a_repeated_retry_line_stops_a_busy_pane_counting_as_busy() {
  local pane="$TMP_ROOT/busy-repeated.txt"
  busy_pane "$FIXTURES/claude.transport.repeated.txt" "$pane"
  werr_case busy-repeated grok grok "$pane" $((WERR_T0 + 60)) \
    "$(werr_state_body transport "$WERR_T0" 0 "$WERR_T0")"
  werr_run
  [ "$(werr_records)" -eq 1 ] || fail "a repeated retry line on a busy pane was never nudged"
  werr_env_clear
  pass "a repeated identical retry line stops a busy pane counting as busy"
}

test_the_same_retry_signature_over_polls_stops_counting_as_busy() {
  local pane="$TMP_ROOT/busy-polls.txt" sig
  busy_pane "$FIXTURES/claude.transport.single.txt" "$pane"
  sig=$(fm_worker_error_signature grok "$pane")
  [ -n "$sig" ] || fail "no signature for the busy single pane"
  werr_case busy-polls grok grok "$pane" $((WERR_T0 + 60)) \
    "$(werr_state_body transport "$WERR_T0" 0 "$WERR_T0" 0 "$sig" 2)"
  werr_run
  [ "$(werr_records)" -eq 1 ] || fail "the same signature on three polls never stopped counting as busy"
  werr_env_clear
  pass "the same error signature over three polls stops counting as busy"
}

test_the_backoff_comes_from_the_policy_file_when_the_env_is_unset() {
  local cfg
  werr_case policy claude claude "$FIXTURES/claude.transport.dns.txt" $((WERR_T0 + 5)) \
    "$(werr_state_body transport "$WERR_T0" 0 "$WERR_T0")"
  unset FM_WORKER_ERROR_BACKOFF
  cfg="$WERR_DIR/config"
  mkdir -p "$cfg"
  printf '{"retry":{"transport":{"backoff_secs":[5,7],"then":"blocked"}}}\n' > "$cfg/crew-dispatch.json"
  export FM_CONFIG_OVERRIDE="$cfg"
  werr_run
  [ "$(werr_records)" -eq 1 ] || fail "the policy backoff of 5s did not nudge at 5s"
  werr_env_clear
  pass "the backoff comes from the retry policy when no override is set"
}

test_a_cleared_block_closes_its_keyed_blocked_line() {
  local statusf
  werr_case clear-resolves claude claude "$FIXTURES/claude.none.healthy.txt" $((WERR_T0 + 5000)) \
    "$(werr_state_body transport "$WERR_T0" 3 $((WERR_T0 + 100)) 1)"
  statusf="$WERR_STATE/$WERR_TASK.status"
  werr_status_append 'blocked [key=worker-transport] [at=1]: model API error persisted'
  werr_run
  grep -Eq '^resolved \[key=worker-transport\] \[at=[0-9]+\]: ' "$statusf" \
    || fail "the cleared block left its key open: $(cat "$statusf")"
  [ ! -e "$WERR_STATE/.werr-$WERR_KEY" ] || fail "episode survived the clear"
  werr_env_clear
  pass "a pane that recovers after a block closes the worker-transport key"
}

test_a_cleared_block_firstmate_already_closed_is_not_closed_twice() {
  local statusf
  werr_case clear-closed claude claude "$FIXTURES/claude.none.healthy.txt" $((WERR_T0 + 5000)) \
    "$(werr_state_body transport "$WERR_T0" 3 $((WERR_T0 + 100)) 1)"
  statusf="$WERR_STATE/$WERR_TASK.status"
  werr_status_append 'blocked [key=worker-transport] [at=1]: x' \
    'resolved [key=worker-transport] [at=2]: answered' 'working [at=3]: on it'
  werr_run
  [ "$(grep -c '^resolved ' "$statusf")" -eq 1 ] || fail "the key was closed twice: $(cat "$statusf")"
  werr_env_clear
  pass "a key firstmate already closed is not closed again"
}

test_an_auth_line_in_a_busy_pane_is_not_a_block() {
  local pane="$TMP_ROOT/busy-auth.txt"
  busy_pane "$FIXTURES/claude.auth.expired.txt" "$pane"
  werr_case busy-auth grok grok "$pane" "$WERR_T0"
  werr_run
  [ "$(grep -c '^blocked ' "$WERR_STATE/$WERR_TASK.status")" -eq 0 ] \
    || fail "a busy pane quoting an auth error was blocked"
  werr_env_clear
  pass "an auth error quoted in a busy pane does not block the worker"
}

test_a_new_error_class_closes_the_old_blocked_key_first() {
  local statusf
  werr_case class-change claude claude "$FIXTURES/claude.auth.expired.txt" $((WERR_T0 + 5000)) \
    "$(werr_state_body transport "$WERR_T0" 3 $((WERR_T0 + 100)) 1)"
  statusf="$WERR_STATE/$WERR_TASK.status"
  werr_status_append 'blocked [key=worker-transport] [at=1]: model API error persisted'
  werr_run
  grep -Eq '^resolved \[key=worker-transport\] ' "$statusf" || fail "the old key stayed open: $(cat "$statusf")"
  grep -Eq '^blocked \[key=worker-auth\] ' "$statusf" || fail "the new auth block is missing: $(cat "$statusf")"
  werr_env_clear
  pass "an error class change closes the old blocked key before opening the new one"
}

test_a_rate_limit_line_leaves_a_running_episode_alone() {
  werr_case ratelimit-keeps claude claude "$FIXTURES/claude.rate_limit.429.txt" $((WERR_T0 + 10))
  printf '%s\n' "$(werr_state_body transport "$WERR_T0" 1 $((WERR_T0 + 5)))" > "$WERR_STATE/.werr-$WERR_KEY"
  werr_run
  [ "$(werr_field nudges)" = 1 ] || fail "a rate limit line reset the running episode: $(cat "$WERR_STATE/.werr-$WERR_KEY" 2>/dev/null)"
  werr_env_clear
  pass "a rate limit line neither opens nor clears an episode"
}

test_a_scrolled_retry_loop_does_not_stop_a_busy_pane_counting_as_busy() {
  local pane="$TMP_ROOT/busy-scrolled.txt" n
  busy_pane "$FIXTURES/claude.transport.scrolled-repeated.txt" "$pane"
  n=$(fm_worker_error_repeat_count grok "$pane")
  [ "$n" -eq 0 ] || fail "old retry lines counted as a live loop: $n"
  [ -z "$(fm_worker_error_signature grok "$pane")" ] || fail "an old retry line gave a signature"
  werr_case busy-scrolled grok grok "$pane" $((WERR_T0 + 700)) \
    "$(werr_state_body transport "$WERR_T0" 0 "$WERR_T0" 0 'api error: connection lost mid-response' 5)"
  werr_run
  [ "$(werr_records)" -eq 0 ] || fail "a recovered busy worker was nudged"
  werr_env_clear
  pass "a recovered worker's old retry lines do not stop it counting as busy"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

fm_test_run \
  test_every_fixture_is_classified_by_its_file_name \
  test_a_harness_scopes_its_permission_prompt \
  test_an_unknown_harness_uses_the_generic_patterns \
  test_a_missing_or_empty_tail_is_none \
  test_a_permission_line_names_the_prompt_tool_and_command \
  test_a_repeated_retry_line_is_counted_once_per_identity \
  test_the_signature_ignores_digits \
  test_the_first_sight_of_a_transport_error_starts_an_episode_without_a_nudge \
  test_a_transport_error_is_nudged_when_the_first_backoff_has_elapsed \
  test_a_transport_error_inside_the_backoff_is_not_nudged \
  test_the_second_and_third_backoffs_are_180_and_600 \
  test_an_exhausted_transport_episode_blocks_once_and_never_nudges_again \
  test_an_auth_error_blocks_at_once_naming_the_key \
  test_a_permission_prompt_blocks_naming_the_prompt \
  test_a_rate_limit_is_classified_but_left_to_ordinary_triage \
  test_a_clean_pane_clears_a_stale_episode \
  test_a_worker_that_already_reported_a_blocker_is_not_nudged \
  test_a_busy_pane_with_one_error_line_still_counts_as_busy \
  test_a_repeated_retry_line_stops_a_busy_pane_counting_as_busy \
  test_the_same_retry_signature_over_polls_stops_counting_as_busy \
  test_the_backoff_comes_from_the_policy_file_when_the_env_is_unset \
  test_a_cleared_block_closes_its_keyed_blocked_line \
  test_a_cleared_block_firstmate_already_closed_is_not_closed_twice \
  test_an_auth_line_in_a_busy_pane_is_not_a_block \
  test_a_new_error_class_closes_the_old_blocked_key_first \
  test_a_rate_limit_line_leaves_a_running_episode_alone \
  test_a_scrolled_retry_loop_does_not_stop_a_busy_pane_counting_as_busy
