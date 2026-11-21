#!/usr/bin/env bash
# Behavior tests for bin/fm-stage.sh (stage fan-out and join).
#
# Drives fanout and join through argv against tests/fixtures/pipeline-policy.json
# in a temp home. The real fm-pipeline-policy.sh runs. Spawn and the brief writer
# are fakes through the FM_TEST_SEAM-gated FM_STAGE_SPAWN_BIN and FM_STAGE_BRIEF_BIN
# seams (the real fm-brief.sh takes seconds per lane; one case runs it), and
# blind.sh is a fake at the home's default data/blind-merge/blind.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TOOL="$ROOT/bin/fm-stage.sh"
FIXTURE="$ROOT/tests/fixtures/pipeline-policy.json"
TMP_ROOT=$(fm_test_tmproot fm-stage)

sha_of() {  # <file>
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

# new_case <name>: builds a home with the fixture policy, a fake spawn, a fake
# blind.sh, a question and an evidence pack. Sets HOME_DIR.
new_case() {
  local name=$1
  HOME_DIR="$TMP_ROOT/$name"
  mkdir -p "$HOME_DIR/config" "$HOME_DIR/data/blind-merge" "$HOME_DIR/state" "$HOME_DIR/project"
  cp "$FIXTURE" "$HOME_DIR/config/crew-dispatch.json"
  printf 'Which queue should the design use?\n' > "$HOME_DIR/question.md"
  printf 'EVIDENCE-LINE: the repo has one queue today.\n' > "$HOME_DIR/evidence.md"
  cat > "$HOME_DIR/fake-spawn" <<'SH'
#!/usr/bin/env bash
# Records one line per call. Fails when $FAKE_LOG_DIR/fail-role names the lane's role.
printf '%s\n' "$*" >> "$FAKE_LOG_DIR/spawn.log"
if [ -f "$FAKE_LOG_DIR/fail-role" ] && grep -q -- "--role $(cat "$FAKE_LOG_DIR/fail-role") " <<<"$* "; then
  echo "fake spawn: refusing" >&2
  exit 1
fi
mkdir -p "$FM_HOME/state"
printf 'window=fake\nkind=scout\n' > "$FM_HOME/state/$1.meta"
exit 0
SH
  cat > "$HOME_DIR/fake-brief" <<'SH'
#!/usr/bin/env bash
# Stand-in for fm-brief.sh <id> <repo> --scout: same placeholder lines, same refusal to overwrite.
brief="$FM_HOME/data/$1/brief.md"
[ -e "$brief" ] && { echo "error: $brief already exists" >&2; exit 1; }
mkdir -p "$FM_HOME/data/$1"
printf '# Task\n## Captain'"'"'s intent\n{TASK}\n\n## Firstmate spec\n{FIRSTMATE_SPEC}\n\n# Definition of done\nWrite your findings to `data/%s/report.md`.\n' "$1" > "$brief"
SH
  cat > "$HOME_DIR/data/blind-merge/blind.sh" <<'SH'
#!/usr/bin/env bash
# Fake N-input blind.sh: copies the inputs, in argument order, to report-A.md...
set -u
seed="" out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --seed) seed=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --*) shift ;;
    *) break ;;
  esac
done
[ -f "$FAKE_LOG_DIR/blind-fail" ] && { echo "blind: forced failure" >&2; exit 2; }
printf 'seed=%s count=%s\n' "$seed" "$#" >> "$FAKE_LOG_DIR/blind.log"
mkdir -p "$out"
i=0
for f in "$@"; do
  letter=$(printf "\\$(printf '%03o' $((65 + i)))")
  cp "$f" "$out/report-$letter.md"
  i=$((i + 1))
done
echo "wrote $i reports"
SH
  # blind.sh stays non-executable, as in the live home: fm-stage runs it through bash.
  chmod +x "$HOME_DIR/fake-spawn" "$HOME_DIR/fake-brief"
}

