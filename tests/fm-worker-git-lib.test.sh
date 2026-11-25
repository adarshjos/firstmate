#!/usr/bin/env bash
# tests/fm-worker-git-lib.test.sh - the line a worker host types to take its
# task copy. A fake treehouse records what it can see; the fake token never
# appears in the line, an argument, a log or a record.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-worker-git-lib)
mkdir -p "$TMP_ROOT"
FM_TEST_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=bin/fm-worker-git-lib.sh
. "$FM_TEST_ROOT/bin/fm-worker-git-lib.sh"

FAKE_TOKEN=ghp_FAKEdistinctive0123456789abcdef

sha_of() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 | awk '{print $1}'; else sha256sum | awk '{print $1}'; fi
}

# The fake treehouse logs the hash of GH_TOKEN, never the value.
make_world() {  # <name>
  W="$TMP_ROOT/$1"
  mkdir -p "$W/bin" "$W/home" "$W/shm/fm-t1"
  cat > "$W/bin/treehouse" <<'SH'
#!/usr/bin/env bash
{
  printf 'args=%s\n' "$*"
  if [ -n "${GH_TOKEN+x}" ]; then
    printf 'token_sha=%s\n' "$(printf '%s' "$GH_TOKEN" | { shasum -a 256 2>/dev/null || sha256sum; } | awk '{print $1}')"
  else
    printf 'token_sha=unset\n'
  fi
  printf 'prompt=%s\n' "${GIT_TERMINAL_PROMPT-unset}"
  printf 'helpers_begin\n'
  git config --get-all credential.helper
  printf 'helpers_end\n'
} > "$FAKE_TREEHOUSE_LOG"
SH
  chmod +x "$W/bin/treehouse"
  printf '[credential]\n\thelper = osxkeychain\n' > "$W/home/.gitconfig"
  printf '%s' "$FAKE_TOKEN" > "$W/shm/fm-t1/gh-token"
  chmod 600 "$W/shm/fm-t1/gh-token"
}

run_line() {  # <line>
  FAKE_TREEHOUSE_LOG="$W/log" HOME="$W/home" PATH="$W/bin:$PATH" GIT_CONFIG_GLOBAL="$W/home/.gitconfig" \
    GIT_CONFIG_NOSYSTEM=1 bash -c "$1"
}

test_the_line_carries_the_token_to_one_command_without_showing_it() {
  local line log before
  make_world withtoken
  line=$(fm_worker_treehouse_get_line t1 "$W/shm/fm-t1/gh-token") || fail "no line for a valid token file"
  assert_not_contains "$line" "$FAKE_TOKEN" "the typed line never holds the token"
  assert_contains "$line" "$W/shm/fm-t1/gh-token" "the line names the memory file"
  before=$(cat "$W/home/.gitconfig")
  run_line "$line" || fail "the line did not run"
  log=$(cat "$W/log")
  assert_contains "$log" "args=get" "the line runs treehouse get"
  assert_contains "$log" "token_sha=$(printf '%s' "$FAKE_TOKEN" | sha_of)" "treehouse sees the token in GH_TOKEN"
  assert_not_contains "$log" "$FAKE_TOKEN" "the log never holds the token"
  assert_contains "$log" "prompt=0" "git never waits at a prompt"
  assert_equals $'osxkeychain\n\n!gh auth git-credential' "$(sed -n '/^helpers_begin$/,/^helpers_end$/p' "$W/log" | sed '1d;$d')" \
    "the process sees the old helper, a reset, then gh as the last helper"
  assert_equals "$before" "$(cat "$W/home/.gitconfig")" "the global git config is not changed"
  pass "the line gives treehouse the token for one command and never shows it"
}

test_a_missing_token_file_turns_the_prompt_off() {
  local line
  make_world notoken
  line=$(fm_worker_treehouse_get_line t1 '') || fail "no line without a token file"
  assert_equals 'GIT_TERMINAL_PROMPT=0 treehouse get' "$line" "without a token the line only turns the prompt off"
  run_line "$line" || fail "the line did not run"
  assert_contains "$(cat "$W/log")" "prompt=0" "git is told not to prompt"
  assert_contains "$(cat "$W/log")" "token_sha=unset" "no token is set"
  pass "without a token file the line turns the git prompt off"
}

test_a_token_file_that_vanishes_leaves_git_to_fail_fast() {
  local line
  make_world vanished
  line=$(fm_worker_treehouse_get_line t1 "$W/shm/fm-t1/gh-token") || fail "no line for a valid token file"
  rm -f "$W/shm/fm-t1/gh-token"
  run_line "$line" || fail "the line must still reach treehouse"
  assert_contains "$(cat "$W/log")" "prompt=0" "git still does not prompt"
  assert_contains "$(cat "$W/log")" "token_sha=$(printf '' | sha_of)" "the token is empty, so gh has nothing to answer with"
  pass "a vanished token file leaves git to fail fast rather than ask"
}

test_bad_token_files_are_refused() {
  local out rc=0
  make_world bad
  : > "$W/shm/fm-t1/empty"
  ln -s "$W/shm/fm-t1/gh-token" "$W/shm/fm-t1/link"
  mkdir -p "$W/shm/fm-other" "$W/shm/fm-t1 x"
  printf 'x' > "$W/shm/fm-other/gh-token"
  printf 'x' > "$W/shm/fm-t1 x/gh-token"
  for f in "$W/shm/fm-t1/empty" "$W/shm/fm-t1/link" "$W/shm/fm-other/gh-token" "$W/shm/fm-t1/absent" "relative/fm-t1/gh-token"; do
    rc=0
    out=$(fm_worker_treehouse_get_line t1 "$f" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "accepted token file '$f'"
    assert_not_contains "$out" "treehouse get" "a refused file produces no line: $f"
  done
  rc=0
  out=$(fm_worker_treehouse_get_line "t 1" "$W/shm/fm-t1/gh-token" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "accepted an unsafe task id"
  pass "an empty, linked, foreign, missing, relative or oddly named token file is refused"
}

fm_test_run \
  test_the_line_carries_the_token_to_one_command_without_showing_it \
  test_a_missing_token_file_turns_the_prompt_off \
  test_a_token_file_that_vanishes_leaves_git_to_fail_fast \
  test_bad_token_files_are_refused
