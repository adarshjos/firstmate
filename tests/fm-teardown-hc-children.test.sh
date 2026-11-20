#!/usr/bin/env bash
# Forced secondmate retirement must close hc child endpoints as the mate: an hc
# terminal carries the tag of the home that created it, and a mate's ship and
# secondmate children are all created from the mate's home.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/secondmate-helpers.sh"

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-hc-children)

# `get` answers from <dir>/<address>.json (not_found, exit 3, when absent),
# `rm` deletes that file, and every call is logged one line per invocation.
make_case() {  # <name> -> echoes the case dir
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" \
    "$dir/mate/state" "$dir/mate/data" "$dir/mate/config" \
    "$dir/fakebin" "$dir/hc" "$dir/project"
  git init -q "$dir/project"
  : > "$dir/hc/log"
  cat > "$dir/fakebin/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
printf '%s' "${1:-}" >> "$D/log"
last=""
for a in "$@"; do last=$a; done
[ "$#" -le 1 ] || printf ' %s' "$last" >> "$D/log"
printf '\n' >> "$D/log"
case "${1:-}" in
  --version) printf 'hc 0.1.14\n' ;;
  get)
    [ -f "$D/$last.json" ] || { printf '{"error":{"kind":"not_found"}}\n' >&2; exit 3; }
    cat "$D/$last.json"
    ;;
  rm) rm -f "$D/$last.json"; printf '{}\n' ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$dir/fakebin/hc"
  printf '%s\n' "$dir"
}

hometag_for() {  # <home> <root>
  FM_HOME=$1 FM_ROOT=$2 bash -c '. "'"$ROOT"'/bin/fm-backend.sh"; fm_backend_source hc; fm_backend_hometag'
}

write_terminal() {  # <dir> <address> <task-label> <home-tag>
  jq -n --arg t "$3" --arg h "$4" \
    '{state: "live", labels: {"firstmate.task": $t, "firstmate.home": $h}, cwd: "/start"}' \
    > "$1/hc/$2.json"
}

write_hc_meta() {  # <meta> <id> <address> <extra key=value>...
  local meta=$1 id=$2 address=$3
  shift 3
  fm_write_meta "$meta" \
    "window=fmtest:$address" "endpoint_task_id=$id" "backend=hc" \
    "hc_session=fmtest" "hc_terminal=$address" "harness=echo" "$@"
}

# seed_case <case> <mate-id> <ship-id> <sm-id> <ship-tag> <sm-tag>
seed_case() {
  local dir=$1 mate_id=$2 ship_id=$3 sm_id=$4 ship_tag=$5 sm_tag=$6 main_tag mate_tag
  seed_secondmate_home_marker "$dir/mate" "$mate_id"
  seed_secondmate_home_marker "$dir/grand" "$sm_id"
  main_tag=$(hometag_for "$dir/home" "$ROOT")
  mate_tag=$(hometag_for "$dir/mate" "$dir/mate")
  write_hc_meta "$dir/home/state/$mate_id.meta" "$mate_id" t1 \
    "worktree=$dir/mate" "project=$dir/mate" "home=$dir/mate" \
    "kind=secondmate" "mode=secondmate" "yolo=off" "projects=alpha"
  write_terminal "$dir" t1 "fm-$mate_id" "$main_tag"
  write_hc_meta "$dir/mate/state/$ship_id.meta" "$ship_id" t2 \
    "worktree=$dir/nonexistent-worktree" "project=$dir/nonexistent-project" "kind=ship"
  write_terminal "$dir" t2 "fm-$ship_id" "${ship_tag:-$mate_tag}"
  write_hc_meta "$dir/mate/state/$sm_id.meta" "$sm_id" t3 \
    "worktree=$dir/grand" "project=$dir/grand" "home=$dir/grand" \
    "kind=secondmate" "mode=secondmate" "yolo=off" "projects=alpha"
  write_terminal "$dir" t3 "fm-$sm_id" "${sm_tag:-$mate_tag}"
}

run_forced_retirement() {  # <case> <mate-id>
  local dir=$1 id=$2 rc
  set +e
  FAKE_HC_DIR="$dir/hc" PATH="$dir/fakebin:$PATH" FM_HC_BIN="$dir/fakebin/hc" \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    "$TEARDOWN" "$id" --force > "$dir/out" 2> "$dir/err"
  rc=$?
  set -e
  return "$rc"
}

test_forced_retirement_closes_hc_children_as_the_mate() {
  local dir rc=0 log
  dir=$(make_case closes-children)
  seed_case "$dir" mate-task ship-child sm-child "" ""
  run_forced_retirement "$dir" mate-task || rc=$?
  log=$(cat "$dir/hc/log")
  assert_no_grep "does not carry this task's labels" "$dir/err" \
    "an hc child created from the mate's home was refused as foreign: $(cat "$dir/err")"
  assert_contains "$log" "rm t2" "the ship child's hc terminal was not removed: $(cut -c1-300 "$dir/err")"
  assert_contains "$log" "rm t3" "the secondmate child's hc terminal was not removed"
  assert_absent "$dir/hc/t2.json" "the ship child's hc terminal survived"
  assert_absent "$dir/hc/t3.json" "the secondmate child's hc terminal survived"
  expect_code 0 "$rc" "forced retirement should complete: $(cat "$dir/err")"
  pass "fm-teardown: forced retirement closes hc ship and secondmate children as the mate"
}

test_forced_retirement_still_refuses_a_child_of_another_home() {
  local dir rc=0
  dir=$(make_case foreign-child)
  seed_case "$dir" mate-task ship-child sm-child "firstmate-0badf00d" ""
  run_forced_retirement "$dir" mate-task || rc=$?
  [ "$rc" -ne 0 ] || fail "forced retirement continued past an hc child labeled with another home's tag"
  assert_grep "does not carry this task's labels" "$dir/err" \
    "the refusal did not name the foreign labels"
  assert_present "$dir/hc/t2.json" "a terminal of another home was closed"
  assert_present "$dir/mate/state/ship-child.meta" \
    "the record naming the foreign child's endpoint was removed"
  assert_present "$dir/home/state/mate-task.meta" \
    "the mate's own record was removed after the refusal"
  assert_no_grep "teardown mate-task complete" "$dir/out" \
    "forced retirement reported a cleanup it stopped short of"
  pass "fm-teardown: forced retirement still refuses an hc child that carries another home's tag"
}

test_forced_retirement_closes_hc_children_as_the_mate
test_forced_retirement_still_refuses_a_child_of_another_home
