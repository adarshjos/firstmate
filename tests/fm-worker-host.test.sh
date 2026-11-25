#!/usr/bin/env bash
# Behavior tests for bin/fm-worker-host.sh, the script a remote worker host
# runs on behalf of the parent home. Everything runs in a temp home with fake
# tools on PATH; no real hc, VM, or network is involved.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-worker-host)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
HOST="$ROOT/bin/fm-worker-host.sh"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

sha() { printf '%b' "$1" | shasum -a 256 | awk '{print $1}'; }
EMPTY_SHA=$(sha '')

new_home() { # <name> -> echoes a fresh home with the marker
  local h="$TMP_ROOT/$1"
  mkdir -p "$h/state" "$h/data" "$h/config"
  printf 'machine=agent-host\nparent_tag=abc123\n' > "$h/.fm-worker-host"
  printf '%s' "$h"
}

run_host() { # <home> <verb> [args...]
  local h=$1; shift
  FM_HOME="$h" FM_WORKER_HOST_POLL_SECONDS=0.05 "$HOST" "$@"
}


test_refusal_without_the_marker() {
  BARE="$TMP_ROOT/bare-home"
  mkdir -p "$BARE/state"
  for verb in "doctor" "sync-code abc" "ensure-project p /x" "inbox-put t1 001.msg" "wait t1 0 $EMPTY_SHA 0"; do
    OUT=$(run_host "$BARE" $verb </dev/null 2>&1); RC=$?
    [ "$RC" -ne 0 ] || fail "$verb ran without the marker"
    assert_contains "$OUT" '.fm-worker-host' "$verb refusal did not name the marker"
  done
  OUT=$(FM_HOME="$BARE" "$HOST" bogus 2>&1); RC=$?
  [ "$RC" -ne 0 ] || fail "an unknown verb exited 0"
  pass "every verb except setup refuses without the marker"
}

test_setup() {
  S="$TMP_ROOT/setup-home"
  mkdir -p "$S"
  run_host "$S" setup --machine agent-host --parent-tag abc123 >/dev/null 2>&1 || fail "setup failed"
  assert_grep 'machine=agent-host' "$S/.fm-worker-host" 'marker lacks the machine'
  assert_grep 'parent_tag=abc123' "$S/.fm-worker-host" 'marker lacks the parent tag'
  assert_equals hc "$(tr -d '\n' < "$S/config/backend")" 'setup did not pin the hc backend'
  assert_equals manual "$(tr -d '\n' < "$S/config/backlog-backend")" 'setup did not turn the backlog gate off'
  assert_line "$S/config/launch-env-allowlist" ANTHROPIC_BASE_URL 'allowlist lacks the gateway name'
  assert_no_regex '/Users/|SSH_AUTH_SOCK|JAVA_HOME|NVM_DIR' "$S/config/launch-env-allowlist" 'allowlist forwards Mac-only names'
  run_host "$S" setup --machine agent-host --parent-tag abc123 >/dev/null 2>&1 || fail "a repeat setup with the same identity failed"
  OUT=$(run_host "$S" setup --machine other --parent-tag abc123 2>&1); RC=$?
  [ "$RC" -ne 0 ] || fail "setup rewrote the marker for a different machine"
  assert_grep 'machine=agent-host' "$S/.fm-worker-host" 'a refused setup changed the marker'
  OUT=$(run_host "$TMP_ROOT/none" setup --machine 'bad name' --parent-tag abc 2>&1); RC=$?
  [ "$RC" -ne 0 ] || fail "setup accepted a machine name with a space"
  pass "setup seeds the host home, is idempotent, and never rewrites the identity"
}

