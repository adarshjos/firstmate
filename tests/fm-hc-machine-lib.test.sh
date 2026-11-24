#!/usr/bin/env bash
# tests/fm-hc-machine-lib.test.sh - fake-hc unit tests for bin/fm-hc-machine-lib.sh:
# the brief path map, the project allow-list, the host exec wrapper, code sync,
# and the proxy task-record fields. No real machine or network is involved.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-hc-machine-lib-tests)
FM_TEST_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

MAC_ROOT=/Users/tester/firstmate
HOST_ROOT=/home/agent/firstmate

# The stub logs every call (args split by \x1f, with the session pin) and
# saves stdin of `file write` to <dir>/written. `exec` replays <dir>/exec.out
# and <dir>/exec.exit.
make_fakebin() {  # <dir>
  local fb="$1/fakebin"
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
  server) printf '{"live":0}\n' ;;
  connect) IFS= read -r _r || true; printf '{"jsonrpc":"2.0","id":1,"result":{"generation":1}}\n' ;;
  machine) cat "$D/machine.json" 2>/dev/null || printf '{"machines":[]}\n' ;;
  exec)
    for a in "$@"; do [ "$a" = -i ] && cat > "$D/exec.stdin"; done
    cat "$D/exec.out" 2>/dev/null
    exit "$(cat "$D/exec.exit" 2>/dev/null || echo 0)"
    ;;
  file)
    if [ "${2:-}" = write ]; then
      [ ! -f "$D/write.exit" ] || { cat >/dev/null; exit "$(cat "$D/write.exit")"; }
      cat > "$D/written"
    fi
    printf '{}\n'
    ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$fb/hc"
}

setup_case() {  # <name> -> D FB HOMEDIR
  D="$TMP_ROOT/$1"
  mkdir -p "$D" "$D/home/config"
  make_fakebin "$D"
  FB="$D/fakebin"
  HOMEDIR="$D/home"
}

lib_shell() {  # <script>
  FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN=$FB/hc FM_HOME=$HOMEDIR \
    FM_ROOT_OVERRIDE=$HOMEDIR HC_SESSION=fmtest HC_TERMINAL_ID='' bash -c '
      . "'"$FM_TEST_ROOT"'/bin/fm-hc-machine-lib.sh"
      '"$1"
}

expect_code() {  # <want> <got> <msg>
  [ "$1" = "$2" ] || fail "$3 (expected exit $1, got $2)"
}

test_path_map_rewrites_the_root_prefix() {
  local out
  setup_case pmap
  printf 'Status: %s/state/t1.status\nInbox `%s/state/t1.inbox`.\nRoot (%s)\n' \
    "$MAC_ROOT" "$MAC_ROOT" "$MAC_ROOT" > "$D/brief.md"
  out=$(lib_shell "fm_hcm_map_brief '$D/brief.md' '$MAC_ROOT' '$HOST_ROOT'") || fail "a clean brief maps"
  assert_contains "$out" "Status: $HOST_ROOT/state/t1.status" "the status path is mapped"
  assert_contains "$out" "\`$HOST_ROOT/state/t1.inbox\`" "a quoted path is mapped"
  assert_contains "$out" "Root ($HOST_ROOT)" "a bare root before a delimiter is mapped"
  assert_not_contains "$out" "$MAC_ROOT" "no Mac root remains"
  pass "the path map rewrites every Firstmate root prefix"
}

test_path_map_refuses_a_leftover_root() {
  local rc out
  setup_case pleft
  printf 'ok %s/state/a\nodd %s-7bab20/state/b\n' "$MAC_ROOT" "$MAC_ROOT" > "$D/brief.md"
  rc=0; out=$(lib_shell "fm_hcm_map_brief '$D/brief.md' '$MAC_ROOT' '$HOST_ROOT'" 2>&1) || rc=$?
  expect_code 1 "$rc" "a root that survives the map is refused"
  assert_contains "$out" "leftover" "the message names the leftover root"
  assert_not_contains "$out" "$HOST_ROOT/state/a" "no partial output is printed on refusal"
  rc=0; out=$(lib_shell "fm_hcm_map_brief '$D/brief.md' '' '$HOST_ROOT'" 2>&1) || rc=$?
  expect_code 1 "$rc" "an empty Mac root is refused"
  rc=0; out=$(lib_shell "fm_hcm_map_brief '$D/brief.md' 'relative' '$HOST_ROOT'" 2>&1) || rc=$?
  expect_code 1 "$rc" "a relative Mac root is refused"
  rc=0; out=$(lib_shell "fm_hcm_map_brief '$D/brief.md' '$MAC_ROOT' 'relative'" 2>&1) || rc=$?
  expect_code 1 "$rc" "a relative host root is refused"
  pass "the path map refuses a leftover root and bad roots"
}

