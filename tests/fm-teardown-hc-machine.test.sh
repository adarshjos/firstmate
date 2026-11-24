#!/usr/bin/env bash
# tests/fm-teardown-hc-machine.test.sh - teardown of a task whose terminal runs
# on an hc machine. A fake hc serves `file read` from a host home under the
# case directory and either replays a scripted `exec` result or runs the host's
# real bin/fm-teardown.sh in that home. No real machine or network is involved.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-hc-machine)
ID=task-m1
MACHINE=labhost
SESSION=fmtest

write_fakebin() {  # <dir>
  local fb=$1
  mkdir -p "$fb"
  cat > "$fb/hc" <<'SH'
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
  file)
    [ "${2:-}" = read ] || { printf '{}\n'; exit 0; }
    path=${5:-}
    case "$path" in "$D/host/"*) ;; *) echo "fake hc: path outside the host: $path" >&2; exit 1 ;; esac
    [ -f "$path" ] || { echo "fake hc: no such file: $path" >&2; exit 1; }
    cat "$path"
    ;;
  exec)
    shift
    cwd=.; envs=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --on|--timeout) shift 2 ;;
        --cwd) cwd=$2; shift 2 ;;
        --env) envs+=("$2"); shift 2 ;;
        -i) shift ;;
        --) shift; break ;;
        *) shift ;;
      esac
    done
    case "$(basename "$1")" in
      fm-teardown.sh)
        printf '%s\n' "$*" >> "$D/teardown-calls"
        if [ "$(cat "$D/exec.mode" 2>/dev/null)" = real ]; then
          shift
          cd "$cwd" || exit 1
          exec env ${envs[@]+"${envs[@]}"} FM_ROOT_OVERRIDE="$FAKE_HC_ROOT" "$FAKE_HC_ROOT/bin/fm-teardown.sh" "$@"
        fi
        cat "$D/exec.out" 2>/dev/null
        exit "$(cat "$D/exec.exit" 2>/dev/null || echo 0)"
        ;;
      *) printf '%s\n' "$*" >> "$D/other-calls"; exit 0 ;;
    esac
    ;;
  *) printf '{}\n' ;;
esac
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fb/treehouse" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fb/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []" ;;
  "pr view") echo "error: pull request not found" >&2; exit 1 ;;
esac
exit 0
SH
  cp "$fb/gh-axi" "$fb/gh"
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb"/*
}

# make_world <name> <kind>: a Mac home holding a machine record and a host home
# holding the worker's record, a project clone and a task worktree.
make_world() {
  local name=$1 kind=$2
  D="$TMP_ROOT/$name"
  HOME_DIR="$D/home"
  HOST="$D/host"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" \
    "$HOST/state" "$HOST/data/$ID" "$HOST/config"
  write_fakebin "$D/fakebin"
  : > "$D/log"
  printf 'machine=%s\nparent_tag=mac1\n' "$MACHINE" > "$HOST/.fm-worker-host"
  printf 'machine=%s projects=alpha host_home=%s\n' "$MACHINE" "$HOST" > "$HOME_DIR/config/hc-machines"
  printf 'manual\n' > "$HOME_DIR/config/backlog-backend"
  git init -q --bare "$D/origin.git"
  git -C "$D/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$D/origin.git" "$D/project" 2>/dev/null
  git -C "$D/project" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$D/project" push -q origin HEAD:main
  git -C "$D/project" remote set-head origin main 2>/dev/null || true
  git -C "$D/project" worktree add -q -b "fm/$ID" "$HOST/wt" main
  touch "$HOME_DIR/state/.last-watcher-beat" "$HOST/state/.last-watcher-beat"
  fm_write_meta "$HOST/state/$ID.meta" \
    "window=hostsess:fm-$ID" "endpoint_task_id=$ID" "worktree=$HOST/wt" \
    "project=$D/project" "kind=$kind" "mode=direct-PR"
  {
    printf 'kind=%s\nmode=direct-PR\nproject=alpha\nspawn_gen=m-test-1\nendpoint_task_id=%s\n' "$kind" "$ID"
    FM_HOME=$HOME_DIR bash -c '. "'"$ROOT"'/bin/fm-hc-machine-lib.sh"; fm_hcm_record_fields '"$SESSION $MACHINE t7 $HOST mac1 $HOST/wt"
  } > "$HOME_DIR/state/$ID.meta"
  printf 'working [at=1]: started\n' > "$HOME_DIR/state/$ID.status"
  mkdir -p "$HOME_DIR/state/$ID.inbox"
  : > "$D/exec.out"
  printf '0\n' > "$D/exec.exit"
}

