#!/usr/bin/env bash
# The best-effort home-summary refresh is optional side-band work that can take
# a minute. Spawn and teardown must start it only after they release the shared
# project lock, the per-task control or spawn lock, and the meta lock, and must
# not wait for it, so a slow refresh never makes the next spawn, teardown or
# steer queue behind it.
# A stub refresh script records which of those locks exist when it starts, then
# stays running until the test releases it, so the test can prove the caller
# returned while the refresh was still running.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-side-band-refresh-locks)
FAKE_ROOT="$TMP_ROOT/root"
REFRESH_LOG="$TMP_ROOT/refresh.log"
REFRESH_RELEASE="$TMP_ROOT/refresh.release"

# A copy of the production bin/ whose summary producer (the slow step of the
# refresh) is the recording stub. Symlinks keep SCRIPT_DIR on the copy.
build_fake_root() {
  local entry
  mkdir -p "$FAKE_ROOT/bin"
  for entry in "$ROOT"/* "$ROOT"/.[!.]*; do
    case "${entry##*/}" in bin|.git) continue ;; esac
    [ ! -e "$entry" ] || printf '%s\n' "$entry"
  done | xargs -I{} ln -s {} "$FAKE_ROOT/"
  ln -s "$ROOT"/bin/* "$FAKE_ROOT/bin/"
  rm -f "$FAKE_ROOT/bin/fm-fleet-snapshot.sh"
  cat > "$FAKE_ROOT/bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --secondmate-home-summary ] || exec "$FM_TEST_REAL_ROOT/bin/fm-fleet-snapshot.sh" "$@"
{
  echo "refresh-start"
  for lock in "$FM_STATE_OVERRIDE"/.control-*.lock "$FM_STATE_OVERRIDE"/.meta-*.lock \
    "$FM_STATE_OVERRIDE"/.spawn-*.lock "$FM_STATE_OVERRIDE"/.treehouse-project-*.lock \
    "$FM_STATE_OVERRIDE"/.fm-lease-command.lock; do
    [ ! -e "$lock" ] || echo "held ${lock##*/}"
  done
} >> "$FM_TEST_REFRESH_LOG"
n=0
until [ -e "$FM_TEST_REFRESH_RELEASE" ] || [ "$n" -ge 300 ]; do sleep 0.1; n=$((n + 1)); done
echo refresh-end >> "$FM_TEST_REFRESH_LOG"
exit 0
SH
  chmod +x "$FAKE_ROOT/bin/fm-fleet-snapshot.sh"
}

# <name> -> prints "<case_dir>|<project>|<slot>"; the slot is a Treehouse pool
# slot (<pool>/<n>/<repo> with <pool>/treehouse-state.json), so teardown and
# spawn take the shared project lock for it.
make_case() {
  local name=$1 case_dir project origin pool slot
  case_dir="$TMP_ROOT/$name"
  project="$case_dir/project"
  origin="$case_dir/origin.git"
  pool="$case_dir/pool"
  slot="$pool/1/repo"
  mkdir -p "$case_dir/home/state" "$case_dir/home/data" "$case_dir/home/config" \
    "$case_dir/home/projects" "$pool/1"
  printf 'codex\n' > "$case_dir/home/config/crew-harness"
  touch "$case_dir/home/state/.last-watcher-beat" "$pool/treehouse-state.json"
  git init --quiet -b main "$project"
  printf 'base\n' > "$project/README.md"
  git -C "$project" add README.md
  git -C "$project" -c user.name=t -c user.email=t@t commit -qm initial
  git clone --quiet --bare "$project" "$origin"
  git -C "$project" remote add origin "file://$origin"
  git -C "$project" fetch --quiet origin
  git -C "$project" worktree add --quiet --detach "$slot" HEAD
  printf '%s\n' "$case_dir|$project|$slot"
}

# <line> -> waits up to 10 seconds for the exact line in the refresh log.
wait_for_refresh_line() {
  local line=$1 n=0
  until grep -qx "$line" "$REFRESH_LOG" 2>/dev/null || [ "$n" -ge 100 ]; do
    sleep 0.1
    n=$((n + 1))
  done
}

