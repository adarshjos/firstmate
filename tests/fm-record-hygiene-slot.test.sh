#!/usr/bin/env bash
# Regression tests for claim-aware retirement of a duplicate worktree slot record.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-record-hygiene-slot)

make_case() {  # <name>
  local dir=$TMP_ROOT/$1 fakebin
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" "$dir/pool/1"
  fakebin=$(fm_fakebin "$dir")
  fm_git_init_commit "$dir/project"
  git -C "$dir/project" worktree add -q --detach "$dir/pool/1/project"
  ln -s "pool/1/project" "$dir/worktree"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' \
    "$dir/pool/1/project" > "$dir/pool/treehouse-state.json"
  : > "$dir/worktree/sentinel"
  : > "$dir/runtime.log"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf 'tmux' >> "${FM_RUNTIME_LOG:?}"
printf ' <%s>' "$@" >> "${FM_RUNTIME_LOG:?}"
printf '\n' >> "${FM_RUNTIME_LOG:?}"
exit 0
SH
  sed 's/^printf .tmux./printf '"'"'treehouse'"'"'/' "$fakebin/tmux" > "$fakebin/treehouse"
  chmod +x "$fakebin/tmux" "$fakebin/treehouse"
  printf '%s\n' "$dir"
}

write_record() {  # <case> <task-id> [extra meta lines...]
  local dir=$1 id=$2
  shift 2
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout" "$@"
  echo "working [at=1]: started" > "$dir/home/state/$id.status"
}

claim_slot() {  # <case> <task-id>
  printf 'task=%s\nhome=%s\n' "$2" "$1/home" > "$1/pool/1/.fm-slot-owner"
}

retire() {  # <case> <holder-id>; runs the library function in a subshell
  local dir=$1 holder=$2
  (
    set +e
    # shellcheck source=bin/fm-backend.sh
    . "$ROOT/bin/fm-backend.sh"
    # shellcheck source=bin/fm-wake-lib.sh
    . "$ROOT/bin/fm-wake-lib.sh"
    # shellcheck source=bin/fm-record-hygiene-lib.sh
    . "$ROOT/bin/fm-record-hygiene-lib.sh"
    record_hygiene_retire_duplicate_slot "$dir/pool/1/project" "$holder" \
      "$dir/home/state" "$dir/home/data"
  )
}

run_teardown() {  # <case> <id>
  local dir=$1 id=$2
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" "$id" --force
}

test_claim_holder_keeps_its_record_and_sibling_retires() {
  local dir rc=0

  dir=$(make_case claim-holder)
  write_record "$dir" task-x
  write_record "$dir" task-y
  claim_slot "$dir" task-x

  retire "$dir" task-x 2> "$dir/stderr" || rc=$?
  [ "$rc" -eq 0 ] || fail "retiring the sibling of the claim holder failed ($rc): $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/task-y.meta" "the sibling that does not hold the claim kept its record"
  assert_present "$dir/home/data/task-y/retired-slot.meta" "the retired record was not kept as evidence"
  assert_contains "$(cat "$dir/home/data/task-y/retired-slot.meta")" "endpoint_task_id=task-y" \
    "the kept evidence is not the sibling's record"
  assert_present "$dir/home/state/task-x.meta" "the claim holder lost its record"
  assert_present "$dir/home/state/task-x.status" "the claim holder lost its status log"
  assert_present "$dir/pool/1/.fm-slot-owner" "retirement dropped the slot claim"
  assert_present "$dir/worktree/sentinel" "retirement touched the slot's copy"
  assert_contains "$(cat "$dir/stderr")" "task-y" "the warning does not name the retired sibling"
  pass "record hygiene: the sibling of the claim holder retires and the holder is untouched"
}

test_unproved_slot_retires_nothing() {
  local dir rc
  dir=$(make_case claim-unproved)
  write_record "$dir" task-x
  write_record "$dir" task-y

  claim_slot "$dir" task-z
  rc=0
  retire "$dir" task-x 2> "$dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "a claim naming a third task retired a sibling record"
  assert_not_contains "$(cat "$dir/stderr")" "retired to" "third-task claim: the library reported a retirement"
  assert_present "$dir/home/state/task-y.meta" "third-task claim: the sibling record was retired anyway"
  assert_present "$dir/home/state/task-x.meta" "third-task claim: the holder record was retired"

  printf 'garbage\n' > "$dir/pool/1/.fm-slot-owner"
  rc=0
  retire "$dir" task-x 2> "$dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "an unreadable claim retired a sibling record"
  assert_not_contains "$(cat "$dir/stderr")" "retired to" "unreadable claim: the library reported a retirement"
  assert_present "$dir/home/state/task-y.meta" "unreadable claim: the sibling record was retired anyway"
  pass "record hygiene: a foreign or unreadable claim retires nothing"
}

