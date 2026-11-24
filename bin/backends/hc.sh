#!/usr/bin/env bash
# bin/backends/hc.sh - the herdr-core (`hc`) session-provider adapter (EXPERIMENTAL).
#
# herdr-core is the terminal core under Herdr.app: a per-user daemon that keeps
# terminals alive and answers a JSON CLI (`hc run|get|ls|read|send|keys|kill|rm`).
# It is not Herdr 1 (`herdr`, bin/backends/herdr.sh); the two share no socket,
# no id space, and no CLI. Like tmux, hc is a session provider ONLY: the
# worktree provider stays treehouse, driven by fm-spawn.sh through the same
# send/current-path primitives it uses for tmux. docs/hc-backend.md owns the
# user-facing mechanics and limits; this header owns the adapter's design.
# Sourced only through bin/fm-backend.sh's fm_backend_source in normal
# operation; the unit tests source it directly.
#
# docs/hc-backend.md "Runtime auto-detection" owns selection; an open app
# window alone never selects hc. fm_backend_detect owns the check order.
#
# Target string shape: "<session>:<address>". <session> is the hc session the
# terminal lives in (HC_SESSION at spawn time, `default` when unset) and
# <address> is hc's own terminal address (`t7`). Every call re-exports exactly
# that HC_SESSION, so a target keeps naming the core it was created on even when
# the caller's ambient HC_SESSION differs. A terminal on a
# machine added to that session (`hc machine add`) has the address
# `<machine>/t7`; its agent state is probed on the machine. Measured on hc 0.1.13: HC_SESSION
# wins over an inherited HC_TERMINAL_SOCKET, so a firstmate running inside an hc
# terminal still reaches the recorded core.
#
# Identity: each task terminal carries the labels firstmate.task=<window-label>
# and firstmate.home=<hometag> (bin/fm-backend-hometag-lib.sh). Operations that
# receive an expected label refuse a terminal whose labels do not match, so a
# recorded address can never steer input into another home's terminal. hc
# names are not used: they allow only 1-32 of [a-z0-9_-], narrower than task ids.
#
# Visibility in Herdr.app: the app shows a terminal that carries
# herdr.space=<id> and herdr.tab=<id> labels, and an unknown id becomes a new
# space or tab. create_task sets herdr.space=FM_HC_SPACE (default
# fm-<hometag>) and herdr.tab=<scoped label>, so a home's tasks group in one
# space with one tab each. Naming the space needs the app window and is not done.
#
# Measured limits on hc 0.1.13 and 0.1.14, re-checked on 0.1.22
# (docs/hc-backend.md "Limits"):
#   - `hc send` always presses Enter after pasting. There is no paste without
#     submit, so hc cannot type without submitting. `hc send --wait` reports
#     the turn the send started natively, which is what send_text_submit reads.
#   - hc reports one foreground process per terminal (`foreground` in
#     `hc get`), not a process group; when that process is a launcher,
#     agent_state also reads the rest of its process group from local `ps`.
#   - hc has an event stream (`hc events --json`, `events` in hello.features,
#     measured on 0.1.22). The watcher consumes it through
#     fm_backend_hc_wait_transition ("native event push" below); polling stays
#     the permanent fallback when `events` is absent or the reader fails.
#   - Under Firstmate's own launch a Claude Code worker reports native status
#     (`status.app` claude-code, `reported` true, advancing `turn`), measured
#     on 0.1.22. A shell pane and a harness that does not report keep
#     `status` null, which proves nothing about the agent.
#
# Binary gate: FM_HC_BIN wins, else `herdr-core`, else `hc` (the release
# asset's name and its CLI alias). `<bin> --version` must report `hc x.y.z`
# at or above FM_BACKEND_HC_MIN_VERSION (tested through
# FM_BACKEND_HC_TESTED_VERSION), and container_ensure additionally proves the
# session speaks protocol generation 1 through `hello` and that `hc schema`
# still declares the methods and error kinds this adapter uses.

# shellcheck source=bin/fm-backend-hometag-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-backend-hometag-lib.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-composer-lib.sh"
# shellcheck source=bin/fm-transition-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-transition-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-agent-process-lib.sh"

# The verified floor: the oldest herdr-core release every adapter surface
# (including `send --wait` and the `hello` handshake) was exercised against.
FM_BACKEND_HC_MIN_VERSION=0.1.14

# The oldest hc a machine may run: 0.1.22 carries the machine fixes the
# remote worker path relies on.
FM_BACKEND_HC_MACHINE_MIN_VERSION=0.1.22

# The newest release the adapter was exercised against. Versions between the
# floor and this one are tested; a newer one is not refused, because the schema
# gate below catches an API change that matters.
FM_BACKEND_HC_TESTED_VERSION=0.1.22

# What the adapter needs from `hc schema` (OpenRPC): every method it calls, and
# the error kinds it reads. hc 0.1.x has no stability promise or public
# changelog, so this gate is the cheap way to notice a silent API change.
FM_BACKEND_HC_SCHEMA_METHODS="hello server.status terminal.run terminal.list terminal.get terminal.kill terminal.rm terminal.send terminal.keys terminal.interrupt"
FM_BACKEND_HC_SCHEMA_ERROR_KINDS="not_found blocked finished unavailable status_mismatch"

# The one protocol generation this adapter speaks.
FM_BACKEND_HC_GENERATION=1

# The hc session a new task is created on: the caller's HC_SESSION, else hc's
# own default session name.
fm_backend_hc_session() {
  printf '%s' "${HC_SESSION:-default}"
}

# fm_backend_hc_bin: the resolved herdr-core binary path, or failure. The
# release asset's own name is `herdr-core`; `hc` is its CLI alias. FM_HC_BIN
# wins so tests and the lab can pin a build; version_check still proves the
# resolved file is herdr-core and no other tool.
fm_backend_hc_bin() {
  if [ -n "${FM_HC_BIN:-}" ]; then
    [ -x "$FM_HC_BIN" ] || return 1
    printf '%s' "$FM_HC_BIN"
    return 0
  fi
  command -v herdr-core 2>/dev/null || command -v hc 2>/dev/null
}

# fm_backend_hc_version_num: x.y.z as one comparable integer; a missing or
# non-numeric part counts as 0.
fm_backend_hc_version_num() {  # <x.y.z>
  local major rest minor patch
  major=${1%%.*}
  rest=${1#*.}
  minor=${rest%%.*}
  case "$rest" in
    *.*) patch=${rest#*.} ;;
    *) patch=0 ;;
  esac
  patch=${patch%%[^0-9]*}
  case "$major" in ''|*[!0-9]*) major=0 ;; esac
  case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
  case "$patch" in ''|*[!0-9]*) patch=0 ;; esac
  printf '%s' $((major * 1000000 + minor * 1000 + patch))
}

