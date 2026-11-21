#!/usr/bin/env bash
# tests/fm-secondmate-hc-spawn.test.sh - fm-spawn.sh --secondmate on backend=hc,
# against a stateful fake hc CLI (FM_HC_BIN) and one seeded secondmate home.
# The suite pins that an hc home launches a secondmate in a labeled terminal,
# records the endpoint in meta, and refuses a second spawn while that terminal
# lives.
set -u

# shellcheck source=tests/secondmate-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/secondmate-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-secondmate-hc-spawn)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

HOME_DIR="$TMP_ROOT/main-home"
SUB="$TMP_ROOT/sm-home"
FAKE="$TMP_ROOT/fake"
FAKEBIN=
HC_DIR="$TMP_ROOT/hc"

# The stub logs every call, makes `run` create a terminal that carries the
# labels it was given, lists live terminals, and turns the terminal's
# foreground into claude once the launch brief reaches it.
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
      *'encode launch-brief'* | *'Firstmate operational input waiting: read'* | *charter*)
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

setup_world() {
  mkdir -p "$HOME_DIR/projects" "$HOME_DIR/data" "$HOME_DIR/state"
  fm_git_init_commit "$HOME_DIR/projects/alpha"
  fm_git_add_origin "$HOME_DIR/projects/alpha" "$TMP_ROOT/remotes/alpha.git"
  printf -- '- alpha [direct-PR] - alpha project (added 2026-06-22)\n' > "$HOME_DIR/data/projects.md"
  FAKEBIN=$(make_fake_tmux "$FAKE")
  make_fake_no_mistakes "$FAKE" >/dev/null
  make_hc_stub
  scaffold_secondmate_charter "$HOME_DIR" sm-hc 'hc secondmate charter' alpha \
    || fail "secondmate charter scaffold failed"
  PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" "$ROOT/bin/fm-home-seed.sh" sm-hc "$SUB" alpha >/dev/null \
    || fail "seed failed"
  SUB=$(cd "$SUB" && pwd -P)
}

hc_spawn() {
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET -u TMUX \
    PATH="$HC_DIR/bin:$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" FAKE_HC_DIR="$HC_DIR" \
    FM_HC_BIN="$HC_DIR/bin/hc" HC_SESSION=fmtest HOME="$TMP_ROOT/user-home" \
    FM_SPAWN_NO_GUARD=1 FM_SPAWN_SKIP_HOME_SUMMARY=1 \
    "$ROOT/bin/fm-spawn.sh" sm-hc --secondmate --backend hc 2>&1
}

test_secondmate_spawn_on_hc_records_endpoint() {
  local out rc=0 meta tag runs
  mkdir -p "$TMP_ROOT/user-home"
  : > "$HC_DIR/log"
  out=$(hc_spawn) || rc=$?
  expect_code 0 "$rc" "a secondmate spawn on hc should succeed"$'\n'"$out"
  assert_not_contains "$out" "does not support --secondmate" "hc must accept --secondmate"

  tag=$(FM_HOME="$HOME_DIR" bash -c '. "'"$ROOT"'/bin/fm-backend.sh"; fm_backend_source hc; fm_backend_hometag')
  runs=$(grep $'\x1frun\x1f' "$HC_DIR/log")
  assert_contains "$runs" $'--bg' "the terminal must start in the background"
  assert_contains "$runs" $'--cwd\x1f'"$SUB" "the terminal must start in the secondmate home"
  assert_contains "$runs" "firstmate.task=fm-sm-hc" "the terminal must carry the task label"
  assert_contains "$runs" "firstmate.home=$tag" "the terminal must carry this home's label"

  meta="$HOME_DIR/state/sm-hc.meta"
  assert_grep 'kind=secondmate' "$meta" "meta must record kind=secondmate"
  assert_grep 'backend=hc' "$meta" "meta must record backend=hc"
  assert_grep 'hc_session=fmtest' "$meta" "meta must record the hc session"
  assert_grep 'hc_terminal=t9s' "$meta" "meta must record the hc terminal"
  assert_grep "home=$SUB" "$meta" "meta must record the secondmate home"
  pass "fm-spawn --secondmate on hc: launches a labeled terminal and records the endpoint"
}

test_second_spawn_with_a_live_terminal_refuses() {
  local out rc=0
  : > "$HC_DIR/log"
  out=$(hc_spawn) || rc=$?
  [ "$rc" -ne 0 ] || fail "a second spawn while the terminal lives must refuse"$'\n'"$out"
  assert_contains "$out" "already exists" "the refusal must name the live terminal"
  assert_not_contains "$(cat "$HC_DIR/log")" $'\x1frun\x1f' "a refused spawn must not start a second terminal"
  pass "fm-spawn --secondmate on hc: a live terminal refuses a second spawn"
}

setup_world
fm_test_run \
  test_secondmate_spawn_on_hc_records_endpoint \
  test_second_spawn_with_a_live_terminal_refuses
