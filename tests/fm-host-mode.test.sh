#!/usr/bin/env bash
# Host mode in fm-spawn.sh and fm-teardown.sh: with the .fm-worker-host marker
# (bin/fm-worker-host.sh) a home skips the backlog transition gate and dispatch
# resolution and refuses secondmates; a home without the marker is unchanged.
# Fakes only: fake tmux/treehouse, a stub hc, and no tasks-axi on PATH.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-host-mode)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

HC_DIR="$TMP_ROOT/hc"

make_hc_stub() {
  mkdir -p "$HC_DIR/bin"
  cat > "$HC_DIR/bin/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
printf 'HC_SESSION=%s' "${HC_SESSION:-}" >> "$D/log"
for a in "$@"; do printf '\x1f%s' "$a" >> "$D/log"; done
printf '\n' >> "$D/log"
cmd=${1:-}
last=""
for a in "$@"; do last=$a; done
case "$cmd" in
  --version) printf 'hc 0.1.18\n' ;;
  server) printf '{"live":0}\n' ;;
  connect)
    IFS= read -r _req || true
    printf '{"jsonrpc":"2.0","id":1,"result":{"generation":1}}\n'
    ;;
  schema)
    jq -n '
      ["hello","server.status","terminal.run","terminal.list","terminal.get","terminal.kill","terminal.rm","terminal.send","terminal.keys","terminal.interrupt","events.subscribe"]
      | map({name: ., errors: (if . == "terminal.send"
          then (["not_found","blocked","finished","unavailable","status_mismatch"] | map({code: -32000, data: {kind: .}}))
          else [] end)})
      | {openrpc: "1.3.2", methods: .}'
    ;;
  ls)
    printf '{"terminals":['
    sep=
    for f in "$D"/t*.json; do
      [ -f "$f" ] || continue
      printf '%s{"address":"%s"}' "$sep" "$(basename "$f" .json)"
      sep=,
    done
    printf ']}\n'
    ;;
  run)
    cwd=
    task=
    home=
    prev=
    for a in "$@"; do
      case "$prev" in
        --cwd) cwd=$a ;;
        --label)
          case "$a" in
            firstmate.task=*) task=${a#firstmate.task=} ;;
            firstmate.home=*) home=${a#firstmate.home=} ;;
          esac
          ;;
      esac
      prev=$a
    done
    jq -n --arg c "$cwd" --arg t "$task" --arg h "$home" '
      {address: "t9s", state: "live", cwd: $c,
       labels: {"firstmate.task": $t, "firstmate.home": $h},
       foreground: {name: "zsh", argv: ["zsh"], cwd: $c, pid: 1}}' > "$D/t9s.json"
    printf '{"address":"t9s"}\n'
    ;;
  get)
    [ -f "$D/$last.json" ] || { printf '{"error":{"kind":"not_found"}}\n' >&2; exit 3; }
    cat "$D/$last.json"
    ;;
  send)
    payload=$last
    case "$payload" in
      ". '"*"'") staged=${payload#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || payload=$(cat "$staged") ;;
    esac
    case "$payload" in
      *treehouse*)
        jq --arg w "${FAKE_HC_WT:-}" '.cwd = $w | .foreground.cwd = $w' \
          "$D/t9s.json" > "$D/t9s.tmp" && mv "$D/t9s.tmp" "$D/t9s.json"
        ;;
    esac
    case "$payload" in
      *'encode launch-brief'* | *'Firstmate operational input waiting: read'* | *"launch-brief"*)
        jq '.foreground = {name: "claude", argv: ["claude"], cwd: .cwd, pid: 1}' \
          "$D/t9s.json" > "$D/t9s.tmp" && mv "$D/t9s.tmp" "$D/t9s.json"
        ;;
    esac
    printf '{"started":true,"wait":{"status":"working"}}\n'
    ;;
  read) printf 'screen\n' ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$HC_DIR/bin/hc"
}

# world <name> <host|normal>: a home with an active dispatch policy and a
# markdown backlog that has no row for the task, so a normal spawn must refuse.
world() {
  local name=$1 mode=$2 dir
  dir="$TMP_ROOT/$name"
  W_DIR=$dir
  W_HOME="$dir/home"
  W_PROJ="$dir/project"
  W_WT="$dir/wt"
  W_FAKEBIN=$(fm_test_make_spawn_fakebin "$dir/fake")
  fm_test_spawn_home "$W_HOME" claude
  fm_git_worktree "$W_PROJ" "$W_WT" "wt-$name"
  fm_test_spawn_brief "$W_HOME" hm1
  printf '{"default":{"harness":"claude"}}\n' > "$W_HOME/config/crew-dispatch.json"
  printf '# Backlog\n' > "$W_HOME/data/backlog.md"
  if [ "$mode" = host ]; then
    printf 'machine=agent-host\nparent_tag=abc\n' > "$W_HOME/.fm-worker-host"
  fi
}

