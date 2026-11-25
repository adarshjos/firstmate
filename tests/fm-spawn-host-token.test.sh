#!/usr/bin/env bash
# fm-spawn.sh in a worker-host home: the line typed to take the task worktree
# gets the task's token for that one command, or turns the git prompt off.
# A fake tmux records every send-keys call. The fake token must appear in no
# recorded call, log or record.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-host-token)
FAKE_TOKEN=ghp_FAKEdistinctive0123456789abcdef

make_host_case() {  # <name> <id>
  local name=$1 id=$2 dir proj wt fb
  dir="$TMP_ROOT/$name"
  HOME_DIR="$dir/home"
  PROJ_DIR="$dir/project"
  WT_DIR="$dir/wt"
  KEYS_LOG="$dir/keys.log"
  fb=$(fm_fakebin "$dir/fake")
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
window_file="$FM_FAKE_KEYS_LOG.window"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "$FM_FAKE_PANE_PATH"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file"; exit 0 ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$window_file"
    exit 0 ;;
  kill-window) : > "$window_file"; exit 0 ;;
  send-keys|load-buffer|paste-buffer) printf '%s\n' "$*" >> "$FM_FAKE_KEYS_LOG"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  fm_fake_exit0 "$fb" treehouse
  FAKEBIN_DIR=$fb
  fm_test_spawn_home "$HOME_DIR" codex
  : > "$HOME_DIR/.fm-worker-host"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
  fm_test_spawn_brief "$HOME_DIR" "$id" "Exercise the host terminal line for $id."
  : > "$KEYS_LOG"
}

run_host_spawn() {  # <id> [extra env assignment]
  local id=$1
  shift
  env "$@" FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" HOME="$HOME_DIR/user-home" CLAUDE_CONFIG_DIR= \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_SPAWN_SKIP_HOME_SUMMARY=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_KEYS_LOG="$KEYS_LOG" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --scout 2>&1
}

test_the_host_terminal_line_uses_the_token_without_showing_it() {
  local id=ht1 out rc=0 token_file
  make_host_case withtoken "$id"
  token_file="$TMP_ROOT/withtoken/shm/fm-$id/gh-token"
  mkdir -p "$(dirname "$token_file")"
  printf '%s' "$FAKE_TOKEN" > "$token_file"
  chmod 600 "$token_file"
  out=$(run_host_spawn "$id" "FM_WORKER_GH_TOKEN_FILE=$token_file") || rc=$?
  [ "$rc" -eq 0 ] || fail "the host spawn failed: $out"
  assert_contains "$(cat "$KEYS_LOG")" "treehouse get" "the host types treehouse get"
  assert_contains "$(cat "$KEYS_LOG")" "GIT_TERMINAL_PROMPT=0" "the typed line turns the prompt off"
  assert_contains "$(cat "$KEYS_LOG")" "command cat -- '$token_file'" "the typed line reads the memory file"
  assert_equals "" "$(grep -rl -- "$FAKE_TOKEN" "$TMP_ROOT/withtoken" 2>/dev/null | grep -v "$token_file" || true)" \
    "the token is in no typed line, log or record"
  assert_not_contains "$out" "$FAKE_TOKEN" "the spawn output never shows the token"
  pass "host spawn: treehouse get gets the token for one command and the token is never typed"
}

test_without_a_token_the_host_terminal_line_turns_the_prompt_off() {
  local id=ht2 out rc=0
  make_host_case notoken "$id"
  out=$(run_host_spawn "$id") || rc=$?
  [ "$rc" -eq 0 ] || fail "the host spawn failed: $out"
  assert_contains "$(cat "$KEYS_LOG")" "GIT_TERMINAL_PROMPT=0 treehouse get" "git fails instead of waiting at a prompt"
  assert_not_contains "$(cat "$KEYS_LOG")" "GH_TOKEN" "no token is typed for"
  pass "host spawn: without a token the git prompt is turned off"
}

test_a_bad_token_file_stops_the_spawn_before_the_terminal_types() {
  local id=ht3 out rc=0
  make_host_case badtoken "$id"
  mkdir -p "$TMP_ROOT/badtoken/shm/fm-$id"
  : > "$TMP_ROOT/badtoken/shm/fm-$id/gh-token"
  out=$(run_host_spawn "$id" "FM_WORKER_GH_TOKEN_FILE=$TMP_ROOT/badtoken/shm/fm-$id/gh-token") || rc=$?
  [ "$rc" -ne 0 ] || fail "an empty token file must stop the spawn"
  assert_not_contains "$(cat "$KEYS_LOG")" "treehouse get" "nothing was typed"
  pass "host spawn: an empty token file stops the spawn before any typing"
}

fm_test_run \
  test_the_host_terminal_line_uses_the_token_without_showing_it \
  test_without_a_token_the_host_terminal_line_turns_the_prompt_off \
  test_a_bad_token_file_stops_the_spawn_before_the_terminal_types
