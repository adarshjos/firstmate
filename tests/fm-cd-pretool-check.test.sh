#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016
# Behavior tests for the cd-guard PreToolUse seatbelt (docs/cd-guard.md).
#
# bin/fm-cd-command-policy.mjs is the single owner of the block/allow decision;
# it reuses the shell classifier owned by bin/fm-arm-command-policy.mjs.
# bin/fm-cd-pretool-check.sh is the stable transport: it scopes the guard to the
# real primary checkout, then drives all five harness entry forms. This suite
# proves the decision matrix, the harness-output shaping, the primary-checkout
# scoping (including the deliberate secondmate-home difference from the turn-end
# guard), the fail-open transport behavior, the prefilter fast path, the
# end-to-end cwd-leak regression, and the per-harness wiring. No harness is
# spawned; live per-harness evidence lives in docs/cd-guard.md.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-cd-pretool-check)

# A primary-shaped checkout: plain (non-worktree) git repo, AGENTS.md, bin/ with
# the transport plus both policy files (fm-cd-command-policy.mjs imports the
# shared classifier from fm-arm-command-policy.mjs). This is what the transport's
# scoping treats as the real primary firstmate checkout.
install_cd_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-cd-pretool-check.sh" "$dir/bin/fm-cd-pretool-check.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-cd-command-policy.mjs" "$dir/bin/fm-cd-command-policy.mjs"
  cp "$ROOT/bin/fm-arm-command-policy.mjs" "$dir/bin/fm-arm-command-policy.mjs"
  chmod +x "$dir/bin/fm-cd-pretool-check.sh" "$dir/bin/fm-cd-command-policy.mjs"
}

make_primary_fixture() {
  local dir=$1
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_cd_scripts "$dir"
  printf '%s\n' "$dir"
}

# Same shape as primary plus the .fm-secondmate-home marker: a secondmate's own
# primary session, which the cd-guard DOES guard (unlike the turn-end guard).
make_secondmate_fixture() {
  local dir=$1
  make_primary_fixture "$dir" >/dev/null
  printf 'sm-cd-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# A genuine linked git worktree - the shape bin/fm-spawn.sh hands crewmate/scout
# tasks. git-dir and git-common-dir differ, so the guard must be inert.
make_child_worktree_fixture() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/cd-guard-test-branch
  : > "$dir/AGENTS.md"
  install_cd_scripts "$dir"
  printf '%s\n' "$dir"
}

PRIMARY=$(make_primary_fixture "$TMP_ROOT/primary")
CHECK="$PRIMARY/bin/fm-cd-pretool-check.sh"

# --- full cross-harness acceptance matrix ----------------------------------

MATRIX_IDS=()
MATRIX_EXPECTED=()
MATRIX_COMMANDS=()

matrix_case() {
  MATRIX_IDS+=("$1")
  MATRIX_EXPECTED+=("$2")
  MATRIX_COMMANDS+=("$3")
}

# BLOCK: a persistent top-level cwd change in the parent shell.
matrix_case B01 deny 'cd projects/foo'
matrix_case B02 deny 'cd ..'
matrix_case B03 deny 'cd'
matrix_case B04 deny 'cd -'
matrix_case B05 deny 'cd /abs/path'
matrix_case B06 deny 'pushd projects/foo'
matrix_case B07 deny 'popd'
matrix_case B08 deny 'X=1 cd projects/foo'
# REWRITE: a command that starts with `cd X && ...` is rewritten to a subshell on
# Claude (updatedInput) and denied on every other entry form.
matrix_case B09 rewrite 'cd projects/foo && tasks-axi add x'
matrix_case B10 deny 'echo before; cd projects/foo'
matrix_case B11 deny 'true && cd projects/foo'
matrix_case B12 deny 'tasks-axi done x || cd projects/foo'
matrix_case B13 deny 'cd "projects/foo"'
matrix_case B14 deny '"cd" projects/foo'
matrix_case B15 deny 'sleep 1 & cd projects/foo'
matrix_case B16 deny 'command cd projects/foo'
matrix_case B17 deny 'cd projects/foo >/dev/null'
matrix_case B18 deny $'cd projects/foo\necho done'
matrix_case B19 deny "\$'\\143d' projects/foo"
matrix_case B20 deny "c'd' projects/foo"
matrix_case B21 deny 'c"d" projects/foo'
matrix_case B22 deny 'c\d projects/foo'
matrix_case B23 deny 'builtin cd projects/foo'
matrix_case B24 deny 'command builtin cd projects/foo'
matrix_case B25 deny 'builtin command cd projects/foo'
matrix_case B26 deny 'command -p cd projects/foo'
matrix_case B27 deny 'command -- cd projects/foo'