test_path_map_warns_on_other_mac_paths() {
  local out err
  setup_case pwarn
  printf 'Read %s/state/a and /Users/tester/notes/x.md and /Volumes/Data/y.\nSame /Users/tester/notes/x.md again.\n' \
    "$MAC_ROOT" > "$D/brief.md"
  out=$(lib_shell "fm_hcm_map_brief '$D/brief.md' '$MAC_ROOT' '$HOST_ROOT'" 2>"$D/err") || fail "other Mac paths do not refuse"
  err=$(cat "$D/err")
  assert_contains "$err" "warning" "a warning is printed"
  assert_contains "$err" "/Users/tester/notes/x.md" "the warning names the user path"
  assert_contains "$err" "/Volumes/Data/y" "the warning names the volume path"
  [ "$(printf '%s\n' "$err" | grep -c 'notes/x.md')" = 1 ] || fail "a repeated path warns once"
  assert_not_contains "$err" "$MAC_ROOT" "the mapped root is not warned about"
  assert_contains "$out" "/Users/tester/notes/x.md" "the other path is left as written"
  assert_contains "$out" "$HOST_ROOT/state/a" "the root is still mapped"
  pass "the path map warns on other Mac paths and keeps them"
}

test_allow_list_refuses_other_projects() {
  local rc out
  setup_case allow
  lib_shell "fm_hcm_project_allowed agent-host bqproxyserv" || fail "bqproxyserv is allowed by default"
  lib_shell "fm_hcm_project_allowed agent-host cloudprovisionservice" || fail "cloudprovisionservice is allowed by default"
  rc=0; out=$(lib_shell "fm_hcm_project_allowed agent-host Bifrost" 2>&1) || rc=$?
  expect_code 1 "$rc" "an unlisted project is refused"
  assert_contains "$out" "Bifrost" "the message names the project"
  assert_contains "$out" "agent-host" "the message names the machine"
  rc=0; lib_shell "fm_hcm_project_allowed other-host bqproxyserv" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an unknown machine is refused even for a listed project"
  rc=0; lib_shell "fm_hcm_project_allowed agent-host '../bqproxyserv'" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a project name with a path is refused"
  rc=0; lib_shell "fm_hcm_project_allowed agent-host ''" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an empty project is refused"
  rc=0; lib_shell "fm_hcm_project_allowed agent-host 'bqproxyserv extra'" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a project with a space is not matched as a list"
  # A config file replaces the defaults entirely.
  printf '# first machine\nmachine=agent-host projects=alpha,beta host_home=/srv/fm\n' > "$HOMEDIR/config/hc-machines"
  lib_shell "fm_hcm_project_allowed agent-host alpha" || fail "a configured project is allowed"
  rc=0; lib_shell "fm_hcm_project_allowed agent-host bqproxyserv" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "the file replaces the built-in entries"
  assert_equals /srv/fm "$(lib_shell "fm_hcm_host_home agent-host")" "the configured host home is read"
  printf 'machine=agent-host projects=*\n' > "$HOMEDIR/config/hc-machines"
  : > "$D/home/alpha"
  rc=0; ( cd "$D/home" && lib_shell "fm_hcm_project_allowed agent-host alpha" ) >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a wildcard in the file is never expanded against the caller's folder"
  : > "$HOMEDIR/config/hc-machines"
  rc=0; lib_shell "fm_hcm_project_allowed agent-host alpha" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an empty file allows nothing"
  pass "the allow-list refuses everything it does not list"
}