spawn_scout() {
  FM_FAKE_LAUNCH_LOG="$W_DIR/launch.log" FM_FAKE_PANE_LOG="$W_DIR/pane.log" \
    fm_test_run_spawn "$W_HOME" "$W_WT" "$W_FAKEBIN" hm1 "$W_PROJ" --scout --harness claude "$@"
}

test_host_spawn_runs_without_tasks_axi_or_dispatch() {
  local out rc=0
  world host-spawn host
  command -v tasks-axi >/dev/null 2>&1 && ln -s /usr/bin/false "$W_FAKEBIN/tasks-axi"
  printf '#!/bin/sh\necho called >> "%s/quota-axi.log"\nexit 1\n' "$W_DIR" > "$W_FAKEBIN/quota-axi"
  chmod +x "$W_FAKEBIN/quota-axi"
  out=$(spawn_scout) || rc=$?
  expect_code 0 "$rc" "a host-mode spawn must succeed with no backlog row and no dispatch record"$'\n'"$out"
  assert_absent "$W_DIR/quota-axi.log" "a host-mode spawn must not call quota-axi"
  [ -z "$(find "$W_HOME/state" -maxdepth 1 -iname '*session*lock*' 2>/dev/null)" ] \
    || fail "a host-mode spawn must not take the session lock"
  assert_contains "$out" "spawned hm1" "host spawn must report the spawn"
  assert_grep 'kind=scout' "$W_HOME/state/hm1.meta" "host spawn must record the task"
  assert_no_grep 'GH_TOKEN' "$W_DIR/launch.log" "a spawn without a token file must not touch GH_TOKEN"
  pass "host mode: spawn skips the backlog gate and dispatch resolution"
}

test_normal_spawn_is_unchanged() {
  local out rc=0
  world normal-spawn normal
  out=$(spawn_scout) || rc=$?
  [ "$rc" -ne 0 ] || fail "a home without the marker must still refuse"$'\n'"$out"
  assert_contains "$out" "no recorded dispatch resolution" "a normal home keeps the dispatch gate"
  assert_absent "$W_HOME/state/hm1.meta" "a refused normal spawn must publish no record"

  rm -f "$W_HOME/config/crew-dispatch.json"
  rc=0
  out=$(spawn_scout) || rc=$?
  [ "$rc" -ne 0 ] || fail "a normal home with a backlog and no row must still refuse"$'\n'"$out"
  assert_contains "$out" "backlog" "a normal home keeps the backlog gate"
  pass "host mode: a home without the marker behaves as before"
}

test_host_spawn_refuses_secondmate() {
  local out rc=0
  world host-sm host
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$W_HOME" FM_SPAWN_NO_GUARD=1 PATH="$W_FAKEBIN:$PATH" \
    "$ROOT/bin/fm-spawn.sh" sm1 "$W_HOME" --secondmate 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "host mode must refuse a secondmate spawn"$'\n'"$out"
  assert_contains "$out" "worker host" "the refusal must name host mode"
  assert_absent "$W_HOME/state/sm1.meta" "a refused secondmate spawn must publish no record"
  pass "host mode: a secondmate spawn is refused"
}

test_host_teardown_skips_backlog_and_refuses_secondmate() {
  local out rc=0
  world host-td host
  out=$(spawn_scout) || fail "host spawn for teardown failed: $out"
  printf '# report\n' > "$W_HOME/data/hm1/report.md"
  FM_ROOT_OVERRIDE='' FM_HOME="$W_HOME" "$ROOT/bin/fm-captain-hold.sh" complete hm1 --none >/dev/null 2>&1 \
    || fail "captain-hold completion for the scout failed"
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$W_HOME" PATH="$W_FAKEBIN:$PATH" \
    "$ROOT/bin/fm-teardown.sh" hm1 2>&1) || rc=$?
  expect_code 0 "$rc" "host teardown must finish without a backlog row"$'\n'"$out"
  assert_not_contains "$out" "Backlog:" "host teardown must not touch or mention the backlog"
  assert_absent "$W_HOME/state/hm1.meta" "host teardown must remove the task record"

  printf 'kind=secondmate\nbackend=tmux\n' > "$W_HOME/state/sm9.meta"
  rc=0
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$W_HOME" PATH="$W_FAKEBIN:$PATH" \
    "$ROOT/bin/fm-teardown.sh" sm9 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "host mode must refuse a secondmate teardown"$'\n'"$out"
  assert_contains "$out" "worker host" "the refusal must name host mode"
  pass "host mode: teardown skips the backlog and refuses secondmates"
}

test_host_spawn_accepts_parent_hc_space() {
  local out rc=0 runs
  world host-space host
  make_hc_stub
  : > "$HC_DIR/log"
  out=$(FAKE_HC_DIR="$HC_DIR" FAKE_HC_WT="$W_WT" FM_HC_BIN="$HC_DIR/bin/hc" HC_SESSION=fm-worker FM_HC_SPACE=fm-parenttag \
    PATH="$HC_DIR/bin:$PATH" spawn_scout --backend hc) || rc=$?
  expect_code 0 "$rc" "a host-mode spawn on hc must succeed"$'\n'"$out"
  runs=$(grep $'\x1frun\x1f' "$HC_DIR/log")
  assert_contains "$runs" "herdr.space=fm-parenttag" "the terminal must carry the parent's space"
  pass "host mode: spawn on hc carries the parent's FM_HC_SPACE"
}