# ALLOW: not a persistent top-level cwd change (scoped, data, or non-cd).
matrix_case A01 allow 'git -C projects/foo status'
matrix_case A02 allow 'cat /abs/path/file'
matrix_case A03 allow 'ls projects/foo'
matrix_case A04 allow 'echo "cd projects/foo"'
matrix_case A05 allow 'grep cd file'
matrix_case A06 allow '(cd projects/foo && pwd)'
matrix_case A07 allow "bash -c 'cd projects/foo'"
matrix_case A08 allow 'env -C projects/foo make'
matrix_case A09 allow 'make -C projects/foo build'
matrix_case A10 allow 'find . -execdir cd {} \;'
matrix_case A11 allow 'cd projects/foo | cat'
matrix_case A12 allow 'cat foo | cd bar'
matrix_case A13 allow 'cd projects/foo &'
matrix_case A14 allow 'abcd project'
matrix_case A15 allow 'cdk deploy'
matrix_case A16 allow 'env cd projects/foo'
matrix_case A17 allow 'sudo cd projects/foo'
matrix_case A18 allow 'x=$(cd foo && pwd)'
matrix_case A19 allow 'dirs'
matrix_case A20 allow "echo 'pushd x'"
matrix_case A21 allow 'git checkout main'
matrix_case A22 allow "sh -c 'cd projects/foo && ls'"
matrix_case A23 allow "printf '%s\\n' 'cd projects/foo'"
matrix_case A24 allow 'ls -la'
matrix_case A25 allow './cd projects/foo'
matrix_case A26 allow '/tmp/cd projects/foo'
matrix_case A27 allow '/usr/bin/cd projects/foo'
matrix_case A28 allow './builtin cd projects/foo'
matrix_case A29 allow 'c\d\ projects/foo'
matrix_case A30 allow './command cd projects/foo'
matrix_case A31 allow '/usr/bin/command cd projects/foo'
matrix_case A32 allow '/tmp/builtin cd projects/foo'
matrix_case A33 allow 'command -v cd'
matrix_case A34 allow 'command -V cd'
matrix_case A35 allow 'command -pv cd'
matrix_case A36 allow 'command -vp cd'

# HOME: the one allowed cd target is a single literal absolute path that
# resolves, symlinks included, to the primary checkout itself; a child, sibling,
# parent, pushd, option-bearing, unexpanded, or glob target stays denied.
HOME_LINK="$TMP_ROOT/primary-link"
ln -s "$PRIMARY" "$HOME_LINK"
mkdir -p "$TMP_ROOT/primary-sibling/child"
ln -s "$TMP_ROOT/primary-sibling/child" "$PRIMARY/escape-link"
matrix_case H01 allow "cd $PRIMARY"
matrix_case H02 allow "cd $PRIMARY/"
matrix_case H03 allow "cd \"$PRIMARY\""
matrix_case H04 allow "cd -- $PRIMARY"
matrix_case H05 allow "cd $PRIMARY/bin/.."
matrix_case H06 allow "cd $HOME_LINK"
matrix_case H07 allow "cd $PRIMARY && git status"
matrix_case H08 deny "cd $PRIMARY/bin"
matrix_case H09 deny "cd $TMP_ROOT/primary-sibling"
matrix_case H10 deny "cd $TMP_ROOT"
matrix_case H11 deny "cd $PRIMARY && cd projects/foo"
matrix_case H12 deny "pushd $PRIMARY"
matrix_case H13 deny "cd -P $PRIMARY"
matrix_case H14 deny 'cd "$PWD"'
matrix_case H15 deny "cd $PRIMARY/*"
matrix_case H16 deny "cd $PRIMARY/escape-link/.."

MATRIX_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-cd-policy-matrix.XXXXXX")
FM_TEST_CLEANUP_DIRS+=("$MATRIX_TMP")