test_exec_wrapper_builds_one_hc_exec_call() {
  local line
  setup_case exec
  printf 'out-line\n' > "$D/exec.out"
  assert_equals out-line "$(lib_shell "fm_hcm_exec fmtest agent-host 120 --cwd /home/agent/firstmate --env FM_HOME=/home/agent/firstmate -- bin/fm-worker-host.sh doctor")" \
    "the host output comes back"
  line=$(tail -1 "$D/log")
  assert_contains "$line" "HC_SESSION=fmtest" "the session pin is set"
  assert_contains "$line" $'\x1fexec\x1f--on\x1fagent-host\x1f--timeout\x1f120' "exec --on <machine> --timeout"
  assert_contains "$line" $'\x1f--cwd\x1f/home/agent/firstmate' "cwd is passed"
  assert_contains "$line" $'\x1f--env\x1fFM_HOME=/home/agent/firstmate' "env is passed"
  assert_contains "$line" $'\x1fbin/fm-worker-host.sh\x1fdoctor' "the argv follows the options"
  printf '7\n' > "$D/exec.exit"
  rc=0; lib_shell "fm_hcm_exec fmtest agent-host 60 -- false" >/dev/null || rc=$?
  expect_code 7 "$rc" "the host exit code is returned"
  pass "the exec wrapper builds one hc exec call and returns its exit code"
}

test_exec_wrapper_refuses_bad_input() {
  local rc
  setup_case execbad
  for args in "fmtest bad/name 60 -- x" "fmtest agent-host 0 -- x" "fmtest agent-host 601 -- x" \
      "fmtest agent-host abc -- x" "fmtest agent-host 60" "fmtest agent-host 60 --" \
      "-bad agent-host 60 -- x" "fmtest agent-host 60 --env NOEQUALS -- x"; do
    rc=0; lib_shell "fm_hcm_exec $args" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "refused: $args"
  done
  [ ! -s "$D/log" ] || ! grep -q $'\x1fexec\x1f' "$D/log" || fail "a refused call never reaches hc"
  pass "the exec wrapper refuses bad machine, timeout, env and empty argv"
}

test_file_write_sends_stdin_and_refuses_relative_paths() {
  local rc
  setup_case fwrite
  printf 'payload\n' | lib_shell "fm_hcm_file_write fmtest agent-host /home/agent/firstmate/data/t1/brief.md" \
    || fail "a write succeeds"
  assert_equals payload "$(cat "$D/written")" "stdin reaches hc file write"
  assert_contains "$(tail -1 "$D/log")" $'\x1ffile\x1fwrite\x1f--on\x1fagent-host\x1f/home/agent/firstmate/data/t1/brief.md' \
    "the write names the machine and the path"
  rc=0; printf x | lib_shell "fm_hcm_file_write fmtest agent-host relative/path" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a relative host path is refused"
  printf '3\n' > "$D/write.exit"
  rc=0; printf x | lib_shell "fm_hcm_file_write fmtest agent-host /h/x" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "a failed write returns hc's code"
  pass "the file write wrapper sends stdin and refuses relative paths"
}

make_code_repo() {  # <dir>
  local r=$1
  mkdir -p "$r"
  git -C "$r" init -q -b main
  git -C "$r" config user.email t@example.invalid
  git -C "$r" config user.name tester
  printf 'one\n' > "$r/a"
  git -C "$r" add a
  git -C "$r" commit -q -m one
  git -C "$r" update-ref refs/remotes/origin/main HEAD
  printf 'two\n' > "$r/a"
  git -C "$r" commit -q -am two
}

test_code_sync_ships_a_bundle_and_calls_sync_code() {
  local repo sha line
  setup_case sync
  repo="$D/code"
  make_code_repo "$repo"
  sha=$(git -C "$repo" rev-parse HEAD)
  printf 'head=%s\n' "$sha" > "$D/exec.out"
  assert_equals "$sha" "$(lib_shell "fm_hcm_sync_code fmtest agent-host '$HOST_ROOT' '$repo'")" "the synced head is returned"
  git -C "$repo" bundle verify "$D/written" >/dev/null 2>&1 || fail "the file written to the host is a valid bundle"
  line=$(grep -F $'\x1fexec\x1f' "$D/log" | tail -1)
  assert_contains "$line" $'\x1f--env\x1fFM_HOME='"$HOST_ROOT" "the host home is selected"
  assert_contains "$line" "$HOST_ROOT/bin/fm-worker-host.sh"$'\x1fsync-code\x1f'"$sha"$'\x1f' "sync-code gets the commit"
  assert_contains "$(grep -F $'\x1ffile\x1fwrite\x1f' "$D/log" | tail -1)" "$HOST_ROOT/state/code-sync/$sha.bundle" \
    "the bundle lands under the host state folder"
  pass "code sync ships a bundle and asks the host to check out the commit"
}