host_report() { printf '%s\n' "$1" > "$HOST/data/$ID/report.md"; }

host_attest() {  # <keys>
  printf 'decisions_reviewed=1\ndecision_keys=%s\n' "$1" >> "$HOST/state/$ID.meta"
}

run_mac() {  # [args...]
  FAKE_HC_DIR=$D FAKE_HC_ROOT=$ROOT FM_HC_BIN=$D/fakebin/hc \
    FM_HOME=$HOME_DIR FM_ROOT_OVERRIDE=$ROOT \
    PATH="$D/fakebin:$PATH" "$TEARDOWN" "$ID" "$@"
}

run_case() {  # [args...]: sets RC, OUT, ERR
  set +e
  run_mac "$@" > "$D/stdout" 2> "$D/stderr"
  RC=$?
  set -e
  OUT=$(cat "$D/stdout")
  ERR=$(cat "$D/stderr")
}

scripted_success() {
  printf 'teardown %s complete (window hostsess:fm-%s, worktree %s)\n' "$ID" "$ID" "$HOST/wt" > "$D/exec.out"
}

mac_record_kept() { assert_present "$HOME_DIR/state/$ID.meta" "$1: the Mac record was removed"; }

teardown_calls() { cat "$D/teardown-calls" 2>/dev/null || true; }

test_scout_e2e_pulls_report_mirrors_attestation_and_tears_down_the_host() {
  local calls
  make_world scout-e2e scout
  printf 'real\n' > "$D/exec.mode"
  host_report 'Scout findings.'
  host_attest ''
  run_case
  expect_code 0 "$RC" "scout teardown should succeed: $ERR"
  assert_contains "$OUT" "teardown $ID complete" "the Mac prints its own completion line"
  assert_equals "Scout findings." "$(cat "$HOME_DIR/data/$ID/report.md")" "the report was pulled to the Mac"
  assert_absent "$HOME_DIR/state/$ID.meta" "the Mac record is removed"
  assert_absent "$HOME_DIR/state/$ID.inbox" "the Mac steering inbox is removed"
  assert_absent "$HOST/state/$ID.meta" "the host record is removed by the host teardown"
  calls=$(teardown_calls)
  assert_contains "$calls" "$HOST/bin/fm-teardown.sh $ID" "the host teardown ran for the task"
  assert_not_contains "$calls" "--force" "the Mac never adds --force"
  assert_contains "$(cat "$D/log")" "--cwd"$'\x1f'"$HOST" "the exec ran in the host home"
  assert_contains "$(cat "$D/log")" "--env"$'\x1f'"FM_HOME=$HOST" "the exec pinned the host home"
  pass "a scout teardown pulls the report, mirrors the attestation, tears down the host and then the Mac"
}

test_ship_with_a_dirty_host_worktree_is_refused_on_the_host_and_stops_the_mac() {
  make_world ship-dirty ship
  printf 'real\n' > "$D/exec.mode"
  printf 'uncommitted\n' > "$HOST/wt/dirty.txt"
  git -C "$HOST/wt" add dirty.txt
  run_case
  [ "$RC" -ne 0 ] || fail "a host refusal must stop the Mac teardown"
  assert_contains "$ERR" "REFUSED" "the host's refusal reaches the captain"
  assert_contains "$ERR" "host teardown refused" "the Mac names the host as the refuser"
  mac_record_kept "ship-dirty"
  assert_present "$HOST/state/$ID.meta" "the host record survives its own refusal"
  assert_present "$HOST/wt/dirty.txt" "the uncommitted host change survives"
  assert_present "$HOME_DIR/state/$ID.status" "the Mac status log survives"
  assert_not_contains "$(teardown_calls)" "--force" "a refusal is never retried with --force"
  [ "$(teardown_calls | wc -l | tr -d ' ')" = 1 ] || fail "the host teardown ran more than once"
  pass "an uncommitted host change makes the host teardown refuse and the Mac stops without forcing"
}

test_missing_host_report_refuses_before_the_host_teardown() {
  make_world no-report scout
  host_attest ''
  run_case
  [ "$RC" -ne 0 ] || fail "a scout with no host report must be refused"
  assert_contains "$ERR" "report" "the refusal names the report"
  [ -z "$(teardown_calls)" ] || fail "the host teardown must not run without a report"
  mac_record_kept "no-report"
  pass "a scout without a report on the host is refused before the host teardown"
}

