#!/usr/bin/env bash
# tests/fm-wake-drain-outcome-backstop.test.sh - executable regressions for the
# main-drain backstop that recovers a captain-facing latest status event after
# its queue row disappeared without a newer supervision-branch outcome.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
OUTCOMES="$ROOT/bin/fm-branch-outcome.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-drain-outcome-backstop-tests)

# These regressions exercise the backstop on a home that does not run the
# supervision host, so its BRANCH OUTCOMES section stays out of the drain; the
# explicit off file pins that posture on every primary instead of reading the
# code root's config (bin/fm-supervision-engine-lib.sh owns the gate).
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

append_outcome() {  # <state> <task> <summary>
  FM_STATE_OVERRIDE="$1" "$OUTCOMES" append \
    --task "$2" --verdict captain --summary "$3" >/dev/null
}

backstop_body() {  # <drain-output>
  awk '
    /^STATUS OUTCOME BACKSTOP \(/ { in_section=1; next }
    in_section && /^(OPEN DECISIONS|RECORD DIVERGENCE|UNREAD STATUS|WAKE_ACK_REQUIRED)/ { exit }
    in_section { print }
  ' "$1"
}

test_drain_does_not_scan_append_only_outcome_history() {
  local dir state out i
  dir=$(make_case bounded-history)
  state="$dir/state"
  out="$dir/drain.out"

  printf 'done: covered before large history\n' > "$state/bounded-task.status"
  append_outcome "$state" bounded-task 'covered before large history'
  i=1
  while [ "$i" -le 20000 ]; do
    printf 'historical payload that the bounded drain must not parse %06d\n' "$i"
    i=$((i + 1))
  done >> "$state/branch-outcomes.jsonl"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "main drain failed with large append-only outcome history"
  [ ! -s "$out" ] \
    || fail "drain consulted malformed lifetime history instead of the bounded task index: $(cat "$out")"
  pass "drain cost and suppression are independent of append-only outcome history"
}

test_successful_backstop_is_idempotent_without_consuming_delayed_annotation() {
  local dir state first_out second_out signal_out
  dir=$(make_case idempotent-receipt)
  state="$dir/state"
  first_out="$dir/first.out"
  second_out="$dir/second.out"
  signal_out="$dir/signal.out"

  printf 'done: keyless completion awaiting recovery\n' > "$state/receipt-task.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$first_out" \
    || fail "first keyless backstop drain failed"
  grep -F 'receipt-task done: keyless completion awaiting recovery' "$first_out" >/dev/null \
    || fail "first drain did not surface the keyless completion: $(cat "$first_out")"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$second_out" \
    || fail "second keyless backstop drain failed"
  [ ! -s "$second_out" ] \
    || fail "a successful backstop presentation repeated unchanged: $(cat "$second_out")"

  append_wake "$state" signal receipt-task.status 'signal: receipt-task.status' \
    || fail "could not publish the delayed signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$signal_out" 2>/dev/null \
    || fail "delayed-signal drain failed"
  grep -F 'latest wake-EVENT observed at drain, not current state: receipt-task.status: done: keyless completion awaiting recovery' "$signal_out" >/dev/null \
    || fail "the backstop receipt consumed the delayed signal annotation: $(cat "$signal_out")"
  pass "backstop receipts prevent repeats without consuming delayed signal annotations"
}

test_output_failure_does_not_commit_the_backstop_receipt() {
  local dir state fakebin out retry_out real_cat
  dir=$(make_case output-failure)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/failed.out"
  retry_out="$dir/retry.out"
  real_cat=$(command -v cat)
  mkdir -p "$fakebin"

  printf 'done: retry after the output consumer fails\n' > "$state/output-task.status"
  cat > "$fakebin/cat" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  "$state"/.status-presentation.prepared.*) exit 1 ;;
esac
exec "$real_cat" "\$@"
SH
  chmod +x "$fakebin/cat"

  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "the top-level empty-queue drain changed its compatibility exit on an output failure"
  [ ! -s "$out" ] || fail "the failed output consumer received unexpected bytes: $(cat "$out")"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$retry_out" \
    || fail "backstop retry failed after the output consumer recovered"
  grep -F 'output-task done: retry after the output consumer fails' "$retry_out" >/dev/null \
    || fail "the output failure consumed the backstop receipt: $(cat "$retry_out")"
  pass "a failed output consumer leaves the backstop unacknowledged for retry"
}