stage() {  # <subcommand and args...>; sets OUT and RC
  local brief_bin="$HOME_DIR/fake-brief"
  [ -z "${REAL_BRIEF:-}" ] || brief_bin="$ROOT/bin/fm-brief.sh"
  OUT=$(FM_HOME="$HOME_DIR" FM_STAGE_SPAWN_BIN="$HOME_DIR/fake-spawn" FAKE_LOG_DIR="$HOME_DIR" \
    FM_STAGE_BRIEF_BIN="$brief_bin" \
    FM_BRAIN_DIGEST_TIMEOUT=1 bash "$TOOL" "$@" 2>"$HOME_DIR/stderr")
  RC=$?
  ERR=$(cat "$HOME_DIR/stderr")
}

fanout() {  # <parent> <stage> [extra args...]
  local parent=$1 stg=$2
  shift 2
  stage fanout "$parent" "$stg" --project "$HOME_DIR/project" \
    --question "$HOME_DIR/question.md" --evidence "$HOME_DIR/evidence.md" "$@"
}

finish_child() {  # <child-id> [no-report]
  printf 'working [at=1]: started\ndone [at=2]: concluded\n' > "$HOME_DIR/state/$1.status"
  [ "${2:-}" = no-report ] && return 0
  mkdir -p "$HOME_DIR/data/$1"
  printf '# Report from %s\nBody of %s.\n' "$1" "$1" > "$HOME_DIR/data/$1/report.md"
}

# assert_spawn_flags <child-id> <flag value>...: the spawn call for <child-id>
# carries each flag with its value, in any order.
assert_spawn_flags() {
  local id=$1 line pair
  shift
  line=$(grep "^$id " "$HOME_DIR/spawn.log") || fail "no spawn call for $id"
  for pair in "$@"; do
    assert_contains " $line " " $pair " "$id spawn lacks $pair: $line"
  done
}

log_lines() {  # <log-file>
  if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi
}

spawn_count() { log_lines "$HOME_DIR/spawn.log"; }
blind_count() { log_lines "$HOME_DIR/blind.log"; }

test_fanout_spawns_each_required_role_with_the_stage_record() {
  new_case fanout-basic
  fanout par council
  expect_code 0 "$RC" "fanout should succeed: $ERR"
  assert_equals "par-architect-a
par-architect-b
par-doc-specialist" "$OUT" "fanout should print the child ids, required roles only"
  assert_equals 3 "$(spawn_count)" "one spawn per required role"
  assert_spawn_flags par-architect-a --scout "--harness claude" "--model claude-opus-5-5" "--effort high" \
    "--role architect-a" "--stage council" "--parent par" "--pipeline-mode full" "--attempt 1"
  assert_grep "--input-digest sha256:" "$HOME_DIR/spawn.log" "every spawn should carry the shared input digest"
  assert_spawn_flags par-architect-b "--harness claude" "--model claude-fable-5-2" "--effort high" "--role architect-b"
  assert_no_grep "debugger" "$HOME_DIR/spawn.log" "an optional role is off by default"
  local digests
  digests=$(sed 's/.*--input-digest //' "$HOME_DIR/spawn.log" | sort -u | wc -l | tr -d ' ')
  assert_equals 1 "$digests" "every lane gets the same input digest"
  pass "fanout spawns each required role with its profile and the same input digest"
}

test_fanout_writes_one_filled_brief_and_dispatch_record_per_lane() {
  new_case fanout-brief
  REAL_BRIEF=1 fanout par council
  expect_code 0 "$RC" "fanout should succeed: $ERR"
  local id brief
  for id in par-architect-a par-architect-b par-doc-specialist; do
    brief="$HOME_DIR/data/$id/brief.md"
    assert_present "$brief" "$id needs a brief"
    assert_grep "Which queue should the design use?" "$brief" "$id brief lacks the question"
    assert_grep "EVIDENCE-LINE: the repo has one queue today." "$brief" "$id brief lacks the evidence pack"
    assert_no_regex '^\{(TASK|FIRSTMATE_SPEC)\}$' "$brief" "$id brief still holds a placeholder"
    assert_grep "data/$id/report.md" "$brief" "$id brief names its report path"
    assert_absent "$HOME_DIR/data/$id/dispatch-resolution.json" "$id: fm-dispatch-resolve owns that record, fanout must not write it"
  done
  assert_no_grep "architect-a" "$HOME_DIR/data/par-architect-b/brief.md" "a lane brief never names another lane"
  pass "fanout writes one filled brief per lane and no dispatch record"
}