run_matrix_entry() {
  local id=$1 expected=$2 entry=$3 cmd=$4 payload out_file err_file rc
  out_file="$MATRIX_TMP/$id-$entry.out"
  err_file="$MATRIX_TMP/$id-$entry.err"

  case "$entry" in
    codex)
      payload=$(jq -cn --arg command "$cmd" '{tool_name:"Bash",tool_input:{command:$command}}')
      printf '%s' "$payload" | "$CHECK" >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    claude)
      payload=$(jq -cn --arg command "$cmd" '{tool_name:"Bash",tool_input:{command:$command}}')
      printf '%s' "$payload" | "$CHECK" --claude >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    grok)
      payload=$(jq -cn --arg command "$cmd" '{toolName:"run_terminal_command",toolInput:{command:$command}}')
      printf '%s' "$payload" | "$CHECK" >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    opencode|pi)
      "$CHECK" --command "$cmd" >"$out_file" 2>"$err_file"
      rc=$?
      ;;
    *)
      fail "unknown matrix entry form: $entry"
      ;;
  esac

  if [ "$expected" = allow ]; then
    [ "$rc" -eq 0 ] || fail "$id via $entry must allow, got exit $rc: $(cat "$err_file")"
    [ ! -s "$out_file" ] || fail "$id via $entry allow must leave stdout empty: $(cat "$out_file")"
    [ ! -s "$err_file" ] || fail "$id via $entry allow must leave stderr empty: $(cat "$err_file")"
    return
  fi

  if [ "$expected" = rewrite ] && [ "$entry" = claude ]; then
    [ "$rc" -eq 0 ] || fail "$id via claude must rewrite with exit 0, got exit $rc: $(cat "$err_file")"
    [ ! -s "$err_file" ] || fail "$id via claude rewrite must leave stderr empty: $(cat "$err_file")"
    jq -e '.hookSpecificOutput.updatedInput.command | startswith("( cd ")' "$out_file" >/dev/null 2>&1 \
      || fail "$id via claude must rewrite to a subshell on stdout: $(cat "$out_file")"
    return
  fi

  [ "$rc" -eq 2 ] || fail "$id via $entry must deny, got exit $rc"
  jq -e '.hookSpecificOutput.permissionDecision == "deny" and (.systemMessage | test("\\[persistent-cd\\]"))' "$err_file" >/dev/null 2>&1 \
    || fail "$id via $entry deny must carry the persistent-cd reason code on stderr: $(cat "$err_file")"
  if [ "$entry" = claude ]; then
    [ ! -s "$out_file" ] || fail "$id via claude deny must leave stdout empty: $(cat "$out_file")"
  elif [ "$entry" = grok ]; then
    jq -e '.decision == "deny"' "$out_file" >/dev/null 2>&1 \
      || fail "$id via grok deny must carry decision=deny on stdout: $(cat "$out_file")"
  fi
}