# fm_backend_hc_version_check: refuse loudly on a missing, misnamed, or
# older-than-verified binary. `<bin> --version` must print `hc x.y.z`.
fm_backend_hc_version_check() {
  local bin raw ver cur min
  bin=$(fm_backend_hc_bin) || {
    echo "error: backend=hc selected but no 'herdr-core' or 'hc' binary was found on PATH (install Herdr Core per docs/hc-backend.md or set FM_HC_BIN)" >&2
    return 1
  }
  raw=$("$bin" --version 2>/dev/null) \
    || { echo "error: '$bin --version' failed; is herdr-core installed correctly?" >&2; return 1; }
  case "$raw" in
    'hc '[0-9]*.[0-9]*.[0-9]*)
      ver=${raw#hc }
      ver=${ver%%[[:space:]]*}
      ;;
    *)
      echo "error: expected 'hc x.y.z' from '$bin --version' but got '$raw'; refusing to use a binary that is not Herdr Core" >&2
      return 1
      ;;
  esac
  cur=$(fm_backend_hc_version_num "$ver")
  min=$(fm_backend_hc_version_num "$FM_BACKEND_HC_MIN_VERSION")
  if [ "$cur" -lt "$min" ]; then
    echo "error: herdr-core $ver is older than the verified minimum $FM_BACKEND_HC_MIN_VERSION; update herdr-core before using backend=hc" >&2
    return 1
  fi
  return 0
}

# fm_backend_hc_machine_ready: prove <machine> on <session>'s core can host a
# worker: connected, at least FM_BACKEND_HC_MACHINE_MIN_VERSION, and keeping
# its core running after logout. Each failure prints its own message.
fm_backend_hc_machine_ready() {  # <session> <machine>
  local session=${1:-} machine=${2:-} json row state version linger
  fm_backend_hc_atom_valid "$session" || { echo "error: refusing hc session '$session'" >&2; return 1; }
  fm_backend_hc_atom_valid "$machine" || { echo "error: refusing hc machine name '$machine'" >&2; return 1; }
  json=$(fm_backend_hc_cli "$session" machine ls --json 2>/dev/null) \
    || { echo "error: could not read the machine list of hc session '$session'" >&2; return 1; }
  row=$(printf '%s' "$json" | jq -r --arg m "$machine" '[.machines[]? | select(.name == $m)] | first // empty
    | [.state // "", .version // "", ((.keeps_running_after_logout // false) | tostring)] | join("|")' 2>/dev/null) \
    || { echo "error: could not read the machine list of hc session '$session'" >&2; return 1; }
  [ -n "$row" ] || { echo "error: hc machine '$machine' is not added to session '$session'" >&2; return 1; }
  IFS='|' read -r state version linger <<EOF
$row
EOF
  [ "$state" = connected ] \
    || { echo "error: hc machine '$machine' is not connected (state: ${state:-unknown})" >&2; return 1; }
  version=${version#hc }
  version=${version%%[[:space:]]*}
  case "$version" in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *) echo "error: hc machine '$machine' reports an unusable version '$version'" >&2; return 1 ;;
  esac
  if [ "$(fm_backend_hc_version_num "$version")" -lt "$(fm_backend_hc_version_num "$FM_BACKEND_HC_MACHINE_MIN_VERSION")" ]; then
    echo "error: hc machine '$machine' runs hc $version, older than the required $FM_BACKEND_HC_MACHINE_MIN_VERSION" >&2
    return 1
  fi
  [ "$linger" = true ] \
    || { echo "error: hc machine '$machine' does not keep running after logout; enable linger on it before starting workers" >&2; return 1; }
  return 0
}

# fm_backend_hc_exec_env: exec the resolved binary with exactly <session>'s env
# pins. Call it only as the last command of a subshell, never in the caller's
# shell, because it unsets and exports. Ambient HC_TERMINAL_* routing markers
# are always stripped. An inherited HC_SOCKET is stripped because hc lets it
# win over HC_SESSION; FM_HC_SOCKET is the deliberate pin used by tests and the
# lab instead. The subshell replaces `env -u`, so a call starts no `env`.
fm_backend_hc_exec_env() {  # <session> <args...>
  local session=$1 bin
  shift
  bin=$(fm_backend_hc_bin) || {
    echo "error: backend=hc selected but no 'herdr-core' or 'hc' binary was found on PATH (install Herdr Core per docs/hc-backend.md or set FM_HC_BIN)" >&2
    return 1
  }
  unset HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE HC_SOCKET
  export HC_SESSION="$session"
  if [ -n "${FM_HC_SOCKET:-}" ]; then
    export HC_SOCKET="$FM_HC_SOCKET"
  fi
  exec "$bin" "$@"
}

fm_backend_hc_env_run() {  # <session> <args...>
  ( fm_backend_hc_exec_env "$@" )
}

# fm_backend_hc_cli: run hc against exactly <session>.
# An invalid or empty session is refused: an empty HC_SESSION would let hc
# fall back to whatever core the caller's environment names. stdin is
# detached so hc never consumes a caller's loop input.
fm_backend_hc_cli() {  # <session> <args...>
  local session=$1
  shift
  fm_backend_hc_atom_valid "$session" || { echo "error: refusing hc session '$session'" >&2; return 1; }
  fm_backend_hc_env_run "$session" "$@" </dev/null
}

fm_backend_hc_atom_valid() {  # <value>
  case "$1" in
    ''|-*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

# An address is hc's own `t7`, or `<machine>/t7` for a terminal on a machine
# added to the session (`hc machine add`). hc accepts the same string on
# get/read/send/keys/kill/rm, so it travels through every call unchanged.
fm_backend_hc_address_valid() {  # <value>
  local rest=$1
  case "$rest" in
    */*)
      fm_backend_hc_atom_valid "${rest%%/*}" || return 1
      rest=${rest#*/}
      ;;
  esac
  case "$rest" in
    t*) ;;
    *) return 1 ;;
  esac
  case "${rest#t}" in
    ''|*[!0123456789abcdefghijklmnopqrstuvwxyz]*) return 1 ;;
  esac
}