test_fanout_with_adds_an_optional_role() {
  new_case fanout-with
  fanout par council --with debugger
  expect_code 0 "$RC" "an optional role should be accepted: $ERR"
  assert_equals 4 "$(spawn_count)" "the optional role adds one lane"
  assert_spawn_flags par-debugger "--role debugger" "--effort xhigh"
  pass "fanout --with adds the stage's optional role with its profile"
}

test_fanout_with_a_repeated_role_counts_the_lane_once() {
  new_case fanout-with-repeat
  fanout par council --with debugger debugger --with debugger
  expect_code 0 "$RC" "a repeated optional role should be accepted: $ERR"
  assert_equals 4 "$(spawn_count)" "a repeated role spawns one lane"
  assert_equals 4 "$(jq '.roles | length' "$HOME_DIR/data/par/council/stage.json")" "stage.json lists each role once"
  finish_child par-architect-a
  finish_child par-architect-b
  finish_child par-doc-specialist
  finish_child par-debugger
  stage join par council
  expect_code 0 "$RC" "join should succeed: $ERR"
  assert_equals 4 "$(jq '.files | length' "$HOME_DIR/data/par/council/inputs.json")" "one blinded input per lane"
  assert_contains "$(cat "$HOME_DIR/blind.log")" "count=4" "blind.sh got each report once"
  pass "a role named twice in --with is one lane and one blinded input"
}

test_fanout_resume_accepts_the_same_optional_roles_in_another_order() {
  new_case fanout-with-order
  jq '.roles.inspector = .roles.debugger | .stages.council.optional += ["inspector"]' "$FIXTURE" > "$HOME_DIR/config/crew-dispatch.json"
  fanout par council --with debugger inspector
  expect_code 0 "$RC" "first fanout: $ERR"
  fanout par council --with inspector debugger
  expect_code 0 "$RC" "the same roles in another order should resume: $ERR"
  assert_equals 5 "$(spawn_count)" "no lane spawns twice"
  fanout par council --with debugger
  expect_code 2 "$RC" "a different role set is still refused"
  pass "a rerun with the same optional roles in another order is not a different role set"
}

test_fanout_rerun_is_a_no_op() {
  new_case fanout-rerun
  fanout par council
  expect_code 0 "$RC" "first fanout: $ERR"
  local first=$OUT
  fanout par council
  expect_code 0 "$RC" "rerun should succeed: $ERR"
  assert_equals "$first" "$OUT" "rerun prints the same child ids"
  assert_equals 3 "$(spawn_count)" "rerun must not spawn again"
  pass "a second fanout for the same parent, stage and attempt spawns nothing"
}

test_fanout_resumes_after_a_failed_spawn() {
  new_case fanout-resume
  printf 'architect-b\n' > "$HOME_DIR/fail-role"
  fanout par council
  expect_code 1 "$RC" "a failed spawn should fail the fanout"
  assert_contains "$ERR" "par-architect-b" "the failure should name the lane"
  rm -f "$HOME_DIR/fail-role"
  fanout par council
  expect_code 0 "$RC" "rerun should finish the stage: $ERR"
  assert_equals "par-architect-a
par-architect-b
par-doc-specialist" "$OUT" "all ids after the resume"
  assert_equals 1 "$(grep -c -- '--role architect-a ' "$HOME_DIR/spawn.log")" "the lane that already spawned is not spawned again"
  assert_equals 2 "$(grep -c -- '--role architect-b ' "$HOME_DIR/spawn.log")" "the failed lane is retried once"
  pass "a rerun after a failed spawn spawns only the missing lanes"
}