FAKE_TOKEN=ghp_FAKEdistinctive0123456789abcdef

make_token_file() {  # <root> <id>
  mkdir -p "$1/fm-$2"
  chmod 700 "$1/fm-$2"
  (umask 077 && printf '%s\n' "$FAKE_TOKEN" > "$1/fm-$2/gh-token")
}

test_host_spawn_reads_the_token_file_at_launch_only() {
  local out rc=0 helper
  world host-token host
  make_token_file "$W_DIR/shm" hm1
  out=$(FM_WORKER_GH_TOKEN_FILE="$W_DIR/shm/fm-hm1/gh-token" spawn_scout) || rc=$?
  expect_code 0 "$rc" "a host spawn with a token file must succeed"$'\n'"$out"
  assert_grep "GH_TOKEN=\$(command cat '$W_DIR/shm/fm-hm1/gh-token')" "$W_DIR/launch.log" "the launch reads the token file into GH_TOKEN"
  assert_no_grep "$FAKE_TOKEN" "$W_DIR/launch.log" "the launch never carries the token text"
  assert_equals "" "$(grep -rl -- "$FAKE_TOKEN" "$W_HOME" "$W_DIR/pane.log" 2>/dev/null || true)" "no host record holds the token"
  helper=$(git -C "$W_WT" config --worktree --get credential.https://github.com.helper)
  assert_equals '!gh auth git-credential' "$helper" "git in the worker copy uses gh as its credential helper"
  [ -z "$(git -C "$W_PROJ" config --local --get credential.https://github.com.helper 2>/dev/null || true)" ] \
    || fail "the helper must be a per-worktree setting, not a repository-wide one"
  [ -z "$(HOME="$W_DIR/user-home" git config --global --get credential.https://github.com.helper 2>/dev/null || true)" ] \
    || fail "the global git config must stay untouched"
  pass "host mode: the launch reads GH_TOKEN from the memory file and gh serves git for that worktree only"
}

test_host_spawn_refuses_a_bad_token_file() {
  local out rc=0
  world host-token-bad host
  out=$(FM_WORKER_GH_TOKEN_FILE="$W_DIR/elsewhere/gh-token" spawn_scout) || rc=$?
  [ "$rc" -ne 0 ] || fail "a token path outside fm-<id>/gh-token must be refused"$'\n'"$out"
  assert_contains "$out" "refusing token file" "the refusal names the path rule"
  rc=0
  world host-token-gone host
  out=$(FM_WORKER_GH_TOKEN_FILE="$W_DIR/shm/fm-hm1/gh-token" spawn_scout) || rc=$?
  [ "$rc" -ne 0 ] || fail "a missing token file must be refused"$'\n'"$out"
  assert_contains "$out" "missing or empty" "the missing file is named"
  pass "host mode: a token file with the wrong path, or no content, is refused"
}

test_host_teardown_removes_the_token_directory() {
  local out rc=0
  world host-token-td host
  make_token_file "$W_DIR/shm" hm1
  out=$(FM_WORKER_GH_TOKEN_FILE="$W_DIR/shm/fm-hm1/gh-token" spawn_scout) || fail "host spawn failed: $out"
  printf '# report\n' > "$W_HOME/data/hm1/report.md"
  FM_ROOT_OVERRIDE='' FM_HOME="$W_HOME" "$ROOT/bin/fm-captain-hold.sh" complete hm1 --none >/dev/null 2>&1 \
    || fail "captain-hold completion for the scout failed"
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$W_HOME" FM_WORKER_HOST_TOKEN_ROOT="$W_DIR/shm" PATH="$W_FAKEBIN:$PATH" \
    "$ROOT/bin/fm-teardown.sh" hm1 2>&1) || rc=$?
  expect_code 0 "$rc" "host teardown must finish"$'\n'"$out"
  assert_absent "$W_DIR/shm/fm-hm1" "teardown removes the token directory"
  assert_not_contains "$out" "warning: could not clear the GitHub token" "a clean removal is silent"
  pass "host mode: teardown deletes the task's token directory"
}

fm_test_run \
  test_host_spawn_runs_without_tasks_axi_or_dispatch \
  test_normal_spawn_is_unchanged \
  test_host_spawn_refuses_secondmate \
  test_host_teardown_skips_backlog_and_refuses_secondmate \
  test_host_spawn_accepts_parent_hc_space \
  test_host_spawn_reads_the_token_file_at_launch_only \
  test_host_spawn_refuses_a_bad_token_file \
  test_host_teardown_removes_the_token_directory