test_full_acceptance_matrix() {
  local i entry
  for ((i = 0; i < ${#MATRIX_IDS[@]}; i++)); do
    for entry in codex claude grok opencode pi; do
      run_matrix_entry "${MATRIX_IDS[$i]}" "${MATRIX_EXPECTED[$i]}" "$entry" "${MATRIX_COMMANDS[$i]}"
    done
  done
  pass "cd-guard acceptance matrix: ${#MATRIX_IDS[@]} cases x 5 harness entry forms, block/allow all correct"
}

# --- leading-cd rewrite (Claude updatedInput) ------------------------------

claude_payload() {
  jq -cn --arg command "$1" \
    '{tool_name:"Bash",tool_input:{command:$command,description:"demo",timeout:5000,run_in_background:false}}'
}

rewrite_of() {
  local out
  out=$(claude_payload "$1" | "$CHECK" --claude 2>/dev/null) || return 1
  printf '%s' "$out" | jq -er '.hookSpecificOutput.updatedInput.command'
}

test_rewrite_output_shape() {
  local out err rc
  err="$TMP_ROOT/rewrite-shape.err"
  out=$(claude_payload 'cd projects/foo && tasks-axi add x' | "$CHECK" --claude 2>"$err"); rc=$?
  expect_code 0 "$rc" "rewrite must exit 0"
  [ ! -s "$err" ] || fail "rewrite must leave stderr empty: $(cat "$err")"
  printf '%s' "$out" | jq -e '
    .hookSpecificOutput.hookEventName == "PreToolUse"
    and (.hookSpecificOutput | has("permissionDecision") | not)
    and .hookSpecificOutput.updatedInput.command == "( cd projects/foo && tasks-axi add x )"
    and .hookSpecificOutput.updatedInput.description == "demo"
    and .hookSpecificOutput.updatedInput.timeout == 5000
    and .hookSpecificOutput.updatedInput.run_in_background == false
    and (.hookSpecificOutput.additionalContext | test("\\[persistent-cd\\]"))' >/dev/null \
    || fail "rewrite output must carry the subshell command, keep other tool_input fields, and take no permission decision: $out"
  pass "cd-guard: Claude rewrite emits updatedInput with a subshell, other fields kept, no permission decision"
}

test_rewrite_forms() {
  local cmd want got
  while IFS='|' read -r cmd want; do
    got=$(rewrite_of "$cmd") || fail "must rewrite: $cmd"
    [ "$got" = "$want" ] || fail "rewrite of [$cmd] gave [$got], want [$want]"
  done <<'CASES'
cd projects/foo && git status|( cd projects/foo && git status )
cd projects/foo && a && b|( cd projects/foo && a && b )
cd projects/foo && a; b|( cd projects/foo && a; b )
cd "projects/foo" && echo "quoted"|( cd "projects/foo" && echo "quoted" )
cd projects/foo && sleep 1 &|( cd projects/foo && sleep 1 & )
CASES
  got=$(rewrite_of $'cd projects/foo && cat <<EOF\nbody\nEOF')
  [ "$got" = $'( cd projects/foo && cat <<EOF\nbody\nEOF\n)' ] || fail "multi-line rewrite must close the subshell on its own line: $got"
  got=$(rewrite_of 'cd projects/foo && ls # note')
  [ "$got" = $'( cd projects/foo && ls # note\n)' ] || fail "comment rewrite must close the subshell on its own line: $got"
  got=$(rewrite_of 'cd projects/foo && echo "fix #1"')
  [ "$got" = $'( cd projects/foo && echo "fix #1"\n)' ] || fail "a # inside quotes takes the safe multi-line form: $got"
  pass "cd-guard: rewrite wraps the whole command and closes on a new line for comments and heredocs"
}

test_rewrite_is_valid_bash_and_scoped() {
  local work out cmd rewritten
  work="$TMP_ROOT/rewrite-run"
  mkdir -p "$work/sub"
  for cmd in \
    "cd $work/sub && pwd" \
    "cd $work/sub && pwd; pwd" \
    "cd $work/sub && cat <<EOF
heredoc-ok
EOF" \
    "cd $work/sub && pwd # trailing comment"; do
    rewritten=$(rewrite_of "$cmd") || fail "must rewrite: $cmd"
    bash -n -c "$rewritten" || fail "rewritten command is not valid bash: $rewritten"
    out=$( (cd "$work" && bash -c "$rewritten"; pwd) ) || fail "rewritten command failed: $rewritten"
    case "$out" in *"$work" ) ;; *) fail "rewritten command leaked cwd, output: $out" ;; esac
    [ "$(printf '%s\n' "$out" | tail -n 1)" = "$work" ] || fail "parent cwd changed after rewritten command: $out"
    claude_payload "$rewritten" | "$CHECK" --claude >/dev/null 2>&1 || fail "rewritten command must itself be allowed: $rewritten"
  done
  out=$(claude_payload "cd $work/sub && cat <<EOF
heredoc-ok
EOF" | "$CHECK" --claude | jq -r '.hookSpecificOutput.updatedInput.command' | bash)
  [ "$out" = heredoc-ok ] || fail "heredoc body must survive the rewrite, got: $out"
  pass "cd-guard: rewritten commands are valid bash, keep the parent cwd, and are allowed on re-check"
}

test_rewrite_not_applied_to_other_shapes() {
  local cmd out rc
  for cmd in \
    'cd projects/foo; git status' \
    'git status && cd projects/foo' \
    'pushd projects/foo && git status' \
    'X=1 cd projects/foo && git status' \
    'command cd projects/foo && git status' \
    'builtin cd projects/foo && git status' \
    'cd projects/foo &&' \
    'cd projects/foo || git status' \
    "cd $PRIMARY && cd projects/foo"; do
    out=$(claude_payload "$cmd" | "$CHECK" --claude 2>&1); rc=$?
    expect_code 2 "$rc" "must stay denied, not rewritten: $cmd"
    case "$out" in *updatedInput*) fail "denied command must carry no updatedInput: $cmd" ;; esac
  done
  pass "cd-guard: only a leading cd followed by && is rewritten; every other shape stays denied"
}

test_rewrite_only_with_claude_payload() {
  local cmd out rc
  cmd='cd projects/foo && git status'
  out=$("$CHECK" --claude --command "$cmd" 2>&1); rc=$?
  expect_code 2 "$rc" "--command has no tool_input to update, so it must deny"
  assert_contains "$out" '[persistent-cd]' "command-mode deny must carry the reason code"
  out=$(claude_payload "$cmd" | "$CHECK" 2>&1); rc=$?
  expect_code 2 "$rc" "stdin without --claude (Codex shape) must deny"
  out=$(claude_payload "$cmd" | "$CHECK" --cursor 2>&1); rc=$?
  expect_code 0 "$rc" "cursor deny keeps exit 0"
  printf '%s' "$out" | jq -e '.permission == "deny"' >/dev/null || fail "cursor must still deny: $out"
  out=$(claude_payload "$cmd" | "$CHECK" --agy 2>&1); rc=$?
  expect_code 0 "$rc" "agy deny keeps exit 0"
  printf '%s' "$out" | jq -e '.decision == "deny"' >/dev/null || fail "agy must still deny: $out"
  pass "cd-guard: rewrite is Claude-payload only; other transports keep the deny"
}

test_policy_cli_rewrite() {
  local out
  out=$(node "$ROOT/bin/fm-cd-command-policy.mjs" --command 'cd projects/foo && git status')
  [ "$(printf '%s' "$out" | cut -f1)" = rewrite ] || fail "policy CLI must report rewrite: $out"
  [ "$(printf '%s' "$out" | cut -f2)" = persistent-cd ] || fail "policy CLI rewrite must carry the code: $out"
  [ "$(printf '%s' "$out" | cut -f3 | cut -c1-30)" = 'a persistent top-level directo' ] \
    || fail "policy CLI rewrite must carry the deny reason prose: $out"
  [ "$(printf '%s' "$out" | cut -f4 | jq -r .)" = '( cd projects/foo && git status )' ] \
    || fail "policy CLI rewrite must carry the command as a JSON string: $out"
  pass "cd-guard: policy CLI reports rewrite as decision, code, reason, JSON command"
}

# --- primary-checkout scoping ----------------------------------------------

test_fires_in_secondmate_home() {
  local dir out rc
  dir=$(make_secondmate_fixture "$TMP_ROOT/secondmate")
  out=$("$dir/bin/fm-cd-pretool-check.sh" --claude --command 'cd projects/foo' 2>&1); rc=$?
  expect_code 2 "$rc" "cd-guard must fire in a secondmate's own primary session (unlike the turn-end guard)"
  assert_contains "$out" '[persistent-cd]' "secondmate-home block must carry the reason code"
  pass "cd-guard: fires in a secondmate home (its own primary session is a primary)"
}

test_inert_in_child_worktree() {
  local base dir out rc
  base="$TMP_ROOT/child-base"
  dir="$TMP_ROOT/child-wt"
  make_child_worktree_fixture "$base" "$dir" >/dev/null
  out=$("$dir/bin/fm-cd-pretool-check.sh" --claude --command 'cd projects/foo' 2>&1); rc=$?
  expect_code 0 "$rc" "cd-guard must be inert in a crewmate/scout linked worktree"
  [ -z "$out" ] || fail "cd-guard produced output in a child worktree: $out"
  pass "cd-guard: inert in a crewmate/scout task worktree (linked git worktree)"
}

test_inert_when_not_firstmate_repo() {
  local dir out rc
  dir="$TMP_ROOT/not-firstmate"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  install_cd_scripts "$dir"   # bin/ present but no AGENTS.md
  out=$("$dir/bin/fm-cd-pretool-check.sh" --claude --command 'cd projects/foo' 2>&1); rc=$?
  expect_code 0 "$rc" "cd-guard must be inert without AGENTS.md (not a firstmate checkout)"
  [ -z "$out" ] || fail "cd-guard produced output outside a firstmate checkout: $out"
  pass "cd-guard: inert in a non-firstmate repo (no AGENTS.md)"
}

test_inert_when_not_a_git_repo() {
  local dir out rc
  dir="$TMP_ROOT/no-git"
  mkdir -p "$dir"
  : > "$dir/AGENTS.md"
  install_cd_scripts "$dir"   # AGENTS.md + bin/ but no git repo
  out=$("$dir/bin/fm-cd-pretool-check.sh" --claude --command 'cd projects/foo' 2>&1); rc=$?
  expect_code 0 "$rc" "cd-guard must be inert when the checkout is not a git repo"
  [ -z "$out" ] || fail "cd-guard produced output in a non-git dir: $out"
  pass "cd-guard: inert when not inside a git repo"
}

# --- end-to-end cwd-leak regression ----------------------------------------

test_e2e_cwd_leak_regression() {
  local sandbox home home_updated leaked out rc
  sandbox="$TMP_ROOT/e2e"
  home="$sandbox/home"
  mkdir -p "$home/data" "$home/projects/clone/data"
  printf '## In flight\n' > "$home/data/backlog.md"

  # Without the guard, the persistent primary shell's cwd leaks: a stray
  # `cd projects/clone` makes the next firstmate-owned backlog write land in the
  # clone, and the home backlog is never updated.
  (
    cd "$home" || fail "cannot enter home"
    cd projects/clone || fail "cannot enter clone"
    printf -- '- [x] demo done\n' >> data/backlog.md
  )
  home_updated=0
  grep -q 'demo done' "$home/data/backlog.md" && home_updated=1
  leaked=0
  grep -q 'demo done' "$home/projects/clone/data/backlog.md" 2>/dev/null && leaked=1
  [ "$home_updated" -eq 0 ] || fail "baseline: home backlog was updated, cwd leak did not reproduce"
  [ "$leaked" -eq 1 ] || fail "baseline: backlog write did not leak into the clone"

  # With the guard, the exact stray command is denied before it can run, so the
  # real harness never lets cwd leave the home.
  out=$("$CHECK" --claude --command 'cd projects/clone' 2>&1); rc=$?
  expect_code 2 "$rc" "guard must deny the stray persistent cd that caused the leak"
  assert_contains "$out" '[persistent-cd]' "leak-preventing block must carry the reason code"
  pass "cd-guard: reproduces the cwd leak and denies the exact command that causes it"
}

# --- fail-open transport behavior ------------------------------------------

test_fail_open_empty_stdin() {
  local out rc
  out=$("$CHECK" < /dev/null 2>&1); rc=$?
  expect_code 0 "$rc" "transport must exit 0 on empty stdin"
  [ -z "$out" ] || fail "transport produced output on empty stdin: $out"
  pass "cd-guard: fails open on empty stdin"
}

test_fail_open_unparseable_json() {
  local out rc
  out=$(printf 'not json at all' | "$CHECK" 2>&1); rc=$?
  expect_code 0 "$rc" "transport must exit 0 on unparseable stdin JSON"
  [ -z "$out" ] || fail "transport produced output on unparseable JSON: $out"
  pass "cd-guard: fails open on unparseable stdin JSON"
}

test_fail_open_missing_node() {
  local fakebin tool tool_path out rc
  fakebin=$(fm_fakebin "$TMP_ROOT/nonode")
  for tool in bash sh git dirname cat printf sed tr jq; do
    tool_path=$(command -v "$tool") || continue
    ln -s "$tool_path" "$fakebin/$tool"
  done
  # node deliberately absent from this PATH.
  out=$(PATH="$fakebin" "$CHECK" --command 'cd projects/foo' 2>&1); rc=$?
  expect_code 0 "$rc" "transport must fail open when node is unavailable"
  [ -z "$out" ] || fail "transport produced output without node: $out"
  pass "cd-guard: fails open (never blocks) when node is missing"
}

test_fail_open_missing_jq_on_stdin() {
  local fakebin tool tool_path out rc
  fakebin=$(fm_fakebin "$TMP_ROOT/nojq")
  for tool in bash sh git dirname cat printf sed tr node; do
    tool_path=$(command -v "$tool") || continue
    ln -s "$tool_path" "$fakebin/$tool"
  done
  # jq deliberately absent: the stdin transport cannot extract the command.
  out=$(printf '{"tool_input":{"command":"cd projects/foo"}}' | PATH="$fakebin" "$CHECK" 2>&1); rc=$?
  expect_code 0 "$rc" "stdin transport must fail open when jq is unavailable"
  [ -z "$out" ] || fail "transport produced output without jq on the stdin path: $out"
  pass "cd-guard: fails open on the stdin path when jq is missing"
}

# --- prefilter fast path ----------------------------------------------------

test_prefilter_skips_node_without_cd_substring() {
  local dir fakebin marker tool tool_path out rc
  dir="$TMP_ROOT/prefilter"
  make_primary_fixture "$dir" >/dev/null
  fakebin=$(fm_fakebin "$TMP_ROOT/prefilter-fake")
  marker="$TMP_ROOT/prefilter-node-called"
  for tool in bash sh git dirname cat printf sed tr jq; do
    tool_path=$(command -v "$tool") || continue
    ln -s "$tool_path" "$fakebin/$tool"
  done
  cat > "$fakebin/node" <<EOF
#!/usr/bin/env bash
: > "$marker"
exit 0
EOF
  chmod +x "$fakebin/node"
  # No cd/pushd/popd substring: the prefilter must fast-allow before scoping or
  # the policy runtime is ever consulted.
  out=$(PATH="$fakebin" "$dir/bin/fm-cd-pretool-check.sh" --command 'git status' 2>&1); rc=$?
  expect_code 0 "$rc" "prefilter must fast-allow a command with no cd/pushd/popd substring"
  [ -z "$out" ] || fail "prefilter fast-allow produced output: $out"
  [ ! -e "$marker" ] || fail "prefilter fast-allow still invoked the node policy owner"
  pass "cd-guard: prefilter fast-allows (skips node) when no cd/pushd/popd substring is present"
}

# --- policy CLI contract ----------------------------------------------------

test_policy_cli_direct() {
  local policy
  policy="$ROOT/bin/fm-cd-command-policy.mjs"
  [ "$(node "$policy" --command 'cd projects/foo' | cut -f1)" = deny ] \
    || fail "policy CLI must deny a bare top-level cd"
  [ "$(node "$policy" --command 'git -C projects/foo status')" = allow ] \
    || fail "policy CLI must allow git -C"
  [ "$(node "$policy" --command '(cd projects/foo && pwd)')" = allow ] \
    || fail "policy CLI must allow a subshell-local cd"
  [ "$(node "$policy")" = allow ] \
    || fail "policy CLI must allow when no command is supplied"
  [ "$(node "$policy" --home "$PRIMARY" --command "cd $PRIMARY")" = allow ] \
    || fail "policy CLI must allow a literal absolute cd to the --home path"
  [ "$(node "$policy" --command "cd $PRIMARY" | cut -f1)" = deny ] \
    || fail "policy CLI without --home must exempt no cd target"
  pass "cd-guard: fm-cd-command-policy.mjs CLI honors the deny/allow output contract"
}

# --- per-harness wiring -----------------------------------------------------

# Delegated to bin/fm-lint.sh, the single owner of the lint definition including
# --external-sources; calling the linter directly here would be a second copy of
# that definition, and would disagree the moment this checker sourced a shared
# library.
test_scripts_are_shellcheck_clean() {
  local out
  command -v shellcheck >/dev/null 2>&1 || { pass "shellcheck not installed, skipping"; return; }
  out=$("$ROOT/bin/fm-lint.sh" "$ROOT/bin/fm-cd-pretool-check.sh" 2>&1) \
    || fail "bin/fm-cd-pretool-check.sh is not lint-clean under the pinned definition: $out"
  pass "bin/fm-cd-pretool-check.sh is clean under bin/fm-lint.sh"
}

test_full_acceptance_matrix
test_fires_in_secondmate_home
test_inert_in_child_worktree
test_inert_when_not_firstmate_repo
test_inert_when_not_a_git_repo
test_e2e_cwd_leak_regression
test_rewrite_output_shape
test_rewrite_forms
test_rewrite_is_valid_bash_and_scoped
test_rewrite_not_applied_to_other_shapes
test_rewrite_only_with_claude_payload
test_policy_cli_rewrite
test_fail_open_empty_stdin
test_fail_open_unparseable_json
test_fail_open_missing_node
test_fail_open_missing_jq_on_stdin
test_prefilter_skips_node_without_cd_substring
test_policy_cli_direct
test_scripts_are_shellcheck_clean