test_fanout_refuses_bad_input() {
  new_case fanout-bad
  fanout par nowhere
  expect_code 2 "$RC" "an unknown stage should be refused"
  assert_contains "$ERR" "nowhere" "refusal should name the stage"
  stage fanout par council --project "$HOME_DIR/project"
  expect_code 2 "$RC" "a missing --question should be refused"
  assert_contains "$ERR" "--question must name a readable file" "refusal should name --question"
  stage fanout par council --project "$HOME_DIR/project" --question "$HOME_DIR/absent.md"
  expect_code 2 "$RC" "an unreadable question should be refused"
  assert_contains "$ERR" "--question must name a readable file" "refusal should name --question"
  stage fanout 'bad/parent' council --project "$HOME_DIR/project" --question "$HOME_DIR/question.md"
  expect_code 2 "$RC" "a parent id with a slash should be refused"
  assert_contains "$ERR" "parent 'bad/parent'" "refusal should name the parent"
  stage fanout par council --project "$HOME_DIR/project" --question "$HOME_DIR/question.md" --attempt 0
  expect_code 2 "$RC" "attempt 0 should be refused"
  assert_contains "$ERR" "--attempt must be a positive integer" "refusal should name --attempt"
  fanout par council --with ghost
  expect_code 2 "$RC" "a role the stage does not list as optional should be refused"
  assert_contains "$ERR" "role 'ghost'" "refusal should name the role"
  fanout par council --with architect-a
  expect_code 2 "$RC" "a required role is not optional"
  assert_contains "$ERR" "role 'architect-a' is not an optional role" "refusal should name the role"
  assert_equals 0 "$(spawn_count)" "refusals spawn nothing"
  pass "fanout refuses an unknown stage, a bad parent, a missing question, a bad attempt and a non-optional --with role"
}

test_fanout_refuses_a_changed_question_for_the_same_attempt() {
  new_case fanout-changed
  fanout par council
  expect_code 0 "$RC" "first fanout: $ERR"
  printf 'A different question.\n' > "$HOME_DIR/question.md"
  fanout par council
  expect_code 2 "$RC" "lanes must share one question per attempt"
  assert_contains "$ERR" "attempt" "refusal should point at --attempt"
  assert_equals 3 "$(spawn_count)" "no new spawn"
  pass "fanout refuses a different question for an attempt that already fanned out"
}

test_fanout_digest_tells_the_question_from_the_evidence() {
  new_case fanout-digest
  fanout par council
  expect_code 0 "$RC" "first fanout: $ERR"
  cat "$HOME_DIR/question.md" "$HOME_DIR/evidence.md" > "$HOME_DIR/merged.md"
  stage fanout par council --project "$HOME_DIR/project" --question "$HOME_DIR/merged.md"
  expect_code 2 "$RC" "the same text moved into the question is a different input pack"
  assert_equals 3 "$(spawn_count)" "no new spawn"
  pass "the shared digest keeps the question and the evidence apart"
}

test_join_exits_3_until_every_child_is_done() {
  new_case join-wait
  fanout par council
  stage join par council
  expect_code 3 "$RC" "join with no lane done should exit 3"
  assert_contains "$OUT" "par-architect-a" "missing ids listed"
  assert_contains "$OUT" "par-architect-b" "missing ids listed"
  assert_contains "$OUT" "par-doc-specialist" "missing ids listed"
  assert_absent "$HOME_DIR/data/par/council/inputs.json" "no inputs.json before every lane is done"
  finish_child par-architect-a
  finish_child par-architect-b
  stage join par council
  expect_code 3 "$RC" "two of three done should still exit 3"
  assert_contains "$OUT" "par-doc-specialist" "the one missing lane is listed"
  assert_not_contains "$OUT" "par-architect-a" "a finished lane is not listed"
  finish_child par-doc-specialist no-report
  stage join par council
  expect_code 3 "$RC" "a done line without a report file is not done"
  assert_contains "$OUT" "par-doc-specialist" "the lane without a report is listed"
  assert_absent "$HOME_DIR/data/par/council/inputs.json" "still no inputs.json"
  assert_equals 0 "$(blind_count)" "blind.sh must not run before the join is complete"
  pass "join exits 3 and lists the missing lanes until each has a done line and a report"
}