test_code_sync_refuses_a_mismatched_head_dirty_tree_and_oversize_bundle() {
  local repo sha rc out
  setup_case syncbad
  repo="$D/code"
  make_code_repo "$repo"
  sha=$(git -C "$repo" rev-parse HEAD)
  printf 'head=%s\n' "0000000000000000000000000000000000000000" > "$D/exec.out"
  rc=0; out=$(lib_shell "fm_hcm_sync_code fmtest agent-host '$HOST_ROOT' '$repo'" 2>&1) || rc=$?
  expect_code 1 "$rc" "a host head that differs from the Mac commit is refused"
  assert_contains "$out" "$sha" "the message names the wanted commit"
  printf 'head=%s\n' "$sha" > "$D/exec.out"
  printf 'dirty\n' >> "$repo/a"
  rc=0; out=$(lib_shell "fm_hcm_sync_code fmtest agent-host '$HOST_ROOT' '$repo'" 2>&1) || rc=$?
  expect_code 1 "$rc" "a dirty code tree is refused"
  assert_contains "$out" "uncommitted" "the message names the dirty tree"
  git -C "$repo" checkout -q -- a
  rc=0; out=$(FM_HCM_BUNDLE_MAX_BYTES=10 lib_shell "fm_hcm_sync_code fmtest agent-host '$HOST_ROOT' '$repo'" 2>&1) || rc=$?
  expect_code 1 "$rc" "a bundle over the write cap is refused"
  assert_contains "$out" "too large" "the message names the size"
  rc=0; lib_shell "fm_hcm_sync_code fmtest agent-host '$HOST_ROOT' '$D/missing'" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a missing code root is refused"
  pass "code sync refuses a mismatched head, a dirty tree and an oversize bundle"
}

test_record_fields_round_trip_through_a_task_record() {
  local meta
  setup_case rec
  meta="$D/t1.meta"
  printf 'kind=ship\nproject=bqproxyserv\n' > "$meta"
  lib_shell "fm_hcm_record_fields fmtest agent-host t7 '$HOST_ROOT' hometag1 /home/agent/.treehouse/wt/3/bqproxyserv" >> "$meta" \
    || fail "fields build"
  assert_equals hc "$(lib_lookup "$meta" backend)" "backend"
  assert_equals fmtest "$(lib_lookup "$meta" hc_session)" "hc_session"
  assert_equals agent-host/t7 "$(lib_lookup "$meta" hc_terminal)" "hc_terminal"
  assert_equals fmtest:agent-host/t7 "$(lib_lookup "$meta" window)" "window"
  assert_equals agent-host "$(lib_lookup "$meta" hc_machine)" "hc_machine"
  assert_equals "$HOST_ROOT" "$(lib_lookup "$meta" host_home)" "host_home"
  assert_equals hometag1 "$(lib_lookup "$meta" host_hometag)" "host_hometag"
  assert_equals agent-host:/home/agent/.treehouse/wt/3/bqproxyserv "$(lib_lookup "$meta" worktree)" "worktree is machine-prefixed"
  assert_equals ship "$(lib_lookup "$meta" kind)" "unrelated fields are untouched"
  lib_shell "fm_hcm_record_is_machine '$meta'" || fail "the record is recognised as a machine record"
  assert_equals "agent-host|t7|$HOST_ROOT|hometag1|/home/agent/.treehouse/wt/3/bqproxyserv" \
    "$(lib_shell "fm_hcm_record_read '$meta'")" "the read-back matches what was written"
  assert_equals /home/agent/.treehouse/wt/3/bqproxyserv "$(lib_shell "fm_hcm_record_host_worktree '$meta'")" \
    "the prefix is stripped for host calls"
  printf 'kind=ship\nbackend=hc\nhc_session=fmtest\nhc_terminal=t7\nwindow=fmtest:t7\nworktree=/Users/x/wt\n' > "$D/local.meta"
  rc=0; lib_shell "fm_hcm_record_is_machine '$D/local.meta'" || rc=$?
  expect_code 1 "$rc" "a local hc record is not a machine record"
  rc=0; lib_shell "fm_hcm_record_read '$D/local.meta'" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "reading a local record as a machine record is refused"
  pass "proxy record fields round-trip under the design's names"
}