test_receipt_commit_failure_repeats_the_already_presented_backstop() {
  local dir state fakebin out retry_out final_out real_mv
  dir=$(make_case receipt-commit-failure)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/failed.out"
  retry_out="$dir/retry.out"
  final_out="$dir/final.out"
  real_mv=$(command -v mv)
  mkdir -p "$fakebin"

  printf 'done: presentation precedes its durable receipt\n' > "$state/atomic-task.status"
  cat > "$fakebin/mv" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do last=\$arg; done
if [ "\${last:-}" = "$state/.status-presentation-cursor" ]; then exit 1; fi
exec "$real_mv" "\$@"
SH
  chmod +x "$fakebin/mv"

  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "the top-level empty-queue drain changed its compatibility exit on a receipt failure"
  grep -F 'atomic-task done: presentation precedes its durable receipt' "$out" >/dev/null \
    || fail "receipt failure prevented the prepared backstop presentation: $(cat "$out")"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$retry_out" \
    || fail "backstop retry failed after receipt storage recovered"
  grep -F 'atomic-task done: presentation precedes its durable receipt' "$retry_out" >/dev/null \
    || fail "the uncommitted backstop did not retry after storage recovered: $(cat "$retry_out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$final_out" \
    || fail "post-recovery idempotence drain failed"
  [ ! -s "$final_out" ] \
    || fail "the successfully committed retry repeated: $(cat "$final_out")"
  pass "receipt failure may repeat a presented backstop but cannot lose it"
}

test_rejected_decision_line_surfaces_once_through_backstop() {
  local dir state first_out second_out
  dir=$(make_case rejected-decision)
  state="$dir/state"
  first_out="$dir/first.out"
  second_out="$dir/second.out"

  printf 'blocked [key=bad/value]: credential missing\n' > "$state/rejected.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$first_out" \
    || fail "rejected-decision drain failed"
  grep -F 'rejected blocked [key=bad/value]: credential missing' "$first_out" >/dev/null \
    || fail "captain-facing rejected decision was lost: $(cat "$first_out")"
  if grep -F 'OPEN DECISIONS' "$first_out" >/dev/null; then
    fail "malformed decision key entered the open-decision fold: $(cat "$first_out")"
  fi
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$second_out" \
    || fail "second rejected-decision drain failed"
  [ ! -s "$second_out" ] \
    || fail "rejected decision backstop repeated unchanged: $(cat "$second_out")"
  pass "captain-facing decisions rejected by the fold surface once"
}

test_uncovered_event_surfaces_on_first_drain_without_index() {
  local dir state out body
  dir=$(make_case index-selfheal-uncovered)
  state="$dir/state"
  out="$dir/drain.out"

  printf 'done: uncovered completion with no index\n' > "$state/fresh.status"
  printf '%s\n' '{"seq":1,"epoch":1,"task":"other","wake":"","verdict":"captain","summary":"unrelated"}' \
    > "$state/branch-outcomes.jsonl"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "first drain failed for an uncovered status with no outcome index"
  grep -F 'STATUS OUTCOME BACKSTOP (' "$out" >/dev/null \
    || fail "first drain skipped the backstop instead of self-healing: $(cat "$out")"
  body=$(backstop_body "$out")
  case "$body" in *'fresh done: uncovered completion with no index'*) ;; *)
    fail "uncovered status did not surface after index self-heal: $body"
    ;;
  esac
  [ -f "$state/.branch-outcome-index-ready" ] \
    || fail "first drain did not publish the outcome-index ready marker"
  if grep -F 'Pi supervision' "$out" >/dev/null; then
    fail "uncovered self-heal drain mentioned Pi supervision: $(cat "$out")"
  fi
  pass "a fresh home with a status log and no index surfaces the backstop on its first drain"
}

test_malformed_outcome_store_fails_closed_without_pi_advice() {
  local dir state out
  dir=$(make_case index-selfheal-store-fault)
  state="$dir/state"
  out="$dir/drain.out"

  printf 'done: must not surface over a corrupt outcome store\n' > "$state/unsafe.status"
  printf 'not-json\n' > "$state/branch-outcomes.jsonl"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "drain failed closed incorrectly on a malformed outcome store"
  grep -F 'STATUS OUTCOME BACKSTOP SKIPPED:' "$out" >/dev/null \
    || fail "malformed store did not fail closed: $(cat "$out")"
  grep -F 'outcome store is unsafe' "$out" >/dev/null \
    || fail "store-fault skip lost its repair wording: $(cat "$out")"
  if grep -F 'Pi supervision' "$out" >/dev/null; then
    fail "store-fault skip still advised restarting Pi supervision: $(cat "$out")"
  fi
  grep -F 'unsafe done:' "$out" >/dev/null \
    && fail "malformed store still presented a backstop event: $(cat "$out")"
  [ ! -f "$state/.branch-outcome-index-ready" ] \
    || fail "a store fault published a ready marker"
  pass "a genuine outcome-store fault fails closed without Pi-specific restart advice"
}