test_secondmate_sibling_is_never_retired() {
  local dir rc=0

  dir=$(make_case secondmate-sibling)
  write_record "$dir" task-x
  fm_write_meta "$dir/home/state/mate-y.meta" \
    "window=firstmate:fm-mate-y" "endpoint_task_id=mate-y" \
    "home=$dir/worktree" "project=$dir/project" "kind=secondmate"
  claim_slot "$dir" task-x
  retire "$dir" task-x 2> "$dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "a secondmate home record was retired as a duplicate slot record"
  assert_not_contains "$(cat "$dir/stderr")" "retired to" "the library reported retiring a secondmate record"
  assert_present "$dir/home/state/mate-y.meta" "the secondmate record was moved"
  pass "record hygiene: a secondmate record naming the slot is never retired"
}

test_teardown_of_claim_holder_retires_sibling_then_returns_slot() {
  local dir rc=0

  dir=$(make_case teardown-holder)
  write_record "$dir" task-x
  write_record "$dir" task-y
  claim_slot "$dir" task-x

  run_teardown "$dir" task-x > "$dir/stdout" 2> "$dir/stderr" || rc=$?
  [ "$rc" -eq 0 ] || fail "teardown of the claim holder was refused by a stale sibling: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/task-x.meta" "the claim holder's teardown left its record"
  assert_absent "$dir/home/state/task-y.meta" "the stale sibling kept its record"
  assert_present "$dir/home/data/task-y/retired-slot.meta" "the stale sibling's record was not kept"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "the claim holder's slot was not returned: $(cat "$dir/runtime.log")"
  pass "fm-teardown: the claim holder retires a stale sibling and returns its slot"
}

test_teardown_without_claim_still_refuses_duplicate() {
  local dir rc=0

  dir=$(make_case teardown-no-claim)
  write_record "$dir" task-x
  write_record "$dir" task-y

  run_teardown "$dir" task-x > "$dir/stdout" 2> "$dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown returned a slot two records name and no claim settles"
  assert_present "$dir/home/state/task-y.meta" "the sibling record was retired without a claim"
  assert_present "$dir/home/state/task-x.meta" "the refused record changed"
  assert_present "$dir/worktree/sentinel" "the slot's copy changed before the refusal"
  [ ! -s "$dir/runtime.log" ] || fail "a runtime command ran before the refusal: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "task-y" "the refusal does not name the other task"
  pass "fm-teardown: two records and no claim still refuse"
}

test_teardown_keeps_refusing_a_sibling_in_another_home() {
  local dir second_home rc=0

  dir=$(make_case teardown-other-home)
  second_home=$dir/second-home
  mkdir -p "$second_home/state" "$second_home/data"
  printf '%s\n' "- mate - fixture (home: $second_home; scope: test; projects: project; added 2026-01-01)" \
    > "$dir/home/data/secondmates.md"
  write_record "$dir" task-x
  fm_write_meta "$second_home/state/task-y.meta" \
    "window=firstmate:fm-task-y" "endpoint_task_id=task-y" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_slot "$dir" task-x

  run_teardown "$dir" task-x > "$dir/stdout" 2> "$dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown returned a slot a record in another home names"
  assert_present "$second_home/state/task-y.meta" "a record in another home was retired"
  assert_present "$dir/home/state/task-x.meta" "the refused record changed"
  assert_present "$dir/worktree/sentinel" "the slot's copy changed before the refusal"
  [ ! -s "$dir/runtime.log" ] || fail "a runtime command ran before the refusal: $(cat "$dir/runtime.log")"
  pass "fm-teardown: a sibling record in another home is never retired"
}

fm_test_run \
  test_claim_holder_keeps_its_record_and_sibling_retires \
  test_unproved_slot_retires_nothing \
  test_secondmate_sibling_is_never_retired \
  test_teardown_of_claim_holder_retires_sibling_then_returns_slot \
  test_teardown_without_claim_still_refuses_duplicate \
  test_teardown_keeps_refusing_a_sibling_in_another_home