lib_lookup() {  # <meta> <key>
  lib_shell ". '$FM_TEST_ROOT/bin/fm-backend.sh'; fm_meta_get '$1' '$2'"
}

test_record_fields_refuse_unsafe_values() {
  local rc args
  setup_case recbad
  for args in "fmtest bad/name t7 $HOST_ROOT tag /w" "fmtest agent-host 7 $HOST_ROOT tag /w" \
      "fmtest agent-host agent-host/t7 $HOST_ROOT tag /w" "fmtest agent-host t7 relative tag /w" \
      "fmtest agent-host t7 $HOST_ROOT bad/tag /w" "fmtest agent-host t7 $HOST_ROOT tag relative" \
      "fmtest agent-host t7 $HOST_ROOT tag ''"; do
    rc=0; lib_shell "fm_hcm_record_fields $args" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "refused: $args"
  done
  rc=0; lib_shell "fm_hcm_record_fields fmtest agent-host t7 $HOST_ROOT tag \$'/w\nbackend=tmux'" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a newline in a value cannot inject a record field"
  pass "record fields refuse unsafe values"
}

test_parse_host_record_reads_terminal_and_worktree() {
  local rc
  setup_case hostrec
  printf 'kind=ship\nwindow=fm-worker:t12\nhc_terminal=t12\nworktree=/home/agent/wt/p\nnoise\n' > "$D/host.meta"
  assert_equals "t12|/home/agent/wt/p" "$(lib_shell "fm_hcm_parse_host_record < '$D/host.meta'")" "terminal and worktree are read"
  printf 'hc_terminal=agent-host/t12\nworktree=/w\n' > "$D/bad1.meta"
  rc=0; lib_shell "fm_hcm_parse_host_record < '$D/bad1.meta'" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a machine-qualified host terminal is refused"
  printf 'hc_terminal=t12\n' > "$D/bad2.meta"
  rc=0; lib_shell "fm_hcm_parse_host_record < '$D/bad2.meta'" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a missing worktree is refused"
  printf 'hc_terminal=t12\nworktree=relative\n' > "$D/bad3.meta"
  rc=0; lib_shell "fm_hcm_parse_host_record < '$D/bad3.meta'" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a relative worktree is refused"
  pass "the host record parser reads the terminal and worktree and refuses bad shapes"
}

test_host_session_defaults_and_reads_the_entry() {
  setup_case hsess
  assert_equals "fm-worker" "$(lib_shell "fm_hcm_host_session agent-host")" "the built-in entry uses fm-worker"
  printf 'machine=agent-host projects=a host_session=fm-hclab-x\n' > "$HOMEDIR/config/hc-machines"
  assert_equals "fm-hclab-x" "$(lib_shell "fm_hcm_host_session agent-host")" "host_session= overrides the default"
  printf 'machine=agent-host projects=a host_session=bad/name\n' > "$HOMEDIR/config/hc-machines"
  local rc=0
  lib_shell "fm_hcm_host_session agent-host" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "an unsafe host session is refused"
  rc=0
  lib_shell "fm_hcm_host_session other" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "an unlisted machine is refused"
  pass "the host session defaults to fm-worker and reads host_session="
}

test_project_origin_accepts_remote_urls_only() {
  local repo rc url
  setup_case origin
  repo="$D/proj"
  git init -q "$repo"
  for url in https://github.com/OnePayPal/bqproxyserv.git git@github.com:OnePayPal/bqproxyserv.git ssh://git@github.com/OnePayPal/x.git; do
    git -C "$repo" config remote.origin.url "$url"
    assert_equals "$url" "$(lib_shell "fm_hcm_project_origin '$repo'")" "a remote URL passes: $url"
  done
  for url in "$D/local/path" ../relative file:///tmp/x https://user:pw@github.com/o/r.git https://ghp_token@github.com/o/r.git; do
    git -C "$repo" config remote.origin.url "$url"
    rc=0; lib_shell "fm_hcm_project_origin '$repo'" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "refused: $url"
  done
  git -C "$repo" config --unset remote.origin.url
  rc=0; lib_shell "fm_hcm_project_origin '$repo'" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a project with no origin is refused"
  pass "the project origin must be a remote URL without credentials"
}