test_join_ignores_a_lane_whose_last_status_is_not_done() {
  new_case join-reopened
  fanout par council
  finish_child par-architect-a
  finish_child par-architect-b
  finish_child par-doc-specialist
  printf 'working [at=3]: reopened\n' >> "$HOME_DIR/state/par-architect-b.status"
  stage join par council
  expect_code 3 "$RC" "a lane that went back to working is not done"
  assert_contains "$OUT" "par-architect-b" "reopened lane listed"
  pass "join reads the latest status line, so a reopened lane is not done"
}

test_join_writes_inputs_json_once_and_a_rerun_is_a_no_op() {
  new_case join-once
  fanout par council
  finish_child par-architect-a
  finish_child par-architect-b
  finish_child par-doc-specialist
  stage join par council
  expect_code 0 "$RC" "join with every lane done should exit 0: $ERR"
  local dir="$HOME_DIR/data/par/council" inputs
  inputs="$dir/inputs.json"
  assert_present "$inputs" "inputs.json written"
  assert_equals 3 "$(jq '.files | length' "$inputs")" "one entry per report"
  assert_equals par "$(jq -r .parent "$inputs")" "inputs.json parent"
  assert_equals council "$(jq -r .stage "$inputs")" "inputs.json stage"
  assert_equals 1 "$(jq -r .attempt "$inputs")" "inputs.json attempt"
  local name want
  for name in report-A.md report-B.md report-C.md; do
    assert_present "$dir/$name" "blinded $name written next to inputs.json"
    want=$(sha_of "$dir/$name")
    assert_equals "$want" "$(jq -r --arg n "$name" '.files[] | select(.name == $n) | .sha256' "$inputs")" "sha256 of $name"
  done
  assert_no_regex 'architect|doc-specialist|par-' "$inputs" "inputs.json must not name a lane or a role"
  assert_equals 1 "$(blind_count)" "blind.sh ran once"
  assert_contains "$(cat "$HOME_DIR/blind.log")" "seed=par/council/1 count=3" "blind.sh got one seed per parent, stage and attempt, and all three reports"
  local before
  before=$(cat "$inputs")
  stage join par council
  expect_code 0 "$RC" "rerun should exit 0: $ERR"
  assert_equals "$before" "$(cat "$inputs")" "rerun leaves inputs.json unchanged"
  assert_equals 1 "$(blind_count)" "rerun must not run blind.sh again"
  pass "join writes inputs.json once with the blinded files' sha256 and a rerun is a no-op"
}

test_join_failed_blinding_leaves_no_partial_output() {
  new_case join-blind-fail
  fanout par council
  finish_child par-architect-a
  finish_child par-architect-b
  finish_child par-doc-specialist
  : > "$HOME_DIR/blind-fail"
  stage join par council
  expect_code 1 "$RC" "a failed blinding should fail the join"
  assert_contains "$ERR" "blind" "failure should name blinding"
  assert_absent "$HOME_DIR/data/par/council/inputs.json" "no inputs.json after a failed blinding"
  assert_absent "$HOME_DIR/data/par/council/report-A.md" "no blinded report after a failed blinding"
  rm -f "$HOME_DIR/blind-fail"
  stage join par council
  expect_code 0 "$RC" "join should succeed once blinding works: $ERR"
  assert_present "$HOME_DIR/data/par/council/inputs.json" "inputs.json after the retry"
  pass "a failed blinding leaves no partial output and the join can be retried"
}

test_join_without_a_stage_record_is_refused() {
  new_case join-no-record
  stage join par council
  expect_code 2 "$RC" "join before fanout should be refused"
  assert_contains "$ERR" "fanout" "refusal should say to fan out first"
  pass "join before fanout is refused"
}