# The caller has returned. The refresh must have started detached, without any
# of the caller's locks, and still be running.
assert_refresh_detached_without_locks() {
  local what=$1
  wait_for_refresh_line refresh-start
  grep -qx refresh-start "$REFRESH_LOG" 2>/dev/null \
    || fail "$what: the home-summary refresh never started"
  ! grep -q '^held ' "$REFRESH_LOG" \
    || fail "$what: the refresh started while locks were held: $(grep '^held ' "$REFRESH_LOG" | tr '\n' ' ')"
  ! grep -qx refresh-end "$REFRESH_LOG" \
    || fail "$what: the caller waited for the refresh to finish"
  : > "$REFRESH_RELEASE"
  wait_for_refresh_line refresh-end
  rm -f "$REFRESH_RELEASE"
}

reset_refresh() {
  rm -f "$REFRESH_RELEASE"
  : > "$REFRESH_LOG"
}

test_teardown_refreshes_after_releasing_locks() {
  local rec case_dir project slot fakebin out rc
  rec=$(make_case teardown)
  IFS='|' read -r case_dir project slot <<EOF
$rec
EOF
  fakebin=$(fm_fakebin "$case_dir/fake")
  fm_fake_exit0 "$fakebin" treehouse tmux gh gh-axi no-mistakes
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$slot" \
    "project=$project" \
    "kind=ship" \
    "mode=local-only" \
    "spawn_gen=side-band-task-x1"
  reset_refresh
  out=$(FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$case_dir/home" \
    FM_STATE_OVERRIDE="$case_dir/home/state" FM_DATA_OVERRIDE="$case_dir/home/data" \
    FM_CONFIG_OVERRIDE="$case_dir/home/config" FM_PROJECTS_OVERRIDE="$case_dir/home/projects" \
    FM_TEST_REFRESH_LOG="$REFRESH_LOG" FM_TEST_REFRESH_RELEASE="$REFRESH_RELEASE" FM_TEST_REAL_ROOT="$ROOT" \
    FM_HOME_SUMMARY_DETACH=1 PATH="$fakebin:$PATH" \
    "$FAKE_ROOT/bin/fm-teardown.sh" task-x1 2>&1)
  rc=$?
  expect_code 0 "$rc" "teardown fixture should succeed"$'\n'"$out"
  assert_refresh_detached_without_locks "teardown"
  pass "teardown starts the home-summary refresh detached after releasing its locks"
}

test_spawn_refreshes_after_releasing_locks() {
  local rec case_dir project slot fakebin out rc
  rec=$(make_case spawn)
  IFS='|' read -r case_dir project slot <<EOF
$rec
EOF
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_brief "$case_dir/home" side-band-spawn
  reset_refresh
  out=$(FM_TEST_REFRESH_LOG="$REFRESH_LOG" FM_TEST_REFRESH_RELEASE="$REFRESH_RELEASE" FM_TEST_REAL_ROOT="$ROOT" \
    FM_HOME_SUMMARY_DETACH=1 FM_ROOT_OVERRIDE='' FM_HOME="$case_dir/home" \
    HOME="$case_dir/home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$case_dir/home/state" FM_DATA_OVERRIDE="$case_dir/home/data" \
    FM_PROJECTS_OVERRIDE="$case_dir/home/projects" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$slot" TMUX="fake,1,0" PATH="$fakebin:$PATH" \
    "$FAKE_ROOT/bin/fm-spawn.sh" side-band-spawn "$project" --scout 2>&1)
  rc=$?
  expect_code 0 "$rc" "spawn fixture should succeed"$'\n'"$out"
  assert_refresh_detached_without_locks "spawn"
  pass "spawn starts the home-summary refresh detached after releasing its locks"
}

build_fake_root
fm_test_run test_teardown_refreshes_after_releasing_locks test_spawn_refreshes_after_releasing_locks