# fm_backend_hc_address_machine: the machine of a `<machine>/t7` address;
# empty for a core-local address.
fm_backend_hc_address_machine() {  # <address>
  case "$1" in
    */*) printf '%s' "${1%%/*}" ;;
  esac
}

# fm_backend_hc_parse_target: split "<session>:<address>" into
# FM_BACKEND_HC_SESSION and FM_BACKEND_HC_ADDRESS, or return 1.
fm_backend_hc_parse_target() {  # <target>
  local target=${1:-}
  FM_BACKEND_HC_SESSION=
  FM_BACKEND_HC_ADDRESS=
  case "$target" in
    *:*:*|:*|*:) return 1 ;;
    *:*) ;;
    *) return 1 ;;
  esac
  fm_backend_hc_atom_valid "${target%%:*}" || return 1
  fm_backend_hc_address_valid "${target#*:}" || return 1
  FM_BACKEND_HC_SESSION=${target%%:*}
  FM_BACKEND_HC_ADDRESS=${target#*:}
}

fm_backend_hc_scoped_label() {  # <window-label>
  printf '%s-%s' "$(fm_backend_hometag)" "$1"
}

# fm_backend_hc_get: `hc get --json` of the parsed target. Status 3 is hc's
# structured not_found; any other failure is an unreadable core.
fm_backend_hc_get() {  # <target>
  fm_backend_hc_parse_target "$1" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" get --json "$FM_BACKEND_HC_ADDRESS" 2>/dev/null
}

# fm_backend_hc_json_has: whether <json> holds the object member <key> with the
# string value <value>. A value inside any JSON string has its quotes escaped,
# so a program-controlled title, argv or message can never fake a member; the
# pattern allows the spacing a pretty-printer adds. <key> and <value> must be
# plain atoms, which the caller checks.
fm_backend_hc_json_has() {  # <json> <key> <value>
  local re="\"$2\"[[:space:]]*:[[:space:]]*\"$3\""
  [[ $1 =~ $re ]]
}

# fm_backend_hc_expected_home_tag: the firstmate.home label a terminal at
# <target> must carry. A machine terminal was labelled by the host's own spawn,
# so it carries the host home's tag, recorded as host_hometag on the task
# record whose window is <target>; every other terminal carries this home's tag.
fm_backend_hc_expected_home_tag() {  # <target>
  local meta tag=''
  if [ -n "$(fm_backend_hc_address_machine "$FM_BACKEND_HC_ADDRESS")" ]; then
    meta=$(fm_backend_meta_for_window "$1" "${FM_STATE_OVERRIDE:-$FM_HOME/state}" 2>/dev/null) || meta=
    [ -z "$meta" ] || tag=$(fm_meta_get "$meta" host_hometag)
  fi
  [ -n "$tag" ] || tag=$(fm_backend_hometag)
  printf '%s' "$tag"
}

# fm_backend_hc_endpoint_state: classify <target> against a fresh `hc get`.
# Prints exactly one of: ready, finished, absent, foreign, unreadable. A
# terminal is `foreign` when [expected-label] is given and its labels do not
# carry this home's labels for it; `*` accepts any task label of this home.
# The verdict reads hc's exit code (3 is not_found) and matches the few
# members it needs in the text, so a check starts no `jq` unless a label
# holds characters that cannot be matched as a plain atom.
fm_backend_hc_endpoint_state() {  # <target> [expected-label]
  local target=$1 expected=${2:-} json rc fields state task home tag
  fm_backend_hc_parse_target "$target" || { printf 'unreadable'; return 0; }
  json=$(fm_backend_hc_get "$target")
  rc=$?
  if [ "$rc" -eq 3 ]; then printf 'absent'; return 0; fi
  [ "$rc" -eq 0 ] || { printf 'unreadable'; return 0; }
  tag=$(fm_backend_hc_expected_home_tag "$target")
  case "$expected$tag" in
    *[!A-Za-z0-9_*-]*)
      fields=$(printf '%s' "$json" | jq -r '[.state // "", .labels["firstmate.task"] // "", .labels["firstmate.home"] // ""] | @tsv' 2>/dev/null) || {
        printf 'unreadable'
        return 0
      }
      IFS=$'\t' read -r state task home <<FIELDS
$fields
FIELDS
      if [ -n "$expected" ] && { [ "$home" != "$tag" ] \
        || { [ "$expected" = '*' ] && [ -z "$task" ]; } \
        || { [ "$expected" != '*' ] && [ "$task" != "$expected" ]; }; }; then
        printf 'foreign'
        return 0
      fi
      case "$state" in
        live) printf 'ready' ;;
        finished) printf 'finished' ;;
        *) printf 'unreadable' ;;
      esac
      return 0
      ;;
  esac
  if [ -n "$expected" ]; then
    fm_backend_hc_json_has "$json" firstmate.home "$tag" || { printf 'foreign'; return 0; }
    if [ "$expected" = '*' ]; then
      [[ $json =~ \"firstmate\.task\"[[:space:]]*:[[:space:]]*\"[^\"]+\" ]] || { printf 'foreign'; return 0; }
    else
      fm_backend_hc_json_has "$json" firstmate.task "$expected" || { printf 'foreign'; return 0; }
    fi
  fi
  if fm_backend_hc_json_has "$json" state live; then
    printf 'ready'
  elif fm_backend_hc_json_has "$json" state finished; then
    printf 'finished'
  else
    printf 'unreadable'
  fi
}

# Also leaves FM_BACKEND_HC_SESSION/ADDRESS set in the caller's shell, which
# the command-substituted state read above cannot do.
fm_backend_hc_target_ready() {  # <target> [expected-label]
  [ "$(fm_backend_hc_endpoint_state "$1" "${2:-}")" = ready ] && fm_backend_hc_parse_target "$1"
}

# fm_backend_hc_hello: the generation handshake for <session> over `hc
# connect`. Prints the negotiated generation, nothing on failure.
fm_backend_hc_hello() {  # <session>
  local session=$1 out gen
  out=$(fm_backend_hc_hello_raw "$session") || return 1
  gen=$(printf '%s' "$out" | jq -r '.result.generation // empty' 2>/dev/null)
  [ -n "$gen" ] || return 1
  printf '%s' "$gen"
}

# fm_backend_hc_schema_check: prove `hc schema` still declares every method and
# error kind in FM_BACKEND_HC_SCHEMA_METHODS and FM_BACKEND_HC_SCHEMA_ERROR_KINDS.
# hc starts a core on contact, schema included (measured on 0.1.18), so call this
# only once the session's core has answered. Names every missing item.
fm_backend_hc_schema_check() {  # <session>
  local session=$1 schema missing
  schema=$(fm_backend_hc_env_run "$session" schema 2>/dev/null </dev/null) \
    || { echo "error: 'hc schema' failed; cannot confirm this herdr-core matches the API the adapter uses" >&2; return 1; }
  missing=$(printf '%s' "$schema" | jq -r \
    --arg methods "$FM_BACKEND_HC_SCHEMA_METHODS" --arg kinds "$FM_BACKEND_HC_SCHEMA_ERROR_KINDS" '
      [.methods[]?.name] as $have
      | [.methods[]?.errors[]?.data.kind] as $haveKinds
      | ([($methods | split(" "))[] | select(. as $m | $have | index($m) | not) | "method " + .]
         + [($kinds | split(" "))[] | select(. as $k | $haveKinds | index($k) | not) | "error kind " + .])
      | join(", ")' 2>/dev/null) \
    || { echo "error: 'hc schema' did not return readable JSON" >&2; return 1; }
  if [ -n "$missing" ]; then
    echo "error: this herdr-core's schema lacks $missing, which the adapter uses (verified on $FM_BACKEND_HC_MIN_VERSION through $FM_BACKEND_HC_TESTED_VERSION); update the adapter before using backend=hc with it" >&2
    return 1
  fi
}

# fm_backend_hc_container_ensure: prove the binary is herdr-core at the
# verified floor, make sure the session's core answers (hc starts its own
# core on first use) and speaks protocol generation 1, check its schema, then
# print the session name.
fm_backend_hc_container_ensure() {
  local session gen
  fm_backend_hc_version_check || return 1
  command -v jq >/dev/null 2>&1 \
    || { echo "error: backend=hc selected but 'jq' is not installed (required to parse hc's JSON output)" >&2; return 1; }
  session=$(fm_backend_hc_session)
  fm_backend_hc_atom_valid "$session" || { echo "error: refusing hc session name '$session'" >&2; return 1; }
  fm_backend_hc_cli "$session" server status --json >/dev/null 2>&1 \
    || { echo "error: 'hc server status' failed for session '$session'; is herdr-core installed and startable?" >&2; return 1; }
  gen=$(fm_backend_hc_hello "$session") || {
    echo "error: herdr-core session '$session' did not answer the hello handshake; is the core reachable?" >&2
    return 1
  }
  if [ "$gen" != "$FM_BACKEND_HC_GENERATION" ]; then
    echo "error: herdr-core session '$session' speaks protocol generation '$gen', but this adapter requires generation $FM_BACKEND_HC_GENERATION" >&2
    return 1
  fi
  fm_backend_hc_schema_check "$session" || return 1
  printf '%s' "$session"
}

# fm_backend_hc_launcher_parent: print the address of the terminal this
# process runs in, so the Herdr.app tree can nest a new terminal under it, or
# print nothing. Reads the ambient HC_TERMINAL_ID that fm_backend_hc_env_run
# strips. Only a terminal that exists in <session> and is this home's own
# launcher counts: the captain's unlabeled terminal for the primary home, or
# the secondmate's own terminal (firstmate.task=fm-<owner>) for a secondmate
# home. Any other terminal, including another home's, is not a parent.
fm_backend_hc_launcher_parent() {  # <session> <owner>
  local session=$1 owner=$2 addr=${HC_TERMINAL_ID:-} want='' json task
  fm_backend_hc_address_valid "$addr" || return 0
  [ "$owner" = main ] || want="fm-$owner"
  json=$(fm_backend_hc_cli "$session" get --json "$addr" 2>/dev/null) || return 0
  task=$(printf '%s' "$json" | jq -er '.labels["firstmate.task"] // ""' 2>/dev/null) || return 0
  [ "$task" = "$want" ] && printf '%s' "$addr"
  return 0
}

# fm_backend_hc_create_task: start a login shell terminal in <cwd> for
# <window-label>, refusing a live duplicate in this home. Prints the address.
# --parent nests it under the launching terminal when that is known, else
# --no-parent. --outlive-parent keeps it alive when that parent exits, and
# --no-notify keeps hc from typing notes into the parent.
fm_backend_hc_create_task() {  # <session> <window-label> <cwd> [kind]
  local session=$1 label=$2 cwd=$3 role=${4:-ship} home scoped dup out address owner=main
  local launcher
  local -a parent
  home=$(fm_backend_hometag)
  # An empty tag would label the terminal herdr.space=fm- with no
  # firstmate.home, so no home could ever tell it from another's.
  [ -n "$home" ] || { echo "error: refusing to create $label: this home's tag is empty" >&2; return 1; }
  [ ! -f "$FM_HOME/$FM_BACKEND_HOMETAG_SECONDMATE_MARKER" ] ||
    owner=$(tr -d '[:space:]' < "$FM_HOME/$FM_BACKEND_HOMETAG_SECONDMATE_MARKER" 2>/dev/null)
  : "${owner:=main}"
  scoped=$(fm_backend_hc_scoped_label "$label")
  dup=$(fm_backend_hc_cli "$session" ls --json --label "firstmate.task=$label" --label "firstmate.home=$home" 2>/dev/null) \
    || { echo "error: 'hc ls' failed for session '$session'; cannot create $label" >&2; return 1; }
  if [ -n "$(printf '%s' "$dup" | jq -r '.terminals[]?.address' 2>/dev/null)" ]; then
    echo "error: hc terminal for $label already exists in session '$session'" >&2
    return 1
  fi
  launcher=$(fm_backend_hc_launcher_parent "$session" "$owner")
  parent=(--no-parent)
  [ -z "$launcher" ] || parent=(--parent "$launcher")
  out=$(fm_backend_hc_cli "$session" run --bg --json "${parent[@]}" --outlive-parent --no-notify \
    --cwd "$cwd" \
    --label "firstmate.task=$label" --label "firstmate.home=$home" \
    --label "firstmate.role=$role" --label "firstmate.owner=$owner" \
    --label "herdr.space=${FM_HC_SPACE:-fm-$home}" --label "herdr.tab=$scoped" 2>&1) \
    || { echo "error: hc run failed for $label: $out" >&2; return 1; }
  address=$(printf '%s' "$out" | jq -r '.address // empty' 2>/dev/null)
  fm_backend_hc_address_valid "$address" || { echo "error: hc run did not return a terminal address for $label (got: $out)" >&2; return 1; }
  printf '%s\n' "$address"
}

# fm_backend_hc_capture: the screen plus <lines> of history, the same window
# tmux's `capture-pane -S -<lines>` returns.
fm_backend_hc_capture() {  # <target> <lines> [expected-label]
  local lines=${2:-200}
  fm_backend_hc_target_ready "$1" "${3:-}" || return 1
  case "$lines" in ''|*[!0-9]*) lines=200 ;; esac
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" read --lines "$lines" "$FM_BACKEND_HC_ADDRESS" 2>/dev/null
}

# fm_backend_hc_visible_capture: the screen only (`--lines 0`).
fm_backend_hc_visible_capture() {  # <target> [expected-label]
  fm_backend_hc_target_ready "$1" "${2:-}" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" read --lines 0 "$FM_BACKEND_HC_ADDRESS" 2>/dev/null
}

# fm_backend_hc_normalize_key: firstmate's key vocabulary onto hc key names.
fm_backend_hc_normalize_key() {  # <key>
  case "$1" in
    Enter|enter|C-m) printf 'enter' ;;
    Escape|escape|Esc|esc) printf 'esc' ;;
    C-c|c-c|ctrl+c|Ctrl+c|Ctrl+C|ctrl-c) printf 'ctrl+c' ;;
    C-u|c-u|ctrl+u|Ctrl+u|Ctrl+U|ctrl-u) printf 'ctrl+u' ;;
    Up) printf 'up' ;;
    Down) printf 'down' ;;
    Tab) printf 'tab' ;;
    *) printf '%s' "$1" ;;
  esac
}

# fm_backend_hc_native_status: the terminal's reported status word
# (working|idle|done|blocked|error), empty when it reports none. A record that
# says `reported: false` (a status the core carried over rather than heard from
# the program) counts as none. Fails when the terminal cannot be read.
fm_backend_hc_native_status() {  # <target>
  local json
  json=$(fm_backend_hc_get "$1") || return 1
  printf '%s' "$json" | jq -r 'if .reported == false then empty else .status.state // empty end' 2>/dev/null
}

# fm_backend_hc_status_detail: the blocked or error reason as one printable
# line, `<kind>: <msg>`. The text comes from the worker's program, so it is
# stripped of control characters and cut short.
fm_backend_hc_status_detail() {  # <target>
  local json
  json=$(fm_backend_hc_get "$1") || return 1
  printf '%s' "$json" | jq -r '(.status // {}) | [.kind // "", .msg // ""] | join(": ") | sub("^: "; "")' 2>/dev/null \
    | LC_ALL=C tr -c '[:print:]' ' ' | cut -c1-120 | sed 's/ *$//'
}

# fm_backend_hc_status_kind: why a blocked terminal waits: permission, question
# or auth. Empty when the program gave no kind or reports no status.
fm_backend_hc_status_kind() {  # <target>
  local json kind
  json=$(fm_backend_hc_get "$1") || return 1
  kind=$(printf '%s' "$json" | jq -r '.status.kind // empty' 2>/dev/null)
  case "$kind" in
    permission|question|auth) printf '%s' "$kind" ;;
  esac
}

# fm_backend_hc_send_key: `hc keys` is not refused by the core for a blocked
# terminal, so this adapter refuses it. Any key but a cancel key would answer
# the dialog on the worker's behalf (Enter accepts the default choice), and
# only Escape and Ctrl+C decline it. Exit 9 matches `hc send`'s refusal.
fm_backend_hc_send_key() {  # <target> <key> [expected-label]
  local key status
  fm_backend_hc_target_ready "$1" "${3:-}" || return 1
  key=$(fm_backend_hc_normalize_key "$2")
  status=$(fm_backend_hc_native_status "$1") || return 1
  if [ "$status" = blocked ]; then
    case "$key" in
      esc|ctrl+c) ;;
      *)
        echo "error: hc terminal $1 is blocked waiting on a dialog; refusing to send '$2' (only Escape or Ctrl+C may decline it)" >&2
        return 9
        ;;
    esac
  fi
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" keys --json "$FM_BACKEND_HC_ADDRESS" \
    -- "$key" >/dev/null 2>&1
}

# fm_backend_hc_interrupt: `hc interrupt`, which presses Escape for a program
# that reports status and Ctrl+C for one that does not, and never escalates.
# Prints hc's own outcome (stopped, unknown, ...). Fails when the terminal is
# not this task's or hc cannot deliver.
fm_backend_hc_interrupt() {  # <target> [expected-label]
  local out outcome
  fm_backend_hc_target_ready "$1" "${2:-}" || return 1
  out=$(fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" interrupt --json --timeout 5 "$FM_BACKEND_HC_ADDRESS" 2>/dev/null) || return 1
  outcome=$(printf '%s' "$out" | jq -r '.outcome // empty' 2>/dev/null)
  [ -n "$outcome" ] || return 1
  printf '%s' "$outcome"
}

# fm_backend_hc_send_text_line: paste one line and submit it (`hc send`). The
# `--` delimiter keeps flag-looking text from being parsed as options.
fm_backend_hc_send_text_line() {  # <target> <text> [expected-label]
  fm_backend_hc_target_ready "$1" "${3:-}" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" send --json "$FM_BACKEND_HC_ADDRESS" -- "$2" >/dev/null 2>&1
}

fm_backend_hc_current_path() {  # <target> [expected-label]
  local json
  fm_backend_hc_target_ready "$1" "${2:-}" || return 0
  json=$(fm_backend_hc_get "$1") || return 0
  printf '%s' "$json" | jq -r '.foreground.cwd // .cwd // empty' 2>/dev/null
}

fm_backend_hc_composer_caps() {
  printf 'styled=0\ncursor=0\nidentity=0\nrows=%s\n' "$FM_COMPOSER_CAPTURE_LINES"
}

fm_backend_hc_composer_state() {  # <target> [expected-label] -> empty|pending|pending-unproven|unknown
  local cap verdict
  cap=$(fm_backend_hc_visible_capture "$1" "${2:-}") || { printf 'unknown'; return 0; }
  verdict=$(fm_composer_classify_screen "$(fm_backend_hc_composer_caps)" "$cap")
  [ "$verdict" != need-identity ] || verdict=unknown
  printf '%s' "$verdict"
}

# fm_backend_hc_send_text_submit: one `hc send --wait`, which pastes, presses
# Enter, and reports the turn it started. Echoes
# empty|pending|pending-unproven|unknown|send-failed, a subset of the
# proof-carrying submit vocabulary.
#
# A started turn or a still-working wait confirms the submit natively, which
# no composer text can fake. A program that never reports status answers
# started:null once the bounded wait times out; the send still typed and
# entered, so the verdict falls back to the composer screen, and only a
# proven pending composer gets Enter retries through the shared loop. A
# blocked terminal refuses with exit 9 before typing - unknown, with a
# diagnostic and no retries, never forced. The other structured refusals
# (3 not_found, 11 finished) and any other failure are send-failed.
fm_backend_hc_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle> [expected-label]
  local target=$1 text=$2 retries=$3 sleep_s=$4 settle=$5 expected=${6:-}
  local wait_secs out rc started wait_status verdict
  case "$retries" in ''|*[!0-9]*) retries=1 ;; esac
  case "$sleep_s" in ''|*[!0-9.]*) sleep_s=0.4 ;; esac
  case "$settle" in ''|*[!0-9.]*) settle=0 ;; esac
  fm_backend_hc_target_ready "$target" "$expected" || { printf 'send-failed'; return 0; }
  wait_secs=$(awk -v r="$retries" -v s="$sleep_s" 'BEGIN { v = r * s; if (v < 1) v = 1; printf "%d", (v == int(v) ? v : int(v) + 1) }' 2>/dev/null)
  case "$wait_secs" in ''|*[!0-9]*|0) wait_secs=1 ;; esac
  out=$(fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" send --json "$FM_BACKEND_HC_ADDRESS" \
    --wait --timeout "$wait_secs" -- "$text" 2>&1)
  rc=$?
  case "$rc" in
    0) ;;
    9)
      echo "error: hc send refused $target - the terminal is blocked waiting on input (never forced): $out" >&2
      printf 'unknown'
      return 0
      ;;
    *) printf 'send-failed'; return 0 ;;
  esac
  started=$(printf '%s' "$out" | jq -r '.started // empty' 2>/dev/null)
  wait_status=$(printf '%s' "$out" | jq -r '.wait.status // empty' 2>/dev/null)
  if [ "$started" = true ] || [ "$wait_status" = working ]; then
    printf 'empty'
    return 0
  fi
  [ "$settle" = 0 ] || sleep "$settle"
  verdict=$(fm_backend_hc_composer_state "$target" "$expected")
  case "$verdict" in
    pending|pending-unproven)
      fm_composer_submit_retry_core fm_backend_hc_send_key fm_backend_hc_composer_state \
        "$target" "$retries" "$sleep_s" "$expected"
      ;;
    *) printf '%s' "$verdict" ;;
  esac
}

# fm_backend_hc_busy_state: hc's native agent status. `working` is busy; the
# settled words are idle; `blocked` (the program waits on a permission,
# question, or auth dialog) and `error` keep their own words so supervision can
# tell them from a silent terminal; no reported status is unknown. Every shared
# consumer tests only for the exact word `busy`, so the extra words read as
# not busy, as tern's `blocked` does.
fm_backend_hc_busy_state() {  # <target>
  local json
  json=$(fm_backend_hc_get "$1") || { printf 'unknown'; return 0; }
  case "$(printf '%s' "$json" | jq -r 'if .reported == false then empty else .status.state // empty end' 2>/dev/null)" in
    working) printf 'busy' ;;
    idle|done) printf 'idle' ;;
    blocked) printf 'blocked' ;;
    error) printf 'error' ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_hc_has_method: whether <session>'s core lists <method> in
# hello.methods. The list is cached per session in the caller's shell, so call
# this without command substitution. An unreadable hello is no, and is not
# cached.
fm_backend_hc_has_method() {  # <session> <method>
  local session=$1 method=$2 out
  if [ "${FM_BACKEND_HC_METHODS_FOR:-}" != "$session" ]; then
    out=$(fm_backend_hc_hello_raw "$session" | jq -r '(.result.methods // [])[]' 2>/dev/null) || out=
    [ -n "$out" ] || return 1
    FM_BACKEND_HC_METHODS_FOR=$session
    FM_BACKEND_HC_METHODS=$out
  fi
  printf '%s\n' "$FM_BACKEND_HC_METHODS" | grep -Fxq -- "$method"
}

# fm_backend_hc_pause: a sleep that hc can cut short. Blocks in `hc wait` for
# up to <secs> and returns early when the terminal reports news (exit, a status
# change). Falls back to a plain sleep when the core lacks terminal.wait or the
# wait cannot run. Only a `timeout` result proves hc really blocked: any other
# result may be an instant return on an already-idle or finished terminal, so
# the next pause sleeps instead of spinning. Sets FM_BACKEND_HC_PAUSED to the
# seconds that really elapsed (0 on an early wake), for callers that keep a
# deadline.
fm_backend_hc_pause() {  # <target> <secs>
  local target=$1 secs=$2 out reason
  FM_BACKEND_HC_PAUSED=$secs
  if [ "${FM_BACKEND_HC_PAUSE_EARLY:-0}" != 1 ] \
     && fm_backend_hc_parse_target "$target" \
     && fm_backend_hc_has_method "$FM_BACKEND_HC_SESSION" terminal.wait \
     && case "$secs" in ''|*[!0-9.]*) false ;; *) true ;; esac; then
    out=$(fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" wait --json --timeout "$secs" "$FM_BACKEND_HC_ADDRESS" 2>/dev/null) || out=
    reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null) || reason=
    if [ "$reason" = timeout ]; then
      FM_BACKEND_HC_PAUSE_EARLY=0
      return 0
    fi
    if [ -n "$reason" ]; then
      FM_BACKEND_HC_PAUSE_EARLY=1
      FM_BACKEND_HC_PAUSED=0
      return 0
    fi
  fi
  FM_BACKEND_HC_PAUSE_EARLY=0
  sleep "$secs"
}

# fm_backend_hc_kill: end the program and remove the terminal, then prove it is
# gone. Already absent is a silent success; a terminal still present, a core
# that cannot be read, or a terminal without this home's labels is a refusal.
fm_backend_hc_kill() {  # <target> [unused] [expected-label]
  local target=$1 expected=${3:-'*'} state
  fm_backend_hc_parse_target "$target" || return 1
  state=$(fm_backend_hc_endpoint_state "$target" "$expected")
  case "$state" in
    absent) return 0 ;;
    foreign) echo "error: hc terminal $target does not carry this task's labels; refusing to close it" >&2; return 1 ;;
    unreadable) echo "error: hc terminal $target could not be read, so it was not closed" >&2; return 1 ;;
  esac
  if [ "$state" = ready ]; then
    fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" kill --json "$FM_BACKEND_HC_ADDRESS" >/dev/null 2>&1 || true
    # Let the exit land before rm, so the proof below reads a settled terminal.
    ! fm_backend_hc_has_method "$FM_BACKEND_HC_SESSION" terminal.wait \
      || fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" wait --json --timeout 3 "$FM_BACKEND_HC_ADDRESS" >/dev/null 2>&1 || true
  fi
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" rm --json "$FM_BACKEND_HC_ADDRESS" >/dev/null 2>&1 || true
  state=$(fm_backend_hc_endpoint_state "$target")
  case "$state" in
    absent) return 0 ;;
    unreadable) echo "error: hc terminal $target could not be read after its close, so whether it survived is unknown" >&2 ;;
    *) echo "error: hc terminal $target is still present after its close" >&2 ;;
  esac
  return 1
}

# fm_backend_hc_agent_state: recovery-grade state (vocabulary owned by
# bin/fm-backend.sh's fm_backend_agent_state). A structured not_found or a
# finished terminal is `missing`: an hc terminal whose program ended can never
# host the agent again, exactly like a closed tmux window. A live terminal is
# classified from its native status when the program reports one, otherwise
# from hc's foreground process through the shared classifier.
fm_backend_hc_agent_state() {  # <target>
  local json rc fields state name argv0 args pid class machine
  fm_backend_hc_parse_target "${1:-}" || { printf 'unreadable'; return 0; }
  machine=$(fm_backend_hc_address_machine "$FM_BACKEND_HC_ADDRESS")
  json=$(fm_backend_hc_get "$1")
  rc=$?
  if [ "$rc" -eq 3 ]; then printf 'missing'; return 0; fi
  [ "$rc" -eq 0 ] || { printf 'unreadable'; return 0; }
  # A live terminal whose program reports native status is hosting an agent:
  # the core clears the status when the root shell returns to the foreground,
  # so no process-table read is needed. No status falls through to the scrape.
  if printf '%s' "$json" | jq -e '.state == "live" and .reported != false and ((.status.state // "") != "")' >/dev/null 2>&1; then
    printf 'alive'
    return 0
  fi
  fields=$(printf '%s' "$json" | jq -r '[.state // "", .foreground.name // "", .foreground.argv[0] // "",
    ((.foreground.argv // []) | join(" ")), (.foreground.pid // "" | tostring)] | @tsv' 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  IFS=$'\t' read -r state name argv0 args pid <<EOF
$fields
EOF
  case "$state" in
    finished) printf 'missing'; return 0 ;;
    live) ;;
    *) printf 'unreadable'; return 0 ;;
  esac
  [ -n "$name$argv0" ] || { printf 'unreadable'; return 0; }
  # A machine terminal's pid belongs to the machine, so it never reaches the
  # classifier, which reads /proc and ps on this host.
  if [ -n "$machine" ]; then
    class=$(fm_agent_process_classify "$name" "$argv0" "$args")
  else
    class=$(fm_agent_process_classify "$name" "$argv0" "$args" "$pid")
  fi
  [ "$class" != agent ] || { printf 'alive'; return 0; }
  # A launcher (a wrapper script, or a tool that runs the harness as a child)
  # is what hc names as the foreground; the harness itself is another member
  # of the same foreground process group, which is what tmux reads too. A shell
  # wrapper waiting on the harness is such a launcher, so a shell is only dead
  # once its group holds no harness.
  rc=0
  if [ -n "$machine" ]; then
    fm_backend_hc_machine_group_has_agent "$FM_BACKEND_HC_SESSION" "$machine" "$pid" || rc=$?
  else
    fm_backend_hc_group_has_agent "$pid" || rc=$?
  fi
  case "$rc" in
    0) printf 'alive'; return 0 ;;
    2) printf 'unreadable'; return 0 ;;
  esac
  [ "$class" != shell ] || { printf 'dead'; return 0; }
  printf 'ambiguous'
}

# fm_backend_hc_group_has_agent: whether any other process in <pid>'s process
# group classifies as a harness. 0 yes, 1 none, 2 the process table or the group
# cannot be read, so "none" is not a finding.
fm_backend_hc_group_has_agent() {  # <pid>
  local pid=$1 pgid member mpgid comm args table
  case "$pid" in ''|*[!0123456789]*) return 2 ;; esac
  pgid=$(LC_ALL=C ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
  table=$(LC_ALL=C ps -A -o pid=,pgid=,comm= 2>/dev/null)
  [ -n "$pgid" ] && [ -n "$table" ] || return 2
  while read -r member mpgid comm; do
    [ "$mpgid" = "$pgid" ] && [ "$member" != "$pid" ] || continue
    args=$(LC_ALL=C ps -o args= -p "$member" 2>/dev/null) || continue
    [ "$(fm_agent_process_classify "$comm" "${args%% *}" "$args" "$member")" = agent ] && return 0
  done <<EOF
$table
EOF
  return 1
}

# fm_backend_hc_machine_group_has_agent: the same probe on a machine, from one
# `hc exec` of `ps` there. The machine's own table names the group, so no
# machine pid is looked up on this host. Same 0/1/2 contract.
fm_backend_hc_machine_group_has_agent() {  # <session> <machine> <pid>
  local session=$1 machine=$2 pid=$3 table pgid member mpgid comm args
  case "$pid" in ''|*[!0123456789]*) return 2 ;; esac
  fm_backend_hc_atom_valid "$machine" || return 2
  table=$(fm_backend_hc_cli "$session" exec --on "$machine" --timeout 20 -- \
    ps -e -o pid=,pgid=,comm=,args= 2>/dev/null) || return 2
  pgid=$(printf '%s\n' "$table" | awk -v p="$pid" '$1 == p { print $2; exit }')
  [ -n "$pgid" ] || return 2
  while read -r member mpgid comm args; do
    [ "$mpgid" = "$pgid" ] && [ "$member" != "$pid" ] || continue
    [ "$(fm_agent_process_classify "$comm" "${args%% *}" "$args")" = agent ] && return 0
  done <<EOF
$table
EOF
  return 1
}

# --- native event push: `hc events` subscriber -------------------------------
#
# The push half of supervision for hc homes (the same watcher splice herdr, rex
# and t3code use: bin/fm-backend.sh "native event push"). Instead of a blind
# `sleep POLL`, fm_backend_hc_wait_transition blocks on one `hc events --json
# --label firstmate.home=<tag>` reader and returns the instant a watched
# terminal reports `blocked`. hc's snapshot line, `status` and `finished`
# events are normalized through fm_transition_record, so the shared policy and
# per-terminal dedupe (bin/fm-transition-lib.sh) decide what wakes. Polling
# stays the permanent fallback: an hc without `events` in hello.features, a
# reader that cannot subscribe or ends early, and the watcher's own failure
# counter (EVENT_CAP_FAIL_MAX) all hand the cycle back to the poll loop.

FM_BACKEND_HC_ESCALATED_PREFIX=".hc-escalated-"

# fm_backend_hc_hello_raw: the raw `hello` reply for <session> over `hc connect`.
fm_backend_hc_hello_raw() {  # <session>
  local session=$1
  printf '{"jsonrpc":"2.0","method":"hello","params":{"generation":%s},"id":1}\n' \
      "$FM_BACKEND_HC_GENERATION" \
    | fm_backend_hc_env_run "$session" connect --session "$session" 2>/dev/null
}

# fm_backend_hc_events_capable: 0 when <session>'s core speaks generation 1 and
# lists `events` in hello.features. The gate is the advertised feature, never
# the version number: the release that added the stream is not in hc's
# changelog. FM_BACKEND_HC_EVENTS=off keeps a home on polling. The watcher
# memoizes the verdict per session.
fm_backend_hc_events_capable() {  # <session>
  local session=$1 out
  [ "${FM_BACKEND_HC_EVENTS:-on}" != off ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  fm_backend_hc_atom_valid "$session" || return 1
  out=$(fm_backend_hc_hello_raw "$session") || return 1
  printf '%s' "$out" | jq -e --argjson gen "$FM_BACKEND_HC_GENERATION" \
    '.result | (.generation == $gen) and ((.features // []) | index("events") != null)' \
    >/dev/null 2>&1
}

# fm_backend_hc_normalize_event: THE single normalize point. Snapshot rows and
# stream events both flow through here into the shared transition record. A
# state outside idle|working|done|blocked (hc's `error`) stays as reported and
# reads as `fallback` in the policy, so it never wakes by itself.
fm_backend_hc_normalize_event() {  # <address> <to_status> <app> <kind>
  fm_transition_record "$1" "" "" "$2" "$3" "$4"
}

fm_backend_hc_commit_transition() {  # <state_dir> <session> <record>
  fm_transition_commit "$1" "$FM_BACKEND_HC_ESCALATED_PREFIX" "$2" "$3"
}

fm_backend_hc_clear_transition() {  # <state_dir> <window>
  fm_transition_clear "$1" "$FM_BACKEND_HC_ESCALATED_PREFIX" "$2"
}

# fm_backend_hc_edge: route one terminal state through the shared policy and
# per-terminal dedupe (bin/fm-transition-lib.sh), the way fm_transition_apply
# does, but build the record only for a fresh actionable edge. A record costs
# six `tr` starts, so a quiet cycle must not build one per terminal. Returns 0
# with the record in FM_BACKEND_HC_HIT on a fresh actionable edge, 3 when the
# terminal is gone, and 1 for everything else.
fm_backend_hc_edge() {  # <state_dir> <session> <address> <to_status> <app> <kind>
  local state=$1 session=$2 addr=$3 to=$4 app=$5 kind=$6 marker
  case "$(fm_transition_policy "$to")" in
    actionable)
      marker=$(fm_transition_marker "$state" "$FM_BACKEND_HC_ESCALATED_PREFIX" "$session:$addr")
      [ ! -e "$marker" ] || return 1
      FM_BACKEND_HC_HIT=$(fm_backend_hc_normalize_event "$addr" "$to" "$app" "$kind")
      return 0
      ;;
    absorb)
      # Clearing needs a marker path; with no marker for any terminal, skip it.
      set -- "$state/$FM_BACKEND_HC_ESCALATED_PREFIX"*
      [ ! -e "$1" ] || fm_transition_clear "$state" "$FM_BACKEND_HC_ESCALATED_PREFIX" "$session:$addr"
      ;;
    rescan) return 3 ;;
  esac
  return 1
}

# fm_backend_hc_reconcile: route every watched terminal found in <json> (an
# events snapshot or an `hc ls --json` reply) through the policy. Sets
# FM_BACKEND_HC_SEEN to the watched addresses the reply listed and
# FM_BACKEND_HC_HIT to the record of a fresh actionable one; returns 0 on a hit.
# The caller's shell runs this, not a command substitution, so both survive.
# A finished terminal is skipped here: a level read must never end the wait
# every cycle; only a live `finished` event does.
fm_backend_hc_reconcile() {  # <json> <state_dir> <session> <addresses-with-spaces>
  local json=$1 state=$2 session=$3 addrs=$4 rows addr to kind app fin apply_rc
  FM_BACKEND_HC_SEEN=' '
  FM_BACKEND_HC_HIT=
  rows=$(printf '%s' "$json" | jq -r '.terminals[]? | [.address // "-",
    ((.status | if type == "object" then (.state // "-") else (. // "-") end)),
    ((.status | if type == "object" then (.kind // "-") else "-" end)),
    ((.status | if type == "object" then (.app // "-") else "-" end)),
    (.state // "-")] | @tsv' 2>/dev/null) || return 1
  while IFS=$'\t' read -r addr to kind app fin; do
    case "$addrs" in *" $addr "*) ;; *) continue ;; esac
    FM_BACKEND_HC_SEEN="$FM_BACKEND_HC_SEEN$addr "
    [ "$fin" != finished ] || continue
    [ "$to" != - ] || continue
    [ "$kind" != - ] || kind=
    [ "$app" != - ] || app=
    case "$app" in firstmate | firstmate-*) continue ;; esac
    apply_rc=0
    fm_backend_hc_edge "$state" "$session" "$addr" "$to" "$app" "$kind" || apply_rc=$?
    [ "$apply_rc" -ne 0 ] || return 0
  done <<ROWS
$rows
ROWS
  return 1
}

# fm_backend_hc_wait_transition: the bounded event wait. Blocks up to
# <timeout_secs> for one of <window...> ("<session>:<address>") to reach a fresh
# `blocked` edge, then prints the normalized record and returns 0. Returns 1
# when the full budget passed with no actionable edge, or a watched terminal
# finished or vanished (the caller's poll cycle reconciles it at once); returns
# 2 when the event path is unusable (not capable, no snapshot, reader missing
# or ended early) so the caller sleeps the budget itself.
#
# One reader per call. Its first line is the snapshot, which is the level
# reconcile; a watched terminal missing from it (a first snapshot can be empty)
# gets one `hc ls --json --label` reconcile instead. `missed` is followed by a
# fresh snapshot, which reconciles the same way. Firstmate's own 7501 records
# (app firstmate or firstmate-<harness>) are never the worker's state.
fm_backend_hc_wait_transition() {  # <session> <timeout_secs> <state_dir> <window...>
  local session=$1 timeout=$2 state=$3
  shift 3
  local w addrs=' ' windows=() tag fifo_dir fifo reader_pid line left lrc
  local rc=1 ended=timeout fields addr type to kind app apply_rc json began deadline
  case "$timeout" in ''|*[!0-9]*|0) return 2 ;; esac
  for w in "$@"; do
    fm_backend_hc_parse_target "$w" || continue
    [ "$FM_BACKEND_HC_SESSION" = "$session" ] || continue
    windows+=("$w")
    addrs="$addrs$FM_BACKEND_HC_ADDRESS "
  done
  [ "${#windows[@]}" -gt 0 ] || return 2
  if [ "${FM_BACKEND_EVENTS_CAPABILITY_CONFIRMED:-0}" != 1 ]; then
    fm_backend_hc_events_capable "$session" || return 2
  fi
  tag=$(fm_backend_hometag)

  fifo_dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-hc-eventwait.XXXXXX") || return 2
  fifo="$fifo_dir/events"
  if ! mkfifo "$fifo" 2>/dev/null; then
    rm -rf "$fifo_dir" 2>/dev/null || true
    return 2
  fi
  # The subshell execs hc, so $! is hc's own pid and the kill below reaches it.
  ( fm_backend_hc_exec_env "$session" events --json --label "firstmate.home=$tag" ) \
    > "$fifo" 2>/dev/null < /dev/null &
  reader_pid=$!
  if ! exec 9< "$fifo"; then
    kill "$reader_pid" 2>/dev/null || true
    wait "$reader_pid" 2>/dev/null || true
    rm -rf "$fifo_dir" 2>/dev/null || true
    return 2
  fi
  if ! IFS= read -r -t 20 -u 9 line; then
    rc=2
  else
    case "$line" in
      *'"terminals"'*) ;;
      *) rc=2 ;;
    esac
  fi

  if [ "$rc" -eq 1 ]; then
    if fm_backend_hc_reconcile "$line" "$state" "$session" "$addrs"; then
      printf '%s' "$FM_BACKEND_HC_HIT"
      rc=0
    else
      for w in "${windows[@]}"; do
        case "$FM_BACKEND_HC_SEEN" in *" ${w#*:} "*) continue ;; esac
        json=$(fm_backend_hc_cli "$session" ls --json --label "firstmate.home=$tag" 2>/dev/null) || break
        if fm_backend_hc_reconcile "$json" "$state" "$session" "$addrs"; then
          printf '%s' "$FM_BACKEND_HC_HIT"
          rc=0
        fi
        break
      done
    fi
  fi

  # The budget counts from a live subscription, so a slow start never eats it.
  deadline=$((SECONDS + timeout))
  while [ "$rc" -eq 1 ]; do
    left=$((deadline - SECONDS))
    [ "$left" -gt 0 ] || { ended=timeout; break; }
    began=$SECONDS
    IFS= read -r -t "$left" -u 9 line
    lrc=$?
    if [ "$lrc" -ne 0 ]; then
      # bash 3.2 reports a read timeout as status 1, the same as end of file, so
      # a full-length read with the reader still alive is the timeout.
      if kill -0 "$reader_pid" 2>/dev/null && [ $((SECONDS - began)) -ge $((left - 1)) ]; then
        continue
      fi
      ended=eof
      break
    fi
    case "$line" in
      *'"method":"heartbeat"'* | *'"method":"missed"'*) continue ;;
      *'"method"'*) ;;
      *'"terminals"'*)
        if fm_backend_hc_reconcile "$line" "$state" "$session" "$addrs"; then
          printf '%s' "$FM_BACKEND_HC_HIT"
          rc=0
        fi
        continue
        ;;
    esac
    case "$line" in
      *'"type":"status"'* | *'"type":"finished"'* | *'"type":"lost"'* | *'"type":"removed"'*) ;;
      *) continue ;;
    esac
    fields=$(printf '%s' "$line" | jq -r '.params | [.terminal // "-", .type // "-",
      (.data.status.state // "-"), (.data.status.kind // "-"), (.data.status.app // "-")] | @tsv' 2>/dev/null) || continue
    IFS=$'\t' read -r addr type to kind app <<FIELDS
$fields
FIELDS
    case "$addrs" in *" $addr "*) ;; *) continue ;; esac
    [ "$kind" != - ] || kind=
    [ "$app" != - ] || app=
    case "$app" in firstmate | firstmate-*) continue ;; esac
    case "$type" in
      status) [ "$to" != - ] || continue ;;
      *) to=gone ;;
    esac
    apply_rc=0
    fm_backend_hc_edge "$state" "$session" "$addr" "$to" "$app" "$kind" || apply_rc=$?
    case "$apply_rc" in
      0) printf '%s' "$FM_BACKEND_HC_HIT"; rc=0 ;;
      3) rc=3 ;;
    esac
  done
  kill "$reader_pid" 2>/dev/null || true
  wait "$reader_pid" 2>/dev/null || true
  exec 9<&-
  rm -rf "$fifo_dir" 2>/dev/null || true
  case "$rc" in
    0) return 0 ;;
    2) return 2 ;;
    3) return 1 ;;
  esac
  [ "$ended" = timeout ] && return 1
  return 2
}