test_held_lock_mode_rejects_an_unlocked_caller() {
  local dir state out
  dir=$(make_case index-selfheal-held-lock-guard)
  state="$dir/state"
  out="$dir/processed-init.out"

  printf '%s\n' '{"seq":1,"epoch":1,"task":"other","wake":"","verdict":"captain","summary":"unrelated"}' \
    > "$state/branch-outcomes.jsonl"

  if FM_STATE_OVERRIDE="$state" "$OUTCOMES" processed-init --held-lock > "$out" 2>&1; then
    fail "processed-init accepted --held-lock without parent lock ownership"
  fi
  [ ! -e "$state/.branch-outcomes-processed" ] \
    || fail "unowned held-lock mode mutated the processed marker"
  [ ! -e "$state/.branch-outcome-index-ready" ] \
    || fail "unowned held-lock mode published the outcome index"
  pass "held-lock initialization rejects callers outside the lock owner's process tree"
}

test_held_lock_mode_accepts_a_lock_owner_descendant() {
  local dir state
  dir=$(make_case index-selfheal-held-lock-descendant)
  state="$dir/state"

  printf '%s\n' '{"seq":1,"epoch":1,"task":"other","wake":"","verdict":"captain","summary":"unrelated"}' \
    > "$state/branch-outcomes.jsonl"

  FM_STATE_OVERRIDE="$state" bash -c '
    # shellcheck source=bin/fm-wake-lib.sh
    . "$1"
    fm_lock_acquire_wait "$STATE/.branch-outcomes.lock" || exit 1
    trap "fm_lock_release \"$STATE/.branch-outcomes.lock\"" EXIT
    sh -c '"'"'$1 processed-init --held-lock'"'"' _ "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$OUTCOMES" \
    || fail "processed-init rejected a descendant of the outcome lock owner"
  [ -f "$state/.branch-outcome-index-ready" ] \
    || fail "descendant held-lock initialization did not publish the outcome index"
  pass "held-lock initialization accepts a descendant of the outcome lock owner"
}

test_index_self_heal_runs_under_the_outcome_lock() {
  local dir state busy_out healed_out holder i
  dir=$(make_case index-selfheal-lock)
  state="$dir/state"
  busy_out="$dir/busy.out"
  healed_out="$dir/healed.out"

  printf 'done: uncovered while the outcome lock is contested\n' > "$state/locked.status"
  printf '%s\n' '{"seq":1,"epoch":1,"task":"other","wake":"","verdict":"captain","summary":"unrelated"}' \
    > "$state/branch-outcomes.jsonl"

  FM_STATE_OVERRIDE="$state" bash -c '
    # shellcheck source=bin/fm-wake-lib.sh
    . "$1"
    fm_lock_try_acquire "$STATE/.branch-outcomes.lock" || exit 1
    trap "fm_lock_release \"$STATE/.branch-outcomes.lock\"" EXIT
    sleep 30
  ' _ "$ROOT/bin/fm-wake-lib.sh" &
  holder=$!
  i=0
  while [ "$i" -lt 50 ]; do
    [ -e "$state/.branch-outcomes.lock" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$state/.branch-outcomes.lock" ] \
    || { kill "$holder" 2>/dev/null || true; fail "test lock holder did not publish the outcome lock"; }

  FM_STATUS_PRESENTATION_LOCK_TIMEOUT=1 FM_STATE_OVERRIDE="$state" "$DRAIN" > "$busy_out" \
    || fail "drain failed while the outcome lock was held"
  grep -F 'branch outcome history is busy' "$busy_out" >/dev/null \
    || fail "contested lock did not skip the backstop: $(cat "$busy_out")"
  [ ! -f "$state/.branch-outcome-index-ready" ] \
    || fail "self-heal published a ready marker without holding the outcome lock"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$healed_out" \
    || fail "drain failed after the outcome lock was released"
  grep -F 'locked done: uncovered while the outcome lock is contested' "$healed_out" >/dev/null \
    || fail "self-heal under the lock did not surface the uncovered event: $(cat "$healed_out")"
  [ -f "$state/.branch-outcome-index-ready" ] \
    || fail "self-heal under the lock did not publish the ready marker"
  pass "index self-heal runs only while the outcome lock is held"
}

test_overbound_routine_event_stays_silent() {
  local dir state out
  dir=$(make_case overbound-routine-event)
  state="$dir/state"
  out="$dir/drain.out"

  perl -e 'print "working: ", "x" x 70000, "\n"' > "$state/oversized.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "main drain failed for an over-bound routine event"
  [ ! -s "$out" ] \
    || fail "unclassifiable over-bound routine event was presented: $(cat "$out")"
  pass "an over-bound unclassifiable routine event stays silent"
}

test_drain_does_not_scan_append_only_outcome_history
test_successful_backstop_is_idempotent_without_consuming_delayed_annotation
test_output_failure_does_not_commit_the_backstop_receipt
test_receipt_commit_failure_repeats_the_already_presented_backstop
test_rejected_decision_line_surfaces_once_through_backstop
test_uncovered_event_surfaces_on_first_drain_without_index
test_malformed_outcome_store_fails_closed_without_pi_advice
test_held_lock_mode_rejects_an_unlocked_caller
test_held_lock_mode_accepts_a_lock_owner_descendant
test_index_self_heal_runs_under_the_outcome_lock
test_overbound_routine_event_stays_silent