test_doctor() {
  D=$(new_home doctor-home)
  FB="$TMP_ROOT/doctor-bin"
  mkdir -p "$FB" "$TMP_ROOT/doctor-user/.claude" "$D/projects/alpha"
  for t in treehouse claude; do printf '#!/bin/sh\necho "%s 1.0"\n' "$t" > "$FB/$t"; done
  printf '#!/bin/sh\necho "hc 0.1.22"\n' > "$FB/hc"
  printf '#!/bin/sh\n[ "$1 $2" = "auth status" ] && exit 0\necho gh 2.0\n' > "$FB/gh"
  chmod +x "$FB"/*
  ln -s "$(command -v jq)" "$FB/jq"
  ln -s "$(command -v git)" "$FB/git"
  printf '{"apiKeyHelper":"cat /home/agent/.token"}\n' > "$TMP_ROOT/doctor-user/.claude/settings.json"
  doctor() { PATH="$FB:/usr/bin:/bin" HOME="$TMP_ROOT/doctor-user" run_host "$D" doctor 2>&1; }
  OUT=$(doctor); RC=$?
  [ "$RC" -eq 0 ] || fail "doctor failed with every tool present: $OUT"
  for c in git jq hc treehouse claude gh key-helper projects; do
    assert_contains "$OUT" "$c " "doctor printed no line for $c"
  done
  assert_contains "$OUT" 'hc ok 0.1.22' 'doctor did not report the hc version'
  assert_contains "$OUT" 'projects ok 1' 'doctor did not count the project clone'
  rm "$FB/claude"
  OUT=$(doctor); RC=$?
  [ "$RC" -ne 0 ] || fail "doctor passed without claude"
  assert_contains "$OUT" 'claude missing' 'doctor did not flag the missing harness'
  rm "$TMP_ROOT/doctor-user/.claude/settings.json"
  OUT=$(doctor)
  assert_contains "$OUT" 'key-helper missing' 'doctor did not flag the missing key helper'
  pass "doctor prints one line per check and exits non-zero on a missing one"
}

test_sync_code() {
  SRC="$TMP_ROOT/code-src"
  git init -q -b main "$SRC"
  git -C "$SRC" commit -q --allow-empty -m c1
  git clone -q "$SRC" "$TMP_ROOT/code-root"
  git -C "$SRC" commit -q --allow-empty -m c2
  C2=$(git -C "$SRC" rev-parse HEAD)
  C1=$(git -C "$SRC" rev-parse HEAD~1)
  SC=$(new_home sync-home)
  sync_code() { FM_WORKER_HOST_CODE_ROOT="$TMP_ROOT/code-root" run_host "$SC" sync-code "$@" 2>&1; }
  OUT=$(sync_code "$C2") || fail "sync-code did not fetch a commit that is on origin: $OUT"
  assert_equals "$C2" "$(git -C "$TMP_ROOT/code-root" rev-parse HEAD)" 'sync-code did not check out the commit from origin'
  assert_contains "$OUT" "head=$C2" 'sync-code did not print the resulting head'
  OUT=$(sync_code "$C1") || fail "sync-code could not move back to a known commit"
  assert_equals "$C1" "$(git -C "$TMP_ROOT/code-root" rev-parse HEAD)" 'sync-code did not move to the older commit'
  git -C "$SRC" commit -q --allow-empty -m c3
  C3=$(git -C "$SRC" rev-parse HEAD)
  git -C "$TMP_ROOT/code-root" remote set-url origin "$TMP_ROOT/missing-origin"
  OUT=$(sync_code "$C3"); RC=$?
  [ "$RC" -ne 0 ] || fail "sync-code accepted a commit it could not find"
  BUNDLE="$TMP_ROOT/c3.bundle"
  git -C "$SRC" bundle create "$BUNDLE" main "^$C2" >/dev/null 2>&1
  OUT=$(sync_code "$C3" "$BUNDLE") || fail "sync-code did not take the commit from a bundle: $OUT"
  assert_equals "$C3" "$(git -C "$TMP_ROOT/code-root" rev-parse HEAD)" 'sync-code did not check out the bundled commit'
  # The Mac bundles origin/main..HEAD, which carries a HEAD ref and no branch.
  git clone -q "$SRC" "$TMP_ROOT/mac-code"
  git -C "$TMP_ROOT/mac-code" commit -q --allow-empty -m c4
  C4=$(git -C "$TMP_ROOT/mac-code" rev-parse HEAD)
  git -C "$TMP_ROOT/mac-code" bundle create "$TMP_ROOT/c4.bundle" origin/main..HEAD >/dev/null 2>&1
  assert_equals "" "$(git -C "$TMP_ROOT/mac-code" bundle list-heads "$TMP_ROOT/c4.bundle" | grep -v ' HEAD$' || true)" 'the Mac-style bundle must carry only HEAD'
  OUT=$(sync_code "$C4" "$TMP_ROOT/c4.bundle") || fail "sync-code did not take the commit from a Mac-style bundle: $OUT"
  assert_equals "$C4" "$(git -C "$TMP_ROOT/code-root" rev-parse HEAD)" 'sync-code did not check out the commit from a Mac-style bundle'
  OUT=$(sync_code "$C3" "$TMP_ROOT/c4.bundle") || fail "sync-code could not return to an older commit with a bundle given: $OUT"
  OUT=$(sync_code "$C4" "$TMP_ROOT/no-such.bundle"); RC=$?
  [ "$RC" -eq 0 ] || fail "sync-code must not need the bundle for a commit it already has"
  git -C "$TMP_ROOT/code-root" checkout -q --detach "$C3"
  C5=$(git -C "$TMP_ROOT/mac-code" commit-tree -m c5 -p "$C4" "$(git -C "$TMP_ROOT/mac-code" rev-parse "$C4^{tree}")")
  OUT=$(sync_code "$C5" "$TMP_ROOT/c4.bundle"); RC=$?
  [ "$RC" -ne 0 ] || fail "sync-code accepted a commit the bundle does not hold"
  assert_contains "$OUT" 'is not available' 'the missing commit is named'
  OUT=$(sync_code 'not-a-sha'); RC=$?
  [ "$RC" -ne 0 ] || fail "sync-code accepted a non-hex revision"
  OUT=$(sync_code '--upload-pack=x'); RC=$?
  [ "$RC" -ne 0 ] || fail "sync-code accepted an option-looking revision"
  printf 'x\n' >> "$TMP_ROOT/code-root/tracked.txt"
  git -C "$TMP_ROOT/code-root" add tracked.txt
  OUT=$(sync_code "$C1"); RC=$?
  [ "$RC" -ne 0 ] || fail "sync-code moved a dirty code tree"
  assert_equals "$C3" "$(git -C "$TMP_ROOT/code-root" rev-parse HEAD)" 'a refused sync-code still moved the head'
  pass "sync-code checks out a commit from origin or a bundle and refuses bad input"
}

test_ensure_project() {
  PS=$(new_home project-home)
  ORIGIN="$TMP_ROOT/proj-origin"
  git init -q -b main "$ORIGIN"
  git -C "$ORIGIN" commit -q --allow-empty -m p1
  OUT=$(run_host "$PS" ensure-project alpha "$ORIGIN" 2>&1) || fail "ensure-project could not clone: $OUT"
  [ -d "$PS/projects/alpha/.git" ] || fail "ensure-project made no clone"
  git -C "$ORIGIN" commit -q --allow-empty -m p2
  OUT=$(run_host "$PS" ensure-project alpha "$ORIGIN" 2>&1) || fail "ensure-project could not refresh: $OUT"
  assert_equals "$(git -C "$ORIGIN" rev-parse HEAD)" "$(git -C "$PS/projects/alpha" rev-parse origin/main)" 'ensure-project did not fetch the new commit'
  OUT=$(run_host "$PS" ensure-project alpha "$TMP_ROOT/other-origin" 2>&1); RC=$?
  [ "$RC" -ne 0 ] || fail "ensure-project accepted a different origin for an existing clone"
  for bad in '../escape' 'a/b' '.hidden' '-x' ''; do
    OUT=$(run_host "$PS" ensure-project "$bad" "$ORIGIN" 2>&1); RC=$?
    [ "$RC" -ne 0 ] || fail "ensure-project accepted the name '$bad'"
  done
  OUT=$(run_host "$PS" ensure-project beta '--upload-pack=x' 2>&1); RC=$?
  [ "$RC" -ne 0 ] || fail "ensure-project accepted an option-looking origin"
  [ ! -e "$PS/projects/beta" ] || fail "a refused ensure-project left a directory"
  pass "ensure-project clones, refreshes, and refuses a changed origin or a bad name"
}

test_ensure_project_uses_the_token_without_exposing_it() {
  local h origin fake real token=ghp_FAKEclonetoken0123456789 log out
  h=$(new_home clone-token-home)
  origin="$TMP_ROOT/clone-token-origin"
  git init -q -b main "$origin"
  git -C "$origin" commit -q --allow-empty -m p1
  real=$(command -v git)
  fake="$TMP_ROOT/clone-token-bin"; log="$TMP_ROOT/clone-token.log"
  mkdir -p "$fake"; : > "$log"
  cat > "$fake/git" <<SH
#!/bin/sh
printf 'ARGS %s\n' "\$*" >> "$log"
[ "\${GH_TOKEN:-}" != "$token" ] || printf 'ENV-TOKEN-SET\n' >> "$log"
exec "$real" "\$@"
SH
  chmod +x "$fake/git"
  mkdir -p "$TMP_ROOT/clone-token-shm"
  printf '%s' "$token" > "$TMP_ROOT/clone-token-shm/gh-token"
  out=$(PATH="$fake:$PATH" FM_WORKER_GH_TOKEN_FILE="$TMP_ROOT/clone-token-shm/gh-token" run_host "$h" ensure-project alpha "$origin" 2>&1) \
    || fail "ensure-project with a token failed: $out"
  out=$(PATH="$fake:$PATH" FM_WORKER_GH_TOKEN_FILE="$TMP_ROOT/clone-token-shm/gh-token" run_host "$h" ensure-project alpha "$origin" 2>&1) \
    || fail "ensure-project fetch with a token failed: $out"
  assert_contains "$(grep -c ENV-TOKEN-SET "$log")" 2 "the clone and the fetch both ran with GH_TOKEN set"
  assert_contains "$(cat "$log")" "credential.helper=!gh auth git-credential" "git is pointed at gh for credentials"
  assert_not_contains "$(cat "$log")" "$token" "the token is in no git argument"
  assert_not_contains "$(git -C "$h/projects/alpha" config --list)" "$token" "the clone's config holds no token"
  assert_not_contains "$(git -C "$h/projects/alpha" remote get-url origin)" "$token" "the origin URL holds no token"
  : > "$log"
  out=$(PATH="$fake:$PATH" run_host "$h" ensure-project alpha "$origin" 2>&1) || fail "ensure-project without a token failed: $out"
  assert_not_contains "$(cat "$log")" "ENV-TOKEN-SET" "no token file means no GH_TOKEN"
  assert_not_contains "$(cat "$log")" "credential.helper" "no token file means no credential override"
  pass "ensure-project reads the token file into GH_TOKEN for git only"
}

test_inbox_put() {
  IH=$(new_home inbox-home)
  put() { printf '%s' "$3" | run_host "$IH" inbox-put "$1" "$2"; }
  REC1=$(put t1 001.msg $'steer one\nline two\n') || fail "inbox-put failed"
  [ -f "$IH/state/t1.inbox/$REC1" ] || fail "inbox-put named a record that does not exist: $REC1"
  # shellcheck disable=SC1091
  . "$ROOT/bin/fm-task-inbox-lib.sh"
  BODY=$(fm_task_inbox_body "$IH/state/t1.inbox/$REC1"; printf x); BODY=${BODY%x}
  [ "$BODY" = $'steer one\nline two\n' ] || fail "inbox-put changed the body: $(printf %q "$BODY")"
  REC1B=$(put t1 001.msg $'steer one\nline two\n') || fail "a repeated inbox-put failed"
  assert_equals "$REC1" "$REC1B" 'a repeated inbox-put made a second record'
  REC2=$(put t1 002.msg 'steer two') || fail "a second inbox-put failed"
  [ "$REC2" != "$REC1" ] || fail "a different body reused the first record"
  COUNT=$(find "$IH/state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  assert_equals 2 "$COUNT" 'the inbox did not hold exactly two records'
  OUT=$(put t1 'bad name' x 2>&1); RC=$?
  [ "$RC" -ne 0 ] || fail "inbox-put accepted a bad record name"
  OUT=$(put '../t1' 003.msg x 2>&1); RC=$?
  [ "$RC" -ne 0 ] || fail "inbox-put accepted a traversal task id"
  pass "inbox-put writes through the idempotent writer and refuses bad names"
}

test_wait() {
  W=$(new_home wait-home)
  wait_json() { # <offset> <prefix> <seconds> [snapshot]
    run_host "$W" wait t1 "$1" "$2" "$3" ${4:+"$4"}
  }
  STATUS="$W/state/t1.status"

  # idle: nothing appended
  OUT=$(wait_json 0 "$EMPTY_SHA" 0) || fail "an idle wait failed"
  assert_equals idle "$(printf '%s' "$OUT" | jq -r .status)" 'an idle wait did not report idle'
  assert_equals false "$(printf '%s' "$OUT" | jq -r .report_exists)" 'report_exists was true with no report'
  assert_equals '[]' "$(printf '%s' "$OUT" | jq -c .acknowledged)" 'acknowledged was not empty'
  assert_equals null "$(printf '%s' "$OUT" | jq -c .busy_state)" 'busy_state was not null with no file'
  assert_equals null "$(printf '%s' "$OUT" | jq -c .turn_ended)" 'turn_ended was not null with no file'

  # delta
  printf 'working [at=1]: one\n' > "$STATUS"
  OUT=$(wait_json 0 "$EMPTY_SHA" 3) || fail "a delta wait failed"
  assert_equals delta "$(printf '%s' "$OUT" | jq -r .status)" 'a grown log did not report a delta'
  assert_equals 20 "$(printf '%s' "$OUT" | jq -r .delta.to_offset)" 'the delta end offset is wrong'
  assert_equals "$(sha 'working [at=1]: one\n')" "$(printf '%s' "$OUT" | jq -r .delta.payload_sha256)" 'the payload hash is wrong'
  assert_equals 'working [at=1]: one' "$(printf '%s' "$OUT" | jq -r .delta.payload_b64 | base64 -d)" 'the payload does not decode'
  PREFIX1=$(sha 'working [at=1]: one\n')

  # an incomplete tail is withheld
  printf 'working [at=2]: par' >> "$STATUS"
  OUT=$(wait_json 20 "$PREFIX1" 0) || fail "a partial-line wait failed"
  assert_equals idle "$(printf '%s' "$OUT" | jq -r .status)" 'a partial line was returned'
  printf 'tial\n' >> "$STATUS"
  OUT=$(wait_json 20 "$PREFIX1" 3) || fail "a completed-line wait failed"
  assert_equals 'working [at=2]: partial' "$(printf '%s' "$OUT" | jq -r .delta.payload_b64 | base64 -d)" 'the completed line is wrong'

  # continuity break
  OUT=$(wait_json 20 "$(sha 'something else\n')" 3) || fail "a continuity wait failed"
  assert_equals continuity-broken "$(printf '%s' "$OUT" | jq -r .status)" 'a changed prefix did not break continuity'
  assert_equals prefix-changed "$(printf '%s' "$OUT" | jq -r .delta.reason)" 'the continuity reason is wrong'
  printf 'short\n' > "$STATUS"
  OUT=$(wait_json 20 "$PREFIX1" 3) || fail "a truncation wait failed"
  assert_equals truncated "$(printf '%s' "$OUT" | jq -r .delta.reason)" 'a shortened log did not report truncated'
  rm -f "$STATUS"
  OUT=$(wait_json 20 "$PREFIX1" 3) || fail "a missing-log wait failed"
  assert_equals missing "$(printf '%s' "$OUT" | jq -r .delta.reason)" 'a vanished log did not report missing'

  # snapshot: report, busy state, turn-ended stamp, acknowledgements
  OUT=$(wait_json 0 "$EMPTY_SHA" 0)
  SNAP=$(printf '%s' "$OUT" | jq -r .snapshot_sha)
  [ -n "$SNAP" ] && [ "$SNAP" != null ] || fail "no snapshot hash was reported"
  OUT=$(wait_json 0 "$EMPTY_SHA" 0 "$SNAP") || fail "a wait with an unchanged snapshot failed"
  assert_equals idle "$(printf '%s' "$OUT" | jq -r .status)" 'an unchanged snapshot did not stay idle'
  printf 'busy 3\n' > "$W/state/t1.busy-state"
  OUT=$(wait_json 0 "$EMPTY_SHA" 3 "$SNAP") || fail "a busy-state wait failed"
  assert_equals snapshot "$(printf '%s' "$OUT" | jq -r .status)" 'a busy-state change did not return at once'
  assert_equals '"busy 3\n"' "$(printf '%s' "$OUT" | jq -c .busy_state)" 'busy_state did not carry the file contents'
  SNAP2=$(printf '%s' "$OUT" | jq -r .snapshot_sha)
  [ "$SNAP2" != "$SNAP" ] || fail "the snapshot hash did not change"

  ( sleep 0.3; : > "$W/state/t1.turn-ended" ) &
  OUT=$(wait_json 0 "$EMPTY_SHA" 5 "$SNAP2") || fail "a turn-ended wait failed"
  wait
  assert_equals snapshot "$(printf '%s' "$OUT" | jq -r .status)" 'a new turn-ended stamp did not wake the wait'
  STAMP=$(printf '%s' "$OUT" | jq -r .turn_ended)
  case "$STAMP" in ''|null|*[!0-9]*) fail "turn_ended is not a number: $STAMP" ;; esac
  SNAP3=$(printf '%s' "$OUT" | jq -r .snapshot_sha)

  mkdir -p "$W/data/t1"
  printf '# report\n' > "$W/data/t1/report.md"
  OUT=$(wait_json 0 "$EMPTY_SHA" 3 "$SNAP3") || fail "a report wait failed"
  assert_equals true "$(printf '%s' "$OUT" | jq -r .report_exists)" 'the report was not reported'
  SNAP4=$(printf '%s' "$OUT" | jq -r .snapshot_sha)

  printf 'steer' | run_host "$W" inbox-put t1 007.msg >/dev/null || fail "inbox-put for the ack test failed"
  OUT=$(wait_json 0 "$EMPTY_SHA" 3 "$SNAP4") || fail "an inbox wait failed"
  assert_equals '[]' "$(printf '%s' "$OUT" | jq -c .acknowledged)" 'a pending record was reported acknowledged'
  SNAP5=$(printf '%s' "$OUT" | jq -r .snapshot_sha)
  HOSTREC=$(find "$W/state/t1.inbox" -maxdepth 1 -name '*.msg' | head -1)
  mv "$HOSTREC" "$W/state/t1.inbox/handled/"
  OUT=$(wait_json 0 "$EMPTY_SHA" 3 "$SNAP5") || fail "an acknowledgement wait failed"
  assert_equals '["007.msg"]' "$(printf '%s' "$OUT" | jq -c .acknowledged)" 'the acknowledgement did not use the parent record name'
  pass "wait reports deltas, continuity breaks, and snapshot changes as one JSON object"
}

test_bad_wait_arguments() {
  for args in "t1 x $EMPTY_SHA 0" "t1 0 nothex 0" "t1 0 $EMPTY_SHA 301" "../t1 0 $EMPTY_SHA 0" "t1 0 $EMPTY_SHA"; do
    # shellcheck disable=SC2086
    OUT=$(run_host "$W" wait $args 2>&1); RC=$?
    [ "$RC" -ne 0 ] || fail "wait accepted: $args"
  done
  pass "wait refuses malformed arguments"
}

tok_host() { # <home> <root> <fstype> <verb> [args...]
  local h=$1 root=$2 fs=$3; shift 3
  FM_HOME="$h" FM_WORKER_HOST_TOKEN_ROOT="$root" FM_WORKER_HOST_TOKEN_FSTYPE="$fs" "$HOST" "$@"
}

mode_of() { if stat -c '%a' "$1" >/dev/null 2>&1; then stat -c '%a' "$1"; else stat -f '%Lp' "$1"; fi; }

test_gh_token_prepare_makes_a_private_memory_file() {
  local h root out
  h=$(new_home tok-prepare); root="$TMP_ROOT/tok-prepare-shm"; mkdir -p "$root"
  out=$(tok_host "$h" "$root" tmpfs gh-token-prepare t1 2>&1) || fail "prepare failed: $out"
  assert_equals "path=$root/fm-t1/gh-token" "$out" "prepare prints the file path"
  assert_equals 700 "$(mode_of "$root/fm-t1")" "the directory is 0700"
  assert_equals 600 "$(mode_of "$root/fm-t1/gh-token")" "the file is 0600"
  [ ! -s "$root/fm-t1/gh-token" ] || fail "prepare must create an empty file"
  tok_host "$h" "$root" tmpfs gh-token-prepare t1 >/dev/null 2>&1 || fail "a repeat prepare must succeed"
  pass "gh-token-prepare creates a 0700 directory and an empty 0600 file"
}

test_gh_token_prepare_refuses_disk_backed_storage() {
  local h root out rc=0
  h=$(new_home tok-disk); root="$TMP_ROOT/tok-disk-shm"; mkdir -p "$root"
  out=$(tok_host "$h" "$root" ext4 gh-token-prepare t1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "prepare must refuse a disk-backed root"
  assert_contains "$out" "not memory-backed" "the refusal names the reason"
  [ ! -e "$root/fm-t1" ] || fail "a refused prepare must create nothing"
  out=$(tok_host "$h" "$TMP_ROOT/tok-missing-shm" tmpfs gh-token-prepare t1 2>&1) && fail "prepare must refuse a missing root"
  assert_contains "$out" "not a writable directory" "a missing root is named"
  pass "gh-token-prepare refuses a root that is not writable tmpfs"
}

test_gh_token_verify_checks_mode_owner_and_content() {
  local h root out rc=0
  h=$(new_home tok-verify); root="$TMP_ROOT/tok-verify-shm"; mkdir -p "$root"
  tok_host "$h" "$root" tmpfs gh-token-prepare t1 >/dev/null || fail "prepare failed"
  out=$(tok_host "$h" "$root" tmpfs gh-token-verify t1 2>&1) && fail "an empty file must not verify"
  assert_contains "$out" "empty" "an empty file is named"
  printf 'fake-value\n' > "$root/fm-t1/gh-token"
  out=$(tok_host "$h" "$root" tmpfs gh-token-verify t1 2>&1) || fail "a filled private file must verify: $out"
  assert_equals ok "$out" "verify prints ok"
  chmod 644 "$root/fm-t1/gh-token"
  out=$(tok_host "$h" "$root" tmpfs gh-token-verify t1 2>&1) && fail "a 0644 file must not verify"
  assert_contains "$out" "mode" "the loose mode is named"
  chmod 600 "$root/fm-t1/gh-token"; chmod 755 "$root/fm-t1"
  out=$(tok_host "$h" "$root" tmpfs gh-token-verify t1 2>&1) && fail "a 0755 directory must not verify"
  chmod 700 "$root/fm-t1"
  assert_not_contains "$out" "fake-value" "verify never prints the content"
  pass "gh-token-verify demands a 0700 directory, a 0600 non-empty file, and prints no content"
}

test_gh_token_clear_removes_the_directory() {
  local h root
  h=$(new_home tok-clear); root="$TMP_ROOT/tok-clear-shm"; mkdir -p "$root"
  tok_host "$h" "$root" tmpfs gh-token-prepare t1 >/dev/null || fail "prepare failed"
  tok_host "$h" "$root" tmpfs gh-token-prepare t2 >/dev/null || fail "prepare failed"
  tok_host "$h" "$root" tmpfs gh-token-clear t1 >/dev/null || fail "clear failed"
  [ ! -e "$root/fm-t1" ] || fail "clear left the directory"
  [ -d "$root/fm-t2" ] || fail "clear removed another task's directory"
  tok_host "$h" "$root" tmpfs gh-token-clear t1 >/dev/null || fail "clearing a missing directory must succeed"
  pass "gh-token-clear removes only the named task's directory"
}

test_gh_token_prepare_sweeps_only_stale_token_directories() {
  local h root
  h=$(new_home tok-sweep); root="$TMP_ROOT/tok-sweep-shm"; mkdir -p "$root/fm-old" "$root/fm-other" "$root/unrelated"
  printf 'x' > "$root/fm-old/gh-token"
  printf 'x' > "$root/fm-other/notes"
  printf 'x' > "$root/unrelated/gh-token"
  # The default one-day age leaves a fresh directory alone; zero minutes sweeps it.
  tok_host "$h" "$root" tmpfs gh-token-prepare t1 >/dev/null || fail "prepare failed"
  [ -d "$root/fm-old" ] || fail "a directory younger than a day was swept"
  FM_WORKER_HOST_TOKEN_MAX_MIN=0 tok_host "$h" "$root" tmpfs gh-token-prepare t1 >/dev/null || fail "prepare failed"
  [ ! -e "$root/fm-old" ] || fail "a stale token directory was not swept"
  [ -d "$root/fm-other" ] || fail "a directory without a gh-token file was swept"
  [ -d "$root/unrelated" ] || fail "a directory outside the fm-* names was swept"
  [ -f "$root/fm-t1/gh-token" ] || fail "the sweep removed the task's own fresh directory"
  pass "the sweep removes only stale fm-*/gh-token directories and never the new one"
}