test_an_unattested_scout_is_refused_by_the_captain_call_gate() {
  make_world no-attest scout
  host_report 'findings'
  run_case
  [ "$RC" -ne 0 ] || fail "a scout with no completion attestation must be refused"
  assert_contains "$ERR" "captain-call" "the Mac gate refuses"
  [ -z "$(teardown_calls)" ] || fail "the host teardown must not run before the gate passes"
  mac_record_kept "no-attest"
  pass "a scout without a completion attestation is refused before the host teardown"
}

test_a_host_attestation_that_names_held_tasks_is_refused() {
  make_world held-keys scout
  host_report 'findings'
  host_attest 'some-held-task'
  run_case
  [ "$RC" -ne 0 ] || fail "host-held task ids cannot be verified on the Mac"
  assert_contains "$ERR" "decision_keys" "the refusal names the unverifiable inventory"
  [ -z "$(teardown_calls)" ] || fail "the host teardown must not run"
  assert_no_regex '^decisions_reviewed=' "$HOME_DIR/state/$ID.meta" "nothing was mirrored"
  pass "an attestation that names held tasks is not mirrored and stops the teardown"
}

test_a_mac_side_attestation_is_kept_when_the_host_has_none() {
  make_world mac-attest scout
  host_report 'findings'
  printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$HOME_DIR/state/$ID.meta"
  scripted_success
  run_case
  expect_code 0 "$RC" "a Mac-side attestation is enough: $ERR"
  assert_absent "$HOME_DIR/state/$ID.meta" "the Mac record is removed"
  pass "a scout attested on the Mac tears down without a host attestation"
}

test_the_attestation_is_mirrored_into_the_mac_record_before_the_gate() {
  make_world mirror scout
  host_report 'findings'
  host_attest ''
  printf 'exit-after-gate\n' > "$D/exec.out"
  printf '9\n' > "$D/exec.exit"
  run_case
  [ "$RC" -ne 0 ] || fail "the scripted host refusal must stop the Mac"
  assert_line "$HOME_DIR/state/$ID.meta" decisions_reviewed=1 "the attestation was mirrored"
  assert_line "$HOME_DIR/state/$ID.meta" decision_keys= "the empty inventory was mirrored"
  pass "the host attestation lands in the Mac record before the host teardown runs"
}

test_the_host_scout_teardown_leaves_the_captain_gate_to_the_mac() {
  make_world host-gate scout
  printf 'real\n' > "$D/exec.mode"
  host_report 'findings'
  printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$HOME_DIR/state/$ID.meta"
  run_case
  expect_code 0 "$RC" "the host must not re-run the captain-call gate: $ERR"
  assert_absent "$HOST/state/$ID.meta" "the host record is removed"
  pass "a host scout teardown does not need its own captain-call attestation"
}

test_a_zero_exit_without_the_completion_line_is_not_a_success() {
  make_world unconfirmed scout
  host_report 'findings'
  host_attest ''
  printf 'something else\n' > "$D/exec.out"
  run_case
  [ "$RC" -ne 0 ] || fail "an unconfirmed host teardown must stop the Mac"
  assert_contains "$ERR" "did not confirm" "the Mac says the host never confirmed"
  mac_record_kept "unconfirmed"
  assert_no_regex '^host_teardown=' "$HOME_DIR/state/$ID.meta" "no completion was recorded"
  pass "a host exit 0 without its completion line leaves the Mac record in place"
}

test_a_transport_failure_keeps_the_mac_record() {
  make_world transport scout
  host_report 'findings'
  host_attest ''
  printf '255\n' > "$D/exec.exit"
  run_case
  [ "$RC" -ne 0 ] || fail "a failed exec must stop the Mac"
  mac_record_kept "transport"
  assert_absent "$HOME_DIR/state/.backlog-close-$ID" "no pending close was recorded"
  pass "a failed host exec keeps every Mac record"
}