test_host_spawn_and_teardown_build_one_exec_each() {
  local line
  setup_case hostcalls
  lib_shell "fm_hcm_host_spawn fmtest agent-host '$HOST_ROOT' fm-worker fm-tag t1 '$HOST_ROOT/projects/p' --scout --harness claude" >/dev/null
  line=$(tail -1 "$D/log")
  assert_contains "$line" $'\x1f--timeout\x1f600' "the spawn uses the 600 second cap"
  assert_contains "$line" $'\x1f--env\x1fFM_HOME='"$HOST_ROOT" "the host home is pinned"
  assert_contains "$line" $'\x1f--env\x1fHC_SESSION=fm-worker' "the host session is pinned"
  assert_contains "$line" $'\x1f--env\x1fFM_HC_SPACE=fm-tag' "the space is pinned"
  assert_contains "$line" "$HOST_ROOT/bin/fm-spawn.sh"$'\x1ft1\x1f'"$HOST_ROOT/projects/p"$'\x1f--scout' "the spawn gets its arguments"
  lib_shell "fm_hcm_host_teardown fmtest agent-host '$HOST_ROOT' fm-worker t1 --force" >/dev/null
  line=$(tail -1 "$D/log")
  assert_contains "$line" "$HOST_ROOT/bin/fm-teardown.sh"$'\x1ft1\x1f--force' "teardown passes the task and flag"
  local rc=0
  lib_shell "fm_hcm_host_spawn fmtest agent-host '$HOST_ROOT' 'bad session' fm-tag t1" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "an unsafe host session is refused"
  pass "host spawn and teardown each build one pinned exec call"
}

test_attestation_parse_and_meta_set() {
  local out rc
  setup_case attest
  printf 'kind=scout\ndecisions_reviewed=1\ndecision_keys=\n' > "$D/host.meta"
  out=$(lib_shell "fm_hcm_attestation_parse < '$D/host.meta'") || fail "an attested record parses"
  assert_equals "" "$out" "an empty inventory prints an empty line"
  printf 'decisions_reviewed=1\ndecision_keys=a,b\n' > "$D/host2.meta"
  out=$(lib_shell "fm_hcm_attestation_parse < '$D/host2.meta'") || fail "a held inventory parses"
  assert_equals "a,b" "$out" "the inventory is printed"
  rc=0; lib_shell "printf 'kind=scout\n' | fm_hcm_attestation_parse" >/dev/null || rc=$?
  expect_code 1 "$rc" "an unattested record is reported"
  printf 'a=1\nhost_teardown=no\nb=2\n' > "$D/m.meta"
  lib_shell "fm_hcm_meta_set '$D/m.meta' host_teardown yes; fm_hcm_meta_set '$D/m.meta' c 3" || fail "meta_set writes"
  assert_equals "a=1,host_teardown=yes,b=2,c=3" "$(paste -sd, "$D/m.meta")" "a key is replaced in place and a new key appended"
  rc=0; lib_shell "fm_hcm_meta_set '$D/m.meta' 'bad key' x" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a bad key is refused"
  pass "attestation parsing and record updates behave"
}

test_file_read_refuses_bad_paths() {
  local rc
  setup_case fread
  rc=0; lib_shell "fm_hcm_file_read fmtest m1 relative" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a relative path is refused"
  pass "file read refuses a relative path"
}

fm_test_run \
  test_path_map_rewrites_the_root_prefix \
  test_path_map_refuses_a_leftover_root \
  test_path_map_warns_on_other_mac_paths \
  test_allow_list_refuses_other_projects \
  test_exec_wrapper_builds_one_hc_exec_call \
  test_exec_wrapper_refuses_bad_input \
  test_file_write_sends_stdin_and_refuses_relative_paths \
  test_code_sync_ships_a_bundle_and_calls_sync_code \
  test_code_sync_refuses_a_mismatched_head_dirty_tree_and_oversize_bundle \
  test_record_fields_round_trip_through_a_task_record \
  test_record_fields_refuse_unsafe_values \
  test_parse_host_record_reads_terminal_and_worktree \
  test_host_session_defaults_and_reads_the_entry \
  test_project_origin_accepts_remote_urls_only \
  test_host_spawn_and_teardown_build_one_exec_each \
  test_attestation_parse_and_meta_set \
  test_file_read_refuses_bad_paths