# A stateful fake hc: <dir>/term/<address> holds one terminal's task label.
make_abort_hc() { # <dir>
  mkdir -p "$1/bin" "$1/term"
  cat > "$1/bin/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
{ printf 'HC_SESSION=%s' "${HC_SESSION:-}"; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$D/log"
case "${1:-}" in
  ls)
    [ ! -f "$D/ls.fail" ] || exit 1
    task=''
    for a in "$@"; do case "$a" in firstmate.task=*) task=${a#firstmate.task=} ;; esac; done
    printf '{"terminals":['
    sep=''
    for f in "$D"/term/*; do
      [ -e "$f" ] || continue
      [ "$(cat "$f")" = "$task" ] || continue
      printf '%s{"address":"%s"}' "$sep" "$(basename "$f")"
      sep=,
    done
    printf ']}\n'
    ;;
  kill) : ;;
  rm) [ -f "$D/rm.stuck" ] || rm -f "$D/term/${!#}" ;;
esac
SH
  chmod +x "$1/bin/hc"
}

test_spawn_abort_closes_the_tasks_terminal_and_the_token_directory() {
  local h d root out tag log rc=0
  h=$(new_home abort-ok); d="$TMP_ROOT/abort-ok-hc"; root="$TMP_ROOT/abort-ok-shm"
  make_abort_hc "$d"
  mkdir -p "$root/fm-t1" "$root/fm-t2"
  printf 'x' > "$root/fm-t1/gh-token"
  printf 'fm-t1' > "$d/term/t7"
  printf 'fm-t2' > "$d/term/t8"
  out=$(FAKE_HC_DIR="$d" FM_HC_BIN="$d/bin/hc" HC_SESSION=fm-worker FM_WORKER_HOST_TOKEN_ROOT="$root" run_host "$h" spawn-abort t1 2>&1) \
    || fail "spawn-abort failed: $out"
  assert_equals "record=absent" "$out" "spawn-abort reports no record"
  [ ! -e "$d/term/t7" ] || fail "the task's terminal is still there"
  [ -e "$d/term/t8" ] || fail "another task's terminal was closed"
  [ ! -e "$root/fm-t1" ] || fail "the token directory is still there"
  [ -d "$root/fm-t2" ] || fail "another task's token directory was removed"
  log=$(cat "$d/log")
  tag=$(FM_HOME="$h" FM_ROOT="$ROOT" bash -c '. "$FM_ROOT/bin/fm-backend-hometag-lib.sh" && fm_backend_hometag')
  assert_contains "$log" "firstmate.home=$tag" "the lookup is scoped to this home"
  assert_contains "$log" "HC_SESSION=fm-worker" "the host session is used"
  out=$(FAKE_HC_DIR="$d" FM_HC_BIN="$d/bin/hc" FM_WORKER_HOST_TOKEN_ROOT="$root" run_host "$h" spawn-abort t1 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a repeat spawn-abort must succeed: $out"
  pass "spawn-abort closes only the task's terminal and token directory, and repeats safely"
}

test_spawn_abort_leaves_a_task_with_a_record_to_teardown() {
  local h d out
  h=$(new_home abort-rec); d="$TMP_ROOT/abort-rec-hc"
  make_abort_hc "$d"
  printf 'fm-t1' > "$d/term/t7"
  printf 'hc_terminal=t7\n' > "$h/state/t1.meta"
  out=$(FAKE_HC_DIR="$d" FM_HC_BIN="$d/bin/hc" run_host "$h" spawn-abort t1 2>&1) || fail "spawn-abort failed: $out"
  assert_equals "record=present" "$out" "spawn-abort reports the record"
  [ -e "$d/term/t7" ] || fail "a terminal with a task record was closed"
  pass "spawn-abort leaves a task that has a record to teardown"
}

test_spawn_abort_reports_a_terminal_it_cannot_remove() {
  local h d root out rc=0
  h=$(new_home abort-stuck); d="$TMP_ROOT/abort-stuck-hc"; root="$TMP_ROOT/abort-stuck-shm"
  make_abort_hc "$d"
  mkdir -p "$root/fm-t1"
  printf 'x' > "$root/fm-t1/gh-token"
  printf 'fm-t1' > "$d/term/t7"
  : > "$d/rm.stuck"
  out=$(FAKE_HC_DIR="$d" FM_HC_BIN="$d/bin/hc" FM_WORKER_HOST_TOKEN_ROOT="$root" run_host "$h" spawn-abort t1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a terminal that stays must fail the abort"
  assert_contains "$out" "still present" "the leftover is named"
  rm -f "$d/rm.stuck"
  : > "$d/ls.fail"
  out=$(FAKE_HC_DIR="$d" FM_HC_BIN="$d/bin/hc" FM_WORKER_HOST_TOKEN_ROOT="$root" run_host "$h" spawn-abort t1 2>&1) && fail "an unreadable hc must fail the abort"
  assert_contains "$out" "hc ls failed" "the unreadable lookup is named"
  out=$(run_host "$h" spawn-abort 'bad id' 2>&1) && fail "a bad task id must be refused"
  pass "spawn-abort fails loudly on a terminal it cannot remove, an unreadable hc and a bad id"
}

fm_test_run test_refusal_without_the_marker test_setup test_doctor test_sync_code test_ensure_project test_ensure_project_uses_the_token_without_exposing_it test_inbox_put test_wait test_bad_wait_arguments \
  test_gh_token_prepare_makes_a_private_memory_file test_gh_token_prepare_refuses_disk_backed_storage \
  test_gh_token_verify_checks_mode_owner_and_content test_gh_token_clear_removes_the_directory \
  test_gh_token_prepare_sweeps_only_stale_token_directories \
  test_spawn_abort_closes_the_tasks_terminal_and_the_token_directory \
  test_spawn_abort_leaves_a_task_with_a_record_to_teardown \
  test_spawn_abort_reports_a_terminal_it_cannot_remove