test_a_rerun_after_the_host_finished_skips_the_host_teardown() {
  make_world resume scout
  host_report 'findings'
  host_attest ''
  printf 'host_teardown=done\n' >> "$HOME_DIR/state/$ID.meta"
  printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$HOME_DIR/state/$ID.meta"
  printf 'kept\n' > "$HOME_DIR/data/$ID.keep"
  run_case
  expect_code 0 "$RC" "the resumed teardown should finish: $ERR"
  [ -z "$(teardown_calls)" ] || fail "the host teardown must not run twice"
  assert_absent "$HOME_DIR/state/$ID.meta" "the Mac record is removed"
  pass "a rerun after the host cleanup finished completes the Mac side only"
}

test_a_record_that_points_at_another_host_home_is_refused() {
  make_world wrong-home scout
  host_report 'findings'
  host_attest ''
  sed -i.bak "s#^host_home=.*#host_home=$D/elsewhere#" "$HOME_DIR/state/$ID.meta"
  rm -f "$HOME_DIR/state/$ID.meta.bak"
  run_case
  [ "$RC" -ne 0 ] || fail "a host home that is not the machine's configured home must be refused"
  assert_contains "$ERR" "host home" "the refusal names the host home"
  [ -z "$(teardown_calls)" ] || fail "no host call may run"
  pass "a record whose host home differs from the configured one is refused"
}

test_force_reaches_the_host_only_when_the_captain_passes_it() {
  make_world force scout
  scripted_success
  run_case --force
  expect_code 0 "$RC" "a forced scout teardown should finish: $ERR"
  assert_contains "$(teardown_calls)" "fm-teardown.sh $ID --force" "the captain's --force is passed through"
  pass "--force reaches the host only when the captain gave it"
}

test_a_lost_pool_slot_on_the_host_still_completes_the_mac_side() {
  make_world lost-slot scout
  host_report 'findings'
  host_attest ''
  printf 'teardown %s finished its cleanup and removed its task record, but a returned pool slot did not come back clean\n' "$ID" > "$D/exec.out"
  printf '4\n' > "$D/exec.exit"
  run_case
  expect_code 4 "$RC" "the lost-slot exit code is passed on: $ERR"
  assert_absent "$HOME_DIR/state/$ID.meta" "the Mac record is removed"
  pass "a host lost-slot warning completes the Mac side and keeps exit 4"
}

test_the_backlog_item_closes_with_the_pulled_report() {
  make_world backlog scout
  host_report 'findings'
  host_attest ''
  scripted_success
  rm -f "$HOME_DIR/config/backlog-backend"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$HOME_DIR/data/backlog.md"
  tasks-axi add "$ID" "machine fixture task" --kind scout --file "$HOME_DIR/data/backlog.md" >/dev/null
  tasks-axi start "$ID" --file "$HOME_DIR/data/backlog.md" >/dev/null
  run_case
  expect_code 0 "$RC" "teardown with a backlog should finish: $ERR"
  assert_equals "done" "$(tasks-axi show "$ID" --file "$HOME_DIR/data/backlog.md" 2>/dev/null | sed -n 's/^  state: *//p' | head -1)" \
    "the backlog item is Done"
  assert_contains "$(tasks-axi show "$ID" --file "$HOME_DIR/data/backlog.md" --full 2>/dev/null)" "data/$ID/report.md" \
    "the item links the pulled report"
  assert_absent "$HOME_DIR/state/$ID.meta" "the Mac record is removed"
  pass "the Mac closes the backlog item with the report pulled from the host"
}

fm_test_run \
  test_scout_e2e_pulls_report_mirrors_attestation_and_tears_down_the_host \
  test_ship_with_a_dirty_host_worktree_is_refused_on_the_host_and_stops_the_mac \
  test_missing_host_report_refuses_before_the_host_teardown \
  test_an_unattested_scout_is_refused_by_the_captain_call_gate \
  test_a_host_attestation_that_names_held_tasks_is_refused \
  test_a_mac_side_attestation_is_kept_when_the_host_has_none \
  test_the_attestation_is_mirrored_into_the_mac_record_before_the_gate \
  test_the_host_scout_teardown_leaves_the_captain_gate_to_the_mac \
  test_a_zero_exit_without_the_completion_line_is_not_a_success \
  test_a_transport_failure_keeps_the_mac_record \
  test_a_rerun_after_the_host_finished_skips_the_host_teardown \
  test_a_record_that_points_at_another_host_home_is_refused \
  test_force_reaches_the_host_only_when_the_captain_passes_it \
  test_a_lost_pool_slot_on_the_host_still_completes_the_mac_side \
  test_the_backlog_item_closes_with_the_pulled_report
