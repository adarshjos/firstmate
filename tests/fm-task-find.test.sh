#!/usr/bin/env bash
# Behavior tests for bin/fm-task-find.sh, the fm-brief.sh overlap guard, and the herdr
# pane-label mismatch check. No real herdr or backend is contacted.
# shellcheck disable=SC1091,SC2329 # sourced adapter and a CLI stub that the sourced code calls
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-task-find)

# seed_task <home> <id> <kind> <branch> <project> [brief-text]
seed_task() {
  local home=$1 id=$2 kind=$3 branch=$4 project=$5 text=${6:-}
  mkdir -p "$home/state" "$home/data/$id"
  printf 'kind=%s\nbranch=%s\nproject=%s\n' "$kind" "$branch" "$project" > "$home/state/$id.meta"
  [ -z "$text" ] || printf '%s\n' "$text" > "$home/data/$id/brief.md"
}

test_find_matches_id_meta_and_brief() {
  local home out rc
  home="$TMP_ROOT/find-home"
  seed_task "$home" abc-101-fix ship feature/abc-101-fix proj-a
  seed_task "$home" other-task scout feature/xyz-9 proj-b "Investigate DTBDCEO-3502 pipeline"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-task-find.sh" ABC-101); rc=$?
  expect_code 0 "$rc" "match by id"
  assert_contains "$out" "abc-101-fix" "a ticket key in the task id must match"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-task-find.sh" 'feature/xyz-9'); rc=$?
  expect_code 0 "$rc" "match by meta branch"
  assert_contains "$out" "other-task" "a branch in the task record must match"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-task-find.sh" 'DTBDCEO-3502'); rc=$?
  expect_code 0 "$rc" "match by brief text"
  assert_contains "$out" "brief" "a ticket key in the brief must match and say it matched in the brief"
  pass "fm-task-find.sh: matches by task id, task record and brief"
}

test_find_reports_no_match_and_usage() {
  local home rc
  home="$TMP_ROOT/find-none-home"
  seed_task "$home" abc-101-fix ship feature/abc-101-fix proj-a
  FM_HOME="$home" "$ROOT/bin/fm-task-find.sh" NOPE-1 >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "no match"
  FM_HOME="$home" "$ROOT/bin/fm-task-find.sh" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "no pattern"
  FM_HOME="$home" "$ROOT/bin/fm-task-find.sh" --bogus x >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "unknown option"
  FM_HOME="$TMP_ROOT/find-empty-home" "$ROOT/bin/fm-task-find.sh" ABC-101 >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "a home with no state directory has no live tasks"
  pass "fm-task-find.sh: no match exits 1, bad usage exits 2"
}

test_find_exclude_skips_one_task() {
  local home out rc
  home="$TMP_ROOT/find-exclude-home"
  seed_task "$home" abc-101-fix ship feature/abc-101-fix proj-a
  out=$(FM_HOME="$home" "$ROOT/bin/fm-task-find.sh" --exclude abc-101-fix ABC-101 2>&1); rc=$?
  expect_code 1 "$rc" "--exclude of the only match"
  assert_not_contains "$out" "abc-101-fix" "an excluded task must not be listed"
  pass "fm-task-find.sh: --exclude skips the named task"
}

test_brief_refuses_overlapping_ticket() {
  local home out rc
  home="$TMP_ROOT/brief-overlap-home"
  seed_task "$home" abc-101-fix ship feature/abc-101-fix proj-a
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" abc-101-second proj-a --mode direct-PR 2>&1); rc=$?
  expect_code 1 "$rc" "a second task for the same ticket key"
  assert_contains "$out" "abc-101-fix" "the refusal must name the live task"
  assert_contains "$out" "--new-despite" "the refusal must say how to override"
  [ ! -e "$home/data/abc-101-second/brief.md" ] || fail "a refused brief must not be written"
  pass "fm-brief.sh: refuses a second task for a ticket key a live task carries"
}

test_brief_allows_override_and_unrelated_tasks() {
  local home rc
  home="$TMP_ROOT/brief-allow-home"
  seed_task "$home" abc-101-fix ship feature/abc-101-fix proj-a
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" abc-101-second proj-a --mode direct-PR --new-despite abc-101-fix >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "--new-despite naming the live task"
  [ -f "$home/data/abc-101-second/brief.md" ] || fail "the overridden brief must be written"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" abc-101-third proj-a --mode direct-PR --new-despite not-a-task >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "--new-despite naming a task that is not live"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" unrelated-job proj-a --mode direct-PR >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "a task id with no ticket key is not checked"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" fresh-task proj-a --mode direct-PR --ticket ABC-101 >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "--ticket supplies the key when the id has none"
  pass "fm-brief.sh: --new-despite overrides, and tasks without a shared key are unaffected"
}

test_herdr_label_mismatch() {
  local rc
  (
    # shellcheck source=bin/backends/herdr.sh
    . "$ROOT/bin/backends/herdr.sh" >/dev/null 2>&1
    # Stub the herdr CLI: pane p1 sits in tab t1 labelled fm-one, pane p2 in tab t2 labelled "notes".
    fm_backend_herdr_cli() {  # <session> <subcommand...>
      shift
      case "$1 $2" in
        "pane get")
          case "$3" in
            p1) echo '{"result":{"pane":{"pane_id":"p1","tab_id":"t1","workspace_id":"w1"}}}' ;;
            p2) echo '{"result":{"pane":{"pane_id":"p2","tab_id":"t2","workspace_id":"w1"}}}' ;;
            p9) echo '{"result":{"pane":{"pane_id":"p9","tab_id":"","workspace_id":""}}}' ;;
            *) return 1 ;;
          esac ;;
        "tab list") echo '{"result":{"tabs":[{"tab_id":"t1","label":"fm-one"},{"tab_id":"t2","label":"notes"}]}}' ;;
        *) return 1 ;;
      esac
    }
    fm_backend_herdr_label_mismatch s p1 fm-two || exit 10        # another fm task: mismatch
    fm_backend_herdr_label_mismatch s p1 fm-one && exit 11        # same label: no mismatch
    fm_backend_herdr_label_mismatch s p2 fm-two && exit 12        # renamed non-fm tab: not a mismatch
    fm_backend_herdr_label_mismatch s p9 fm-two && exit 13        # unreadable label: not a mismatch
    fm_backend_herdr_label_mismatch s p1 "" && exit 14            # no expected label: not a mismatch
    [ "$(fm_backend_herdr_pane_tab_label s p1)" = "fm-one" ] || exit 15
    exit 0
  ); rc=$?
  expect_code 0 "$rc" "herdr label mismatch rules (exit code names the failing rule)"
  pass "herdr.sh: a pane whose tab is another fm-<id> task is a mismatch, and unreadable or renamed tabs are not"
}

test_find_matches_id_meta_and_brief
test_find_reports_no_match_and_usage
test_find_exclude_skips_one_task
test_brief_refuses_overlapping_ticket
test_brief_allows_override_and_unrelated_tasks
test_herdr_label_mismatch
