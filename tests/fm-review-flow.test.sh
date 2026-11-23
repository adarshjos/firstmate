#!/usr/bin/env bash
# Behavior tests for bin/fm-review-flow.sh.
#
# Each test builds a git repo on a task branch, a scratch FM_HOME, and fake
# review scripts (FM_REVIEW_SH, FM_REVIEW_PI_SH, FM_REVIEW_PI_CHECK_SH) that
# count their runs and copy canned output. The real PR-Agent, Pi and the
# gateway are never reached.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

FLOW="$ROOT/bin/fm-review-flow.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-flow)
ID=t1
export FM_REVIEW_POLL_SECS=1

# new_world <name> <changed-path> [policy-json]: repo on branch fm/t1 with one
# committed change, FM_HOME with a meta and policy, and the fake review scripts.
new_world() {
  local f name=$1 changed=$2 policy=${3:-'{"review":{"simplify_min_lines":0,"pr_agent_max_rounds":2,"safety_paths":["lib/"],"high_risk_paths":["bin/","lib/"]}}'}
  W="$TMP_ROOT/$name"
  REPO="$W/repo"
  FM_HOME="$W/home"
  FAKE_DIR="$W/fake"
  mkdir -p "$FM_HOME/data" "$FM_HOME/state" "$FM_HOME/config" "$FAKE_DIR"
  fm_git_identity
  fm_git_init_commit "$REPO"
  for f in ${MAIN_FILES:-}; do
    mkdir -p "$REPO/$(dirname "$f")"
    # shellcheck disable=SC2016  # $FAKE_DIR expands when the test file runs
    printf '#!/usr/bin/env bash\necho %s >> "$FAKE_DIR/ran"\n' "$(basename "$f")" > "$REPO/$f"
  done
  [ -z "${MAIN_FILES:-}" ] || { git -C "$REPO" add -A && git -C "$REPO" commit -qm "test files on main"; }
  git -C "$REPO" checkout -q -b "fm/$ID"
  mkdir -p "$REPO/$(dirname "$changed")"
  printf 'one\n' > "$REPO/$changed"
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm "change $changed"
  printf '%s\n' "$policy" > "$FM_HOME/config/crew-dispatch.json"
  fm_write_meta "$FM_HOME/state/$ID.meta" "project=$REPO" "test_command=true"
  cat > "$W/review.sh" <<'EOF'
#!/usr/bin/env bash
d=$FAKE_DIR
n=$(( $(cat "$d/review.count" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$d/review.count"
[ ! -f "$d/review.out" ] || cat "$d/review.out"
rc=$(cat "$d/review.rc" 2>/dev/null || echo 0)
[ "$rc" = 0 ] || exit "$rc"
mkdir -p "$FM_HOME/data/$1"
f="$d/improve-$n.md"; [ -f "$f" ] || f="$d/improve.md"
cp "$f" "$FM_HOME/data/$1/pr-agent-improve.md"
f="$d/review-$n.md"; [ -f "$f" ] || f="$d/review.md"
cp "$f" "$FM_HOME/data/$1/pr-agent-review.md"
EOF
  cat > "$W/pi.sh" <<'EOF'
#!/usr/bin/env bash
d=$FAKE_DIR
echo $(( $(cat "$d/pi.count" 2>/dev/null || echo 0) + 1 )) > "$d/pi.count"
[ ! -f "$d/pi.out" ] || cat "$d/pi.out"
rc=$(cat "$d/pi.rc" 2>/dev/null || echo 0)
[ "$rc" = 0 ] || exit "$rc"
printf 'Reviewed head: %s\n\n## Findings\nNo findings.\n' "$(git rev-parse HEAD)" > "$FM_HOME/data/$1/pi-review.md"
EOF
  cat > "$W/pi-check.sh" <<'EOF'
#!/usr/bin/env bash
echo $(( $(cat "$FAKE_DIR/check.count" 2>/dev/null || echo 0) + 1 )) > "$FAKE_DIR/check.count"
[ ! -f "$FAKE_DIR/check.out" ] || cat "$FAKE_DIR/check.out"
exit "$(cat "$FAKE_DIR/check.rc" 2>/dev/null || echo 0)"
EOF
  chmod +x "$W/review.sh" "$W/pi.sh" "$W/pi-check.sh"
  printf '## PR Reviewer Guide\n\n### Recommended focus areas\n**Check the loop**\n\n' > "$FAKE_DIR/review.md"
  improve_with 'No code suggestions found'
  mkdir -p "$FM_HOME/data/$ID/review-flow"
}

# improve_with <path-or-text>: a path becomes one `### <path> [1-2]` suggestion.
improve_with() {
  case "$1" in
    */*) printf '# PR Code Suggestions\n\n### %s [1-2]\n\nfix it\n' "$1" > "$FAKE_DIR/improve.md" ;;
    *) printf '# PR Code Suggestions\n\n%s\n' "$1" > "$FAKE_DIR/improve.md" ;;
  esac
}

improve_with_round() {  # <n> <text>
  printf '# PR Code Suggestions\n\n%s\n' "$2" > "$FAKE_DIR/improve-$1.md"
}

commit_file() {  # <path> <content>
  mkdir -p "$REPO/$(dirname "$1")"
  printf '%s\n' "$2" > "$REPO/$1"
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm "add $1"
}

simplify_done() { printf 'no changes\n' > "$FM_HOME/data/$ID/review-flow/simplify.done"; }

# run_flow [flow args]: runs from the repo root; sets OUT and RC.
run_flow() {
  RC=0
  OUT=$( cd "$REPO" && FM_HOME="$FM_HOME" FAKE_DIR="$FAKE_DIR" \
    FM_REVIEW_SH="$W/review.sh" FM_REVIEW_PI_SH="$W/pi.sh" FM_REVIEW_PI_CHECK_SH="$W/pi-check.sh" \
    bash "$FLOW" "$@" "$ID" main 2>&1 ) || RC=$?
}

rec() { jq -r "$2" "$FM_HOME/data/$ID/review-flow/$1.json"; }
count() { cat "$FAKE_DIR/$1.count" 2>/dev/null || echo 0; }
FIXES=0
commit_fix() {
  FIXES=$((FIXES + 1))
  printf 'fix %s\n' "$FIXES" > "$REPO/fix.txt"
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm fix
}
expect_rc() {  # <name> <want>
  [ "$RC" -eq "$2" ] || fail "$1: expected exit $2, got $RC: $OUT"
}

test_small_diff_skips_simplify() {
  new_world simplify-small docs/a.md '{"review":{"simplify_min_lines":5}}'
  run_flow
  expect_rc "small diff" 0
  [ "$(rec simplify .status)" = skipped ] || fail "simplify should be skipped for a small diff"
  assert_contains "$(rec simplify .detail)" "1 changed lines"
  assert_contains "$(rec simplify .detail)" "review.simplify_min_lines 5"
  pass "a diff under review.simplify_min_lines skips simplify and continues"
}

test_large_diff_waits_for_simplify() {
  new_world simplify-large docs/a.md '{"review":{"simplify_min_lines":5}}'
  printf '1\n2\n3\n4\n5\n6\n' > "$REPO/docs/b.md"
  git -C "$REPO" add -A && git -C "$REPO" commit -qm "more lines"
  run_flow
  expect_rc "large diff" 3
  [ "$(rec simplify .status)" = waiting ] || fail "simplify should wait for a diff at the threshold"
  pass "a diff at review.simplify_min_lines still waits for the marker"
}

test_zero_threshold_always_runs_simplify() {
  new_world simplify-zero docs/a.md '{"review":{"simplify_min_lines":0}}'
  run_flow
  expect_rc "threshold 0" 3
  [ "$(rec simplify .status)" = waiting ] || fail "threshold 0 should always run simplify"
  pass "review.simplify_min_lines 0 always runs simplify"
}

test_default_threshold_skips_small_diff() {
  new_world simplify-default docs/a.md '{"review":{}}'
  run_flow
  expect_rc "default threshold" 0
  [ "$(rec simplify .status)" = skipped ] || fail "default threshold should skip a one-line diff"
  assert_contains "$(rec simplify .detail)" "review.simplify_min_lines 60"
  pass "the default threshold is 60 lines"
}

test_invalid_simplify_threshold_stops_the_flow() {
  new_world simplify-bad docs/a.md '{"review":{"simplify_min_lines":"many"}}'
  run_flow
  expect_rc "invalid threshold" 2
  assert_contains "$OUT" "simplify_min_lines"
  pass "an invalid review.simplify_min_lines stops the flow with exit 2"
}

test_simplify_waits_for_the_marker() {
  new_world simplify-wait docs/a.md
  run_flow
  expect_rc "no marker" 3
  assert_contains "$OUT" "code-simplifier"
  assert_contains "$OUT" "$FM_HOME/data/$ID/review-flow/simplify.done"
  [ "$(rec simplify .status)" = waiting ] || fail "simplify record should be waiting"
  [ ! -e "$FM_HOME/data/$ID/review-flow/tests.json" ] || fail "tests must not run before simplify"
  pass "simplify prints the instruction and exits 3 until the marker exists"
}

test_simplify_wait_option_polls() {
  new_world simplify-poll docs/a.md
  ( sleep 1; simplify_done ) &
  run_flow --wait 20
  wait
  expect_rc "marker arrives during --wait" 0
  [ "$(rec simplify .status)" = pass ] || fail "simplify should pass once the marker lands"
  pass "--wait polls for the marker"
}

test_failing_mapped_test_stops_the_flow() {
  new_world tests-fail bin/x.sh
  commit_file tests/x.test.sh 'exit 1'
  simplify_done
  run_flow
  expect_rc "failing mapped test" 1
  [ "$(rec tests .status)" = fail ] || fail "tests record should be fail"
  assert_contains "$(rec tests .detail)" "tests/x.test.sh"
  [ "$(count review)" = 0 ] || fail "PR-Agent must not run after a failing mapped test"
  pass "a failing mapped test records fail and stops before PR-Agent"
}

test_only_mapped_tests_run_during_iteration() {
  MAIN_FILES="tests/a.test.sh tests/b.test.sh tests/c.test.sh" new_world mapping bin/a.sh
  commit_file bin/c.sh 'echo c'
  commit_file bin/d.sh 'echo d'
  commit_file docs/n.md 'note'
  printf '%s\n' '{"review":{"test_map":{"bin/c.sh":["tests/b.test.sh"],"docs/":[]}}}' > "$FM_HOME/config/crew-dispatch.json"
  simplify_done
  run_flow
  expect_rc "mapped run" 0
  [ "$(sort "$FAKE_DIR/ran" | tr '\n' ' ')" = "a.test.sh b.test.sh " ] \
    || fail "expected a (convention) and b (override of bin/c.sh) only, ran: $(tr '\n' ' ' < "$FAKE_DIR/ran")"
  [ "$(rec tests .status)" = pass ] || fail "tests record should be pass"
  pass "iteration runs the convention-mapped and override-mapped tests, nothing else"
}

test_no_mapped_test_skips_the_stage() {
  new_world unmapped docs/a.md
  simplify_done
  run_flow
  expect_rc "no mapped test" 0
  [ "$(rec tests .status)" = skipped ] || fail "tests record should be skipped"
  pass "a diff with no mapped test skips the iteration stage"
}

test_full_tests_run_once_at_the_end() {
  new_world full docs/a.md
  # shellcheck disable=SC2016  # $FAKE_DIR expands when the flow runs the command
  fm_write_meta "$FM_HOME/state/$ID.meta" "project=$REPO" 'test_command=echo full >> "$FAKE_DIR/full.log"'
  improve_with bin/fm-thing.sh
  simplify_done
  run_flow
  expect_rc "round 1 waits for a fix" 3
  commit_fix
  improve_with 'No code suggestions found'
  run_flow
  expect_rc "finished" 0
  [ "$(wc -l < "$FAKE_DIR/full.log" | tr -d ' ')" = 1 ] || fail "the declared command should run once, at the end"
  [ "$(rec full-tests .status)" = pass ] || fail "full-tests record should be pass"
  run_flow
  [ "$(wc -l < "$FAKE_DIR/full.log" | tr -d ' ')" = 1 ] || fail "a rerun on the same head must not repeat the full run"
  pass "the declared test command runs once, after the reviews and before final"
}

test_failing_full_tests_block_the_final_record() {
  new_world full-fail docs/a.md
  fm_write_meta "$FM_HOME/state/$ID.meta" "project=$REPO" "test_command=false"
  simplify_done
  run_flow
  expect_rc "failing full run" 1
  [ "$(rec full-tests .status)" = fail ] || fail "full-tests record should be fail"
  [ ! -e "$FM_HOME/data/$ID/review-flow/final.json" ] || fail "no final record after a failing full run"
  pass "a failing full run records fail and writes no final record"
}

test_missing_test_command_fails() {
  new_world tests-none docs/a.md
  fm_write_meta "$FM_HOME/state/$ID.meta" "project=$REPO"
  simplify_done
  run_flow
  expect_rc "no test command" 1
  assert_contains "$(rec tests .detail)" "--test-cmd"
  run_flow --test-cmd true
  expect_rc "with --test-cmd" 0
  [ "$(rec full-tests .detail)" = true ] || fail "--test-cmd should be the full run command"
  pass "a task with no recorded test command fails early, and --test-cmd supplies one"
}

test_safe_findings_skip_round_two() {
  new_world safe docs/a.md
  improve_with docs/readme.md
  simplify_done
  run_flow
  expect_rc "safe-path finding" 0
  [ "$(count review)" = 1 ] || fail "a safe-path finding must not start round 2, ran $(count review)"
  [ "$(rec pr-agent .rounds)" = 1 ] || fail "pr-agent record should say 1 round"
  [ "$(rec pr-agent .status)" = pass ] || fail "pr-agent record should be pass"
  pass "findings outside the safety paths skip round 2"
}

test_bin_finding_runs_round_two() {
  new_world bin-round docs/a.md
  improve_with bin/fm-thing.sh
  improve_with_round 2 'No code suggestions found'
  simplify_done
  run_flow
  expect_rc "bin finding, no fix yet" 3
  assert_contains "$OUT" "bin/fm-thing.sh"
  [ "$(count review)" = 1 ] || fail "round 2 must wait for a fix commit"
  [ "$(rec pr-agent .status)" = waiting ] || fail "pr-agent record should wait for the fix"
  run_flow
  expect_rc "rerun with no new commit" 3
  [ "$(count review)" = 1 ] || fail "a rerun without a new commit must not run round 2"
  commit_fix
  run_flow
  expect_rc "after the fix commit" 0
  [ "$(count review)" = 2 ] || fail "round 2 should have run once, ran $(count review)"
  [ "$(rec pr-agent .rounds)" = 2 ] || fail "pr-agent record should say 2 rounds"
  pass "a bin/ finding requires a fix commit, then runs round 2"
}

test_policy_safety_path_runs_round_two() {
  new_world policy-safety docs/a.md
  improve_with lib/core.sh
  simplify_done
  run_flow
  expect_rc "finding under a policy safety path" 3
  [ "$(rec pr-agent .status)" = waiting ] || fail "pr-agent should wait for the fix"
  assert_contains "$OUT" lib/core.sh
  pass "a path listed in review.safety_paths also triggers round 2"
}

test_round_cap_holds() {
  new_world cap docs/a.md
  improve_with bin/fm-thing.sh
  simplify_done
  run_flow
  expect_rc "round 1" 3
  commit_fix
  run_flow
  expect_rc "round 2 still has a bin/ finding" 0
  [ "$(count review)" = 2 ] || fail "the cap is 2 rounds, ran $(count review)"
  [ "$(rec pr-agent .rounds)" = 2 ] || fail "record should say 2 rounds"
  assert_contains "$OUT" "pr_agent_max_rounds"
  assert_contains "$OUT" 'skip <path>: <reason>'
  [ "$(rec pr-agent .open_paths | tr -d '\n ')" = '["bin/fm-thing.sh"]' ] || fail "open_paths: $(rec pr-agent .open_paths)"
  assert_contains "$(rec final .ready_line)" "1 safety findings open"
  commit_fix
  run_flow
  expect_rc "rerun after the cap" 0
  [ "$(count review)" = 2 ] || fail "a rerun must not start a third round, ran $(count review)"
  pass "the round cap holds even when a safety finding remains"
}

test_cap_of_one_skips_round_two() {
  new_world cap-one docs/a.md '{"review":{"simplify_min_lines":0,"pr_agent_max_rounds":1}}'
  improve_with bin/fm-thing.sh
  simplify_done
  run_flow
  expect_rc "cap of 1" 0
  [ "$(count review)" = 1 ] || fail "cap 1 means one round, ran $(count review)"
  pass "pr_agent_max_rounds of 1 never runs round 2"
}

test_gateway_failure_is_skipped_and_continues() {
  new_world gateway lib/x.sh
  printf '1\n' > "$FAKE_DIR/review.rc"
  printf 'litellm.APIConnectionError: Connection error.\n' > "$FAKE_DIR/review.out"
  printf '1\n' > "$FAKE_DIR/pi.rc"
  printf 'review-pi.sh: pi failed: ECONNRESET\n' > "$FAKE_DIR/pi.out"
  simplify_done
  run_flow
  expect_rc "gateway down" 0
  [ "$(rec pr-agent .status)" = skipped-gateway-down ] || fail "pr-agent should record skipped-gateway-down"
  [ "$(rec pi-review .status)" = skipped-gateway-down ] || fail "pi-review should record skipped-gateway-down"
  [ "$(rec final .status)" = pass ] || fail "a gateway outage must not fail the flow"
  assert_contains "$(rec final .ready_line)" "skipped-gateway-down"
  pass "a gateway failure records skipped-gateway-down and the flow continues"
}

test_other_review_failure_fails() {
  new_world review-fail docs/a.md
  printf '2\n' > "$FAKE_DIR/review.rc"
  printf 'review.sh: the working tree is not clean. Commit your work first.\n' > "$FAKE_DIR/review.out"
  simplify_done
  run_flow
  expect_rc "precondition failure" 1
  [ "$(rec pr-agent .status)" = fail ] || fail "a non-gateway failure should record fail"
  pass "a review failure that is not a gateway outage fails the stage"
}

test_review_script_bugs_are_not_a_gateway_outage() {
  local text
  new_world not-gateway docs/a.md
  printf '2\n' > "$FAKE_DIR/review.rc"
  simplify_done
  for text in 'review.sh: line 502: jq: command not found' \
    'File "review.py", line 503, in main' \
    'fatal: bad revision HEAD~504' \
    'review.sh: commit 502abc has no network of history, connection list empty'; do
    printf '%s\n' "$text" > "$FAKE_DIR/review.out"
    run_flow
    expect_rc "a failure that only resembles an outage: $text" 1
    [ "$(rec pr-agent .status)" = fail ] || fail "pr-agent should record fail for: $text"
  done
  pass "a stray 5xx number or the word connection is a review failure, not a gateway outage"
}

test_round_cap_survives_a_failed_round() {
  new_world cap-fail docs/a.md
  improve_with bin/fm-thing.sh
  simplify_done
  run_flow
  expect_rc "round 1" 3
  commit_fix
  printf '2\n' > "$FAKE_DIR/review.rc"
  printf 'review.sh: the working tree is not clean\n' > "$FAKE_DIR/review.out"
  run_flow
  expect_rc "round 2 fails" 1
  [ "$(rec pr-agent .rounds)" = 1 ] || fail "a failed round must not count as finished"
  rm "$FAKE_DIR/review.rc" "$FAKE_DIR/review.out"
  run_flow
  expect_rc "round 2 reruns" 0
  [ "$(rec pr-agent .rounds)" = 2 ] || fail "the rerun should be round 2, record says $(rec pr-agent .rounds)"
  [ "$(count review)" = 3 ] || fail "expected round 1, the failed attempt and round 2, ran $(count review)"
  pass "a failed round does not reset the round count"
}

test_wait_polls_for_the_fix_commit() {
  new_world wait-fix docs/a.md
  improve_with bin/fm-thing.sh
  simplify_done
  run_flow
  expect_rc "round 1" 3
  ( sleep 1; commit_fix ) &
  run_flow --wait 20
  wait
  expect_rc "fix commit lands during --wait" 0
  [ "$(rec pr-agent .rounds)" = 2 ] || fail "round 2 should have run"
  pass "--wait polls for the fix commit on a waiting rerun"
}

test_zero_poll_interval_cannot_hang() {
  new_world zero-poll docs/a.md
  FM_REVIEW_POLL_SECS=0 run_flow --wait 1
  expect_rc "zero poll interval with no marker" 3
  pass "a zero poll interval still ends the wait"
}

test_pi_runs_only_for_high_risk_paths() {
  new_world pi-low docs/a.md
  simplify_done
  run_flow
  expect_rc "low-risk diff" 0
  [ "$(count pi)" = 0 ] || fail "Pi must not run for a docs-only diff"
  [ "$(rec pi-review .status)" = skipped ] || fail "pi-review should record skipped"
  new_world pi-high bin/x.sh
  simplify_done
  run_flow
  expect_rc "high-risk diff" 0
  [ "$(count pi)" = 1 ] || fail "Pi should run once for a bin/ diff, ran $(count pi)"
  [ "$(rec pi-review .status)" = pass ] || fail "pi-review should record pass"
  new_world pi-policy lib/x.sh
  simplify_done
  run_flow
  expect_rc "policy high-risk diff" 0
  [ "$(count pi)" = 1 ] || fail "Pi should honor review.high_risk_paths from the policy"
  pass "Pi runs only when the diff touches a high-risk path"
}

test_final_record_feeds_the_ready_line() {
  new_world final docs/a.md
  simplify_done
  run_flow
  expect_rc "clean flow" 0
  [ "$(rec final .status)" = pass ] || fail "final should pass"
  printf '%s\n' "$(rec final .ready_line)" | grep -qi 'simplifier' || fail "ready line lacks the simplifier result"
  printf '%s\n' "$(rec final .ready_line)" | grep -Eiq 'PR-Agent[^;]*[0-9]+ rounds?' || fail "ready line lacks the PR-Agent rounds"
  [ "$(rec final .head)" = "$(git -C "$REPO" rev-parse HEAD)" ] || fail "final should name the head"
  run_flow
  expect_rc "rerun after a finished flow" 0
  [ "$(count review)" = 1 ] || fail "a finished flow must not rerun PR-Agent, ran $(count review)"
  pass "the final record carries the ready line and a rerun repeats nothing"
}

test_focus_area_paths_come_from_text_not_urls() {
  new_world focus docs/a.md
  printf '## PR Reviewer Guide\n\n### Recommended focus areas\n**Check bin/x.sh handling** see https://h/bin/y.sh\n\n' > "$FAKE_DIR/review.md"
  simplify_done
  run_flow
  expect_rc "a focus-area path under bin/" 3
  printf '%s\n' "$OUT" | grep -qx '  - bin/x.sh' || fail "bin/x.sh should be a finding: $OUT"
  printf '%s\n' "$OUT" | grep -qx '  - bin/y.sh' && fail "a URL path must not be a finding"
  pass "findings take paths from the focus-area text and ignore URLs"
}

# shellcheck disable=SC2016  # $FAKE_DIR expands when the flow runs the test files
test_tests_that_set_file_times_never_run() {
  new_world file-times docs/a.md
  commit_file tests/t.test.sh '# touch -ct 200001010000 f
echo t >> "$FAKE_DIR/ran"'
  commit_file tests/h-helpers.sh '# utime helper'
  commit_file tests/u.test.sh '. "$(dirname "$0")/h-helpers.sh"
echo u >> "$FAKE_DIR/ran"'
  commit_file tests/ok.test.sh 'echo ok >> "$FAKE_DIR/ran"'
  simplify_done
  run_flow
  expect_rc "mapped files that set file times" 0
  [ "$(cat "$FAKE_DIR/ran")" = ok ] || fail "only ok.test.sh may run, ran: $(tr '\n' ' ' < "$FAKE_DIR/ran")"
  [ "$(rec tests .skipped_files)" = "tests/t.test.sh tests/u.test.sh" ] || fail "skipped_files: $(rec tests .skipped_files)"
  assert_contains "$(rec final .ready_line)" "set file times"
  pass "a mapped test that sets file times, itself or through a helper, is named and not run"
}

test_pr_agent_reviews_a_new_head_until_the_cap() {
  new_world new-head docs/a.md
  simplify_done
  run_flow
  expect_rc "round 1" 0
  commit_fix
  run_flow
  expect_rc "new head" 0
  [ "$(count review)" = 2 ] || fail "a new head under the cap should run round 2, ran $(count review)"
  [ "$(rec pr-agent .rounds)" = 2 ] || fail "record should say 2 rounds"
  commit_fix
  run_flow
  [ "$(count review)" = 2 ] || fail "the cap is 2 rounds, ran $(count review)"
  pass "a new head runs the next PR-Agent round until the cap"
}

test_pi_review_waits_for_the_answers() {
  new_world pi-answers bin/x.sh
  printf '1\n' > "$FAKE_DIR/check.rc"
  printf 'FAIL: finding 1 has no response\n' > "$FAKE_DIR/check.out"
  simplify_done
  run_flow
  expect_rc "findings unanswered" 3
  [ "$(rec pi-review .status)" = waiting ] || fail "pi-review should wait for the answers"
  assert_contains "$OUT" 'FAIL: finding 1 has no response'
  rm "$FAKE_DIR/check.rc" "$FAKE_DIR/check.out"
  run_flow
  expect_rc "answered" 0
  [ "$(count pi)" = 1 ] || fail "answering must not rerun the Pi review, ran $(count pi)"
  assert_contains "$(rec final .ready_line)" "Pi review: done"
  commit_fix
  run_flow
  [ "$(count pi)" = 2 ] || fail "a new head needs a new Pi review, ran $(count pi)"
  pass "the Pi stage waits for the answers and reruns the review only on a new head"
}

test_missing_policy_file_uses_defaults() {
  new_world defaults docs/a.md
  rm "$FM_HOME/config/crew-dispatch.json"
  improve_with bin/fm-thing.sh
  simplify_done
  run_flow
  expect_rc "no policy file, bin/ finding" 3
  [ "$(rec pr-agent .status)" = waiting ] || fail "pr-agent should wait for the fix"
  assert_contains "$OUT" bin/fm-thing.sh
  pass "without a policy file, bin/ is a safety path"
}

test_invalid_policy_stops_the_flow() {
  new_world bad-policy docs/a.md '{"review":{"pr_agent_max_rounds":0}}'
  simplify_done
  run_flow
  expect_rc "invalid policy" 2
  assert_contains "$OUT" "pr_agent_max_rounds"
  pass "an invalid policy file stops the flow with exit 2"
}

test_usage_errors() {
  RC=0
  OUT=$(bash "$FLOW" 2>&1) || RC=$?
  expect_rc "no arguments" 2
  OUT=$(bash "$FLOW" --help 2>&1) && RC=0 || RC=$?
  expect_rc "--help" 0
  pass "usage errors exit 2 and --help exits 0"
}

fm_test_run \
  test_small_diff_skips_simplify \
  test_large_diff_waits_for_simplify \
  test_zero_threshold_always_runs_simplify \
  test_default_threshold_skips_small_diff \
  test_invalid_simplify_threshold_stops_the_flow \
  test_simplify_waits_for_the_marker \
  test_simplify_wait_option_polls \
  test_failing_mapped_test_stops_the_flow \
  test_only_mapped_tests_run_during_iteration \
  test_no_mapped_test_skips_the_stage \
  test_full_tests_run_once_at_the_end \
  test_failing_full_tests_block_the_final_record \
  test_missing_test_command_fails \
  test_safe_findings_skip_round_two \
  test_bin_finding_runs_round_two \
  test_policy_safety_path_runs_round_two \
  test_round_cap_holds \
  test_cap_of_one_skips_round_two \
  test_gateway_failure_is_skipped_and_continues \
  test_other_review_failure_fails \
  test_review_script_bugs_are_not_a_gateway_outage \
  test_round_cap_survives_a_failed_round \
  test_wait_polls_for_the_fix_commit \
  test_zero_poll_interval_cannot_hang \
  test_pi_runs_only_for_high_risk_paths \
  test_final_record_feeds_the_ready_line \
  test_focus_area_paths_come_from_text_not_urls \
  test_tests_that_set_file_times_never_run \
  test_pr_agent_reviews_a_new_head_until_the_cap \
  test_pi_review_waits_for_the_answers \
  test_missing_policy_file_uses_defaults \
  test_invalid_policy_stops_the_flow \
  test_usage_errors