test_join_lists_a_lane_that_never_spawned() {
  new_case join-unspawned
  printf 'architect-b\n' > "$HOME_DIR/fail-role"
  fanout par council
  expect_code 1 "$RC" "fanout failed on one lane"
  finish_child par-architect-a
  finish_child par-doc-specialist
  stage join par council
  expect_code 3 "$RC" "a lane that never spawned is missing"
  assert_contains "$OUT" "architect-b" "the unspawned role is named"
  pass "join waits on a role whose lane never spawned"
}

test_join_without_blind_lists_the_reports_unblinded() {
  new_case join-unblinded
  jq '.stages.council.blind = false' "$FIXTURE" > "$HOME_DIR/config/crew-dispatch.json"
  fanout par council
  finish_child par-architect-a
  finish_child par-architect-b
  finish_child par-doc-specialist
  stage join par council
  expect_code 0 "$RC" "join should succeed: $ERR"
  assert_equals 0 "$(blind_count)" "a stage with blind off does not run blind.sh"
  assert_equals 3 "$(jq '.files | length' "$HOME_DIR/data/par/council/inputs.json")" "three entries"
  assert_equals "$(sha_of "$HOME_DIR/data/par-architect-a/report.md")" \
    "$(jq -r '.files[] | select(.name == "par-architect-a") | .sha256' "$HOME_DIR/data/par/council/inputs.json")" "sha256 of the raw report"
  pass "a stage with blind off records the raw reports and skips blind.sh"
}

test_attempt_two_uses_its_own_lanes_and_directory() {
  new_case attempt-two
  fanout par council
  expect_code 0 "$RC" "attempt 1: $ERR"
  fanout par council --attempt 2
  expect_code 0 "$RC" "attempt 2: $ERR"
  assert_equals "par-architect-a-a2
par-architect-b-a2
par-doc-specialist-a2" "$OUT" "attempt 2 ids carry an -a2 suffix"
  assert_equals 6 "$(spawn_count)" "attempt 2 spawns its own lanes"
  assert_spawn_flags par-architect-a-a2 --scout "--role architect-a" "--parent par" "--attempt 2"
  finish_child par-architect-a-a2
  finish_child par-architect-b-a2
  finish_child par-doc-specialist-a2
  stage join par council --attempt 2
  expect_code 0 "$RC" "join attempt 2: $ERR"
  assert_present "$HOME_DIR/data/par/council/attempt-2/inputs.json" "attempt 2 inputs.json"
  assert_equals 2 "$(jq -r .attempt "$HOME_DIR/data/par/council/attempt-2/inputs.json")" "attempt recorded"
  assert_absent "$HOME_DIR/data/par/council/inputs.json" "attempt 1 stays unjoined"
  assert_contains "$(cat "$HOME_DIR/blind.log")" "seed=par/council/2 count=3" "seed names the attempt"
  pass "attempt 2 runs its own lanes and writes inputs.json in its own directory"
}

fm_test_run \
  test_fanout_spawns_each_required_role_with_the_stage_record \
  test_fanout_writes_one_filled_brief_and_dispatch_record_per_lane \
  test_fanout_with_adds_an_optional_role \
  test_fanout_with_a_repeated_role_counts_the_lane_once \
  test_fanout_resume_accepts_the_same_optional_roles_in_another_order \
  test_fanout_rerun_is_a_no_op \
  test_fanout_resumes_after_a_failed_spawn \
  test_fanout_refuses_bad_input \
  test_fanout_refuses_a_changed_question_for_the_same_attempt \
  test_fanout_digest_tells_the_question_from_the_evidence \
  test_join_exits_3_until_every_child_is_done \
  test_join_ignores_a_lane_whose_last_status_is_not_done \
  test_join_writes_inputs_json_once_and_a_rerun_is_a_no_op \
  test_join_failed_blinding_leaves_no_partial_output \
  test_join_without_a_stage_record_is_refused \
  test_join_lists_a_lane_that_never_spawned \
  test_join_without_blind_lists_the_reports_unblinded \
  test_attempt_two_uses_its_own_lanes_and_directory
