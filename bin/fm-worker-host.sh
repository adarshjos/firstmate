#!/usr/bin/env bash
# fm-worker-host.sh - the interface a remote worker host exposes to the parent
# home. It runs only on the host, through `hc exec --on <machine>`, and only in
# a home that carries the .fm-worker-host marker.
#
# Usage (FM_HOME selects the host home):
#   fm-worker-host.sh setup --machine <name> --parent-tag <tag>
#   fm-worker-host.sh doctor
#   fm-worker-host.sh sync-code <sha> [bundle-path]
#   fm-worker-host.sh ensure-project <name> <origin>
#   fm-worker-host.sh inbox-put <task-id> <record-name>      (body on stdin)
#   fm-worker-host.sh wait <task-id> <offset> <prefix-sha256> <seconds> [snapshot-sha]
#   fm-worker-host.sh gh-token-prepare <task-id>
#   fm-worker-host.sh gh-token-verify <task-id>
#   fm-worker-host.sh gh-token-clear <task-id>
#   fm-worker-host.sh spawn-abort <task-id>
#
# setup writes the marker (machine=, parent_tag=), pins config/backend=hc,
# turns the backlog gate off (config/backlog-backend=manual), and seeds a
# names-only launch allowlist with host values only. It never rewrites an
# existing marker with a different identity. It is the only verb that runs
# without the marker.
#
# doctor prints one "<check> <ok|warn|missing> <detail>" line per check and
# exits 1 when any check is missing. gh and the project count only warn.
#
# sync-code checks out <sha> (detached) in the code checkout. A sha that is not
# present is fetched from origin, or from the bundle when one is given. A dirty
# tracked tree is refused. FM_WORKER_HOST_CODE_ROOT overrides the checkout.
#
# ensure-project clones <origin> into projects/<name>, or fetches when the
# clone exists and its origin is the same. A different origin is refused. When
# FM_WORKER_GH_TOKEN_FILE names a non-empty file, the clone and the fetch run
# with GH_TOKEN read from it and gh as the credential helper.
#
# inbox-put writes stdin as a steering record through the idempotent writer
# (bin/fm-task-inbox-lib.sh) and prints the host record name. The parent's
# record name is kept in <task>.inbox/.map so wait can report which parent
# records the worker acknowledged. The same record name never writes twice.
#
# wait blocks up to <seconds> (at most 300) and prints one JSON object
# (schema fm-worker-host-wait.v1). It returns at once when the status file has a
# complete new line past the cursor, when the cursor no longer matches the log
# (the continuity rules of bin/fm-remote-delta-read.sh, which this verb calls),
# or when the task snapshot differs from the caller's snapshot-sha. Without a
# snapshot-sha the baseline is the snapshot at entry. A quiet window returns
# status=idle. The snapshot holds the busy-state contents, the turn-ended
# stamp (file mtime in epoch seconds), the parent record names acknowledged in
# handled/, and whether data/<id>/report.md exists. The payload is base64 so the
# caller can check payload_sha256 against the exact bytes.
#
# FM_WORKER_HOST_POLL_SECONDS (default 0.5) sets the sampling interval.
#
# gh-token-* keep one task's GitHub token in memory only. prepare refuses a
# root that is not a writable tmpfs, removes fm-*/gh-token directories older
# than a day, makes <root>/fm-<id> (0700) with an empty 0600 gh-token, and
# prints path=<file>. The parent then writes the token into that file. verify
# checks the modes, the owner and that the file is not empty, and never prints
# the content. clear removes the directory. fm-teardown.sh also clears it.
# spawn-abort cleans up after a host spawn that gave up before it wrote a task
# record. It closes the hc terminals labelled for the task in this home (HC_SESSION
# selects the session; FM_HC_BIN overrides hc), deletes the token directory, and
# prints record=absent. With a task record present it changes nothing and prints
# record=present, because fm-teardown.sh owns that task.
# FM_WORKER_HOST_TOKEN_ROOT (default /dev/shm) moves the root,
# FM_WORKER_HOST_TOKEN_MAX_MIN (default 1440) sets the sweep age, and
# FM_WORKER_HOST_TOKEN_FSTYPE overrides the detected filesystem type (tests).
set -eu

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
POLL_SECONDS=${FM_WORKER_HOST_POLL_SECONDS:-0.5}
tmp=
MARKER=.fm-worker-host

die() { printf 'error: %s\n' "$1" >&2; exit 1; }

sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    die "no SHA-256 tool is available"
  fi
}

valid_task_id() {
  case "$1" in ''|*[!A-Za-z0-9._-]*|[!A-Za-z0-9]*) return 1 ;; esac
}

valid_record_name() {
  case "$1" in
    [0-9]*.msg) case "${1%.msg}" in *[!0-9]*) return 1 ;; esac ;;
    *) return 1 ;;
  esac
}

valid_machine() {
  case "$1" in ''|*[!A-Za-z0-9._-]*|[!A-Za-z0-9]*) return 1 ;; esac
}

home_dir() {
  [ -n "${FM_HOME:-}" ] || die "FM_HOME is required"
  [ -d "$FM_HOME" ] || die "FM_HOME is not a directory"
  CDPATH='' cd -- "$FM_HOME" && pwd -P
}

require_marker() {
  [ -f "$HOME_DIR/$MARKER" ] || die "this home has no $MARKER marker; run setup first"
}

marker_value() { # <key>
  sed -n "s/^$1=//p" "$HOME_DIR/$MARKER" | head -1
}

cmd_setup() {
  local machine='' tag=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --machine) [ "$#" -ge 2 ] || die "--machine needs a value"; machine=$2; shift 2 ;;
      --parent-tag) [ "$#" -ge 2 ] || die "--parent-tag needs a value"; tag=$2; shift 2 ;;
      *) die "setup: unknown argument: $1" ;;
    esac
  done
  valid_machine "$machine" || die "setup: --machine must be letters, digits, dot, dash, or underscore"
  valid_machine "$tag" || die "setup: --parent-tag must be letters, digits, dot, dash, or underscore"
  mkdir -p "$HOME_DIR/config" "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/projects"
  if [ -f "$HOME_DIR/$MARKER" ]; then
    [ "$(marker_value machine)" = "$machine" ] && [ "$(marker_value parent_tag)" = "$tag" ] \
      || die "setup: this home is already a worker host for a different machine or parent"
  else
    printf 'machine=%s\nparent_tag=%s\n' "$machine" "$tag" > "$HOME_DIR/$MARKER.tmp.$$"
    mv "$HOME_DIR/$MARKER.tmp.$$" "$HOME_DIR/$MARKER"
  fi
  printf 'hc\n' > "$HOME_DIR/config/backend"
  printf 'manual\n' > "$HOME_DIR/config/backlog-backend"
  if [ ! -e "$HOME_DIR/config/launch-env-allowlist" ]; then
    cat > "$HOME_DIR/config/launch-env-allowlist" <<'EOF'
# Names only, never values. Host values come from the host's own profile file.
ANTHROPIC_BASE_URL
ANTHROPIC_CUSTOM_HEADERS
CLAUDE_CODE_API_KEY_HELPER_TTL_MS
CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS
NODE_EXTRA_CA_CERTS
SSL_CERT_FILE
CURL_CA_BUNDLE
EOF
  fi
  printf 'setup ok machine=%s parent_tag=%s\n' "$machine" "$tag"
}

cmd_doctor() {
  local missing=0 out count d
  check() { # <name> <status> <detail>
    printf '%s %s %s\n' "$1" "$2" "$3"
    [ "$2" != missing ] || missing=1
  }
  command -v git >/dev/null 2>&1 && check git ok "$(git --version | awk '{print $3}')" || check git missing "not on PATH"
  command -v jq >/dev/null 2>&1 && check jq ok "$(jq --version)" || check jq missing "not on PATH"
  if command -v hc >/dev/null 2>&1; then
    out=$(hc --version 2>/dev/null | awk '{print $2}') || out=''
    check hc ok "${out:-unknown}"
  else
    check hc missing "not on PATH"
  fi
  command -v treehouse >/dev/null 2>&1 && check treehouse ok present || check treehouse missing "not on PATH"
  command -v claude >/dev/null 2>&1 && check claude ok present || check claude missing "not on PATH"
  if ! command -v gh >/dev/null 2>&1; then
    check gh warn "not on PATH"
  elif gh auth status >/dev/null 2>&1; then
    check gh ok authenticated
  else
    check gh warn "not authenticated"
  fi
  if [ -f "${HOME:-/nonexistent}/.claude/settings.json" ] \
    && jq -e '.apiKeyHelper | strings | length > 0' "$HOME/.claude/settings.json" >/dev/null 2>&1; then
    check key-helper ok "apiKeyHelper set"
  else
    check key-helper missing "no apiKeyHelper in ~/.claude/settings.json"
  fi
  count=0
  for d in "$HOME_DIR"/projects/*/; do
    [ -d "$d" ] && count=$((count + 1))
  done
  check projects ok "$count"
  return "$missing"
}

cmd_sync_code() {
  local sha=${1:-} bundle=${2:-} code=${FM_WORKER_HOST_CODE_ROOT:-$ROOT} head fetched
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || die "usage: sync-code <sha> [bundle-path]"
  case "$sha" in ''|*[!0-9a-fA-F]*) die "sync-code: the revision must be a hexadecimal commit id" ;; esac
  [ "${#sha}" -ge 7 ] && [ "${#sha}" -le 64 ] || die "sync-code: the revision length is not a commit id"
  git -C "$code" rev-parse --git-dir >/dev/null 2>&1 || die "sync-code: no git checkout at the code root"
  if ! git -C "$code" diff --quiet HEAD -- 2>/dev/null; then
    die "sync-code: the code checkout has uncommitted tracked changes"
  fi
  if ! git -C "$code" cat-file -e "$sha^{commit}" 2>/dev/null; then
    if [ -n "$bundle" ]; then
      [ -f "$bundle" ] || die "sync-code: no bundle at $bundle"
      # The Mac bundles origin/main..HEAD, so the bundle holds HEAD and no
      # branch; an older bundle may hold branches and no HEAD. Either shape counts.
      fetched=0
      git -C "$code" fetch --quiet -- "$bundle" 'HEAD:refs/fm-worker-host/head' 2>/dev/null && fetched=1
      git -C "$code" fetch --quiet -- "$bundle" 'refs/*:refs/fm-worker-host/*' 2>/dev/null && fetched=1
      [ "$fetched" -eq 1 ] || die "sync-code: the bundle could not be fetched"
    else
      git -C "$code" fetch --quiet origin 2>/dev/null || true
    fi
    git -C "$code" cat-file -e "$sha^{commit}" 2>/dev/null || die "sync-code: commit $sha is not available"
  fi
  git -C "$code" checkout --quiet --detach "$sha" 2>/dev/null || die "sync-code: could not check out $sha"
  head=$(git -C "$code" rev-parse HEAD)
  printf 'head=%s\n' "$head"
}

# git with the task's token for this one process: the file is read here and
# exported as GH_TOKEN, and gh answers git's credential request. Nothing goes in
# an argument, a URL or the global git config.
host_git_authed() {
  local file=${FM_WORKER_GH_TOKEN_FILE:-}
  if [ -n "$file" ] && [ ! -L "$file" ] && [ -s "$file" ]; then
    (
      GH_TOKEN=$(cat -- "$file")
      export GH_TOKEN GIT_TERMINAL_PROMPT=0
      exec git -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"
    )
  else
    git "$@"
  fi
}

cmd_ensure_project() {
  local name=${1:-} origin=${2:-} dest current
  [ "$#" -eq 2 ] || die "usage: ensure-project <name> <origin>"
  case "$name" in ''|*[!A-Za-z0-9._-]*|[!A-Za-z0-9]*) die "ensure-project: bad project name" ;; esac
  case "$origin" in ''|-*) die "ensure-project: bad origin" ;; esac
  dest="$HOME_DIR/projects/$name"
  if [ -d "$dest/.git" ]; then
    current=$(git -C "$dest" remote get-url origin 2>/dev/null) || current=''
    [ "$current" = "$origin" ] || die "ensure-project: $name already has a different origin"
    host_git_authed -C "$dest" fetch --quiet --prune origin || die "ensure-project: fetch failed"
    printf 'fetched %s\n' "$name"
  else
    [ ! -e "$dest" ] || die "ensure-project: $dest exists and is not a clone"
    mkdir -p "$HOME_DIR/projects"
    host_git_authed clone --quiet -- "$origin" "$dest" || { rm -rf -- "$dest"; die "ensure-project: clone failed"; }
    printf 'cloned %s\n' "$name"
  fi
}

cmd_inbox_put() {
  local id=${1:-} name=${2:-} body mapfile inbox host
  [ "$#" -eq 2 ] || die "usage: inbox-put <task-id> <record-name>"
  valid_task_id "$id" || die "inbox-put: bad task id"
  valid_record_name "$name" || die "inbox-put: bad record name"
  # shellcheck source=bin/fm-task-inbox-lib.sh
  . "$ROOT/bin/fm-task-inbox-lib.sh"
  body=$(cat; printf x)
  body=${body%x}
  inbox=$(fm_task_inbox_dir "$HOME_DIR/state" "$id")
  mapfile="$inbox/.map"
  mkdir -p "$inbox/handled"
  if [ -f "$mapfile" ]; then
    host=$(awk -F'\t' -v n="$name" '$1 == n {print $2; exit}' "$mapfile")
    if [ -n "$host" ] && { [ -e "$inbox/$host" ] || [ -e "$inbox/handled/$host" ]; }; then
      printf '%s\n' "$host"
      return 0
    fi
  fi
  host=$(fm_task_inbox_write_idempotent "$HOME_DIR/state" "$id" "$body") || die "inbox-put: the record could not be written"
  host=${host##*/}
  printf '%s\t%s\n' "$name" "$host" >> "$mapfile"
  printf '%s\n' "$host"
}

file_mode() { # <path> -> octal permission bits
  if stat -c '%a' "$1" >/dev/null 2>&1; then stat -c '%a' "$1"; else stat -f '%Lp' "$1"; fi
}

file_mtime() { # <file> -> epoch seconds
  if stat -c '%Y' "$1" >/dev/null 2>&1; then stat -c '%Y' "$1"; else stat -f '%m' "$1"; fi
}

gh_token_root() { printf '%s\n' "${FM_WORKER_HOST_TOKEN_ROOT:-/dev/shm}"; }

gh_token_fstype() { # <dir>
  if [ -n "${FM_WORKER_HOST_TOKEN_FSTYPE:-}" ]; then
    printf '%s\n' "$FM_WORKER_HOST_TOKEN_FSTYPE"
  elif stat -f -c '%T' "$1" >/dev/null 2>&1; then
    stat -f -c '%T' "$1"
  else
    df -P -T "$1" 2>/dev/null | awk 'NR == 2 {print $2}'
  fi
}

gh_token_sweep() { # <root>
  local root=$1 max=${FM_WORKER_HOST_TOKEN_MAX_MIN:-1440} now d base
  case "$max" in ''|*[!0-9]*) die "FM_WORKER_HOST_TOKEN_MAX_MIN must be a number of minutes" ;; esac
  now=$(date +%s)
  for d in "$root"/fm-*; do
    [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$d/gh-token" ] || continue
    base=${d##*/fm-}
    valid_task_id "$base" || continue
    [ $(( $(file_mtime "$d") + max * 60 )) -le "$now" ] || continue
    rm -rf -- "$d"
  done
}

cmd_gh_token_prepare() {
  local id=${1:-} root dir fs
  [ "$#" -eq 1 ] || die "usage: gh-token-prepare <task-id>"
  valid_task_id "$id" || die "gh-token-prepare: bad task id"
  root=$(gh_token_root)
  [ -d "$root" ] && [ -w "$root" ] || die "gh-token-prepare: $root is not a writable directory"
  fs=$(gh_token_fstype "$root")
  case "$fs" in
    tmpfs|ramfs) ;;
    *) die "gh-token-prepare: $root is not memory-backed (filesystem '${fs:-unknown}'); the token would reach disk" ;;
  esac
  gh_token_sweep "$root"
  dir="$root/fm-$id"
  [ ! -L "$dir" ] || die "gh-token-prepare: $dir is a symlink"
  (umask 077 && mkdir -p -- "$dir" && chmod 700 "$dir" && [ ! -L "$dir/gh-token" ] && : > "$dir/gh-token" && chmod 600 "$dir/gh-token") \
    || die "gh-token-prepare: could not create $dir"
  printf 'path=%s/gh-token\n' "$dir"
}

cmd_gh_token_verify() {
  local id=${1:-} dir file
  [ "$#" -eq 1 ] || die "usage: gh-token-verify <task-id>"
  valid_task_id "$id" || die "gh-token-verify: bad task id"
  dir="$(gh_token_root)/fm-$id"
  file="$dir/gh-token"
  [ -d "$dir" ] && [ ! -L "$dir" ] && [ -f "$file" ] && [ ! -L "$file" ] || die "gh-token-verify: no token file for $id"
  [ -O "$dir" ] && [ -O "$file" ] || die "gh-token-verify: the token file is not owned by this user"
  [ "$(file_mode "$dir")" = 700 ] || die "gh-token-verify: the directory mode is not 700"
  [ "$(file_mode "$file")" = 600 ] || die "gh-token-verify: the file mode is not 600"
  [ -s "$file" ] || die "gh-token-verify: the token file is empty"
  printf 'ok\n'
}

cmd_gh_token_clear() {
  local id=${1:-}
  [ "$#" -eq 1 ] || die "usage: gh-token-clear <task-id>"
  valid_task_id "$id" || die "gh-token-clear: bad task id"
  rm -rf -- "$(gh_token_root)/fm-$id"
}

cmd_spawn_abort() {
  local id=${1:-} tag list addr hc=${FM_HC_BIN:-hc}
  [ "$#" -eq 1 ] || die "usage: spawn-abort <task-id>"
  valid_task_id "$id" || die "spawn-abort: bad task id"
  if [ -e "$HOME_DIR/state/$id.meta" ] || [ -L "$HOME_DIR/state/$id.meta" ]; then
    printf 'record=present\n'
    return 0
  fi
  tag=$(FM_HOME=$HOME_DIR FM_ROOT=$ROOT bash -c '. "$FM_ROOT/bin/fm-backend-hometag-lib.sh" && fm_backend_hometag') \
    || die "spawn-abort: could not derive the home tag"
  [ -n "$tag" ] || die "spawn-abort: the home tag is empty"
  list=$(abort_terminals "$hc" "$id" "$tag") || die "spawn-abort: hc ls failed"
  for addr in $list; do
    case "$addr" in t*[!0-9a-z]*|[!t]*|t) die "spawn-abort: unexpected terminal address" ;; esac
    "$hc" kill --json "$addr" >/dev/null 2>&1 || true
    "$hc" rm --json "$addr" >/dev/null 2>&1 || true
  done
  list=$(abort_terminals "$hc" "$id" "$tag") || die "spawn-abort: hc ls failed"
  [ -z "$list" ] || die "spawn-abort: a terminal for $id is still present"
  rm -rf -- "$(gh_token_root)/fm-$id"
  printf 'record=absent\n'
}

abort_terminals() { # <hc> <id> <tag>: addresses of the task's terminals in this home
  local out
  out=$("$1" ls --json --label "firstmate.task=fm-$2" --label "firstmate.home=$3" 2>/dev/null </dev/null) || return 1
  printf '%s' "$out" | jq -r '.terminals[]?.address // empty'
}

acknowledged_json() { # <inbox-dir> -> JSON array of parent record names
  local inbox=$1 name host
  if [ -f "$inbox/.map" ]; then
    while IFS=$'\t' read -r name host; do
      [ -n "$name" ] && [ -e "$inbox/handled/$host" ] && printf '%s\n' "$name"
    done < "$inbox/.map" | sort -u | jq -R . | jq -sc .
  else
    printf '[]\n'
  fi
}

snapshot_json() { # <id>
  local id=$1 state="$HOME_DIR/state" report=false turn='' has_busy=0 busy='' ack
  ack=$(acknowledged_json "$state/$id.inbox")
  [ -f "$HOME_DIR/data/$id/report.md" ] && report=true
  [ -f "$state/$id.turn-ended" ] && turn=$(file_mtime "$state/$id.turn-ended")
  if [ -f "$state/$id.busy-state" ]; then
    has_busy=1
    # The sentinel keeps the final newline through command substitution.
    busy=$(cat "$state/$id.busy-state"; printf x)
    busy=${busy%x}
  fi
  jq -nc --argjson has_busy "$has_busy" --arg busy "$busy" --arg turn "$turn" \
    --argjson ack "$ack" --argjson report "$report" \
    '{busy_state: (if $has_busy == 1 then $busy else null end),
      turn_ended: (if $turn == "" then null else ($turn | tonumber) end),
      acknowledged: $ack, report_exists: $report}'
}

emit_wait() { # <id> <status> <snapshot-json> [delta-header-file] [payload-file]
  local id=$1 status=$2 snap=$3 headers=${4:-} payload=${5:-} snap_sha delta=null
  snap_sha=$(printf '%s' "$snap" | sha256_stdin)
  if [ -n "$headers" ]; then
    local from to to_sha payload_sha bytes reason b64=''
    from=$(sed -n 's/^from_offset=//p' "$headers")
    to=$(sed -n 's/^to_offset=//p' "$headers")
    to_sha=$(sed -n 's/^to_prefix_sha256=//p' "$headers")
    payload_sha=$(sed -n 's/^payload_sha256=//p' "$headers")
    bytes=$(sed -n 's/^payload_bytes=//p' "$headers")
    reason=$(sed -n 's/^reason=//p' "$headers")
    if [ -n "$payload" ] && [ -s "$payload" ]; then b64=$(base64 < "$payload" | tr -d '\n'); fi
    delta=$(jq -nc --argjson from "$from" --argjson to "$to" --arg to_sha "$to_sha" \
      --arg payload_sha "$payload_sha" --argjson bytes "$bytes" --arg reason "$reason" --arg b64 "$b64" \
      '{from_offset: $from, to_offset: $to, to_prefix_sha256: $to_sha, payload_sha256: $payload_sha, payload_bytes: $bytes, reason: $reason, payload_b64: $b64}')
  fi
  jq -nc --arg id "$id" --arg status "$status" --arg snapshot_sha "$snap_sha" --argjson delta "$delta" --argjson snap "$snap" \
    '{schema: "fm-worker-host-wait.v1", id: $id, status: $status, delta: $delta, snapshot_sha: $snapshot_sha} + $snap'
}

cmd_wait() {
  local id=${1:-} offset=${2:-} prefix=${3:-} secs=${4:-} baseline=${5:-}
  [ "$#" -ge 4 ] && [ "$#" -le 5 ] || die "usage: wait <task-id> <offset> <prefix-sha256> <seconds> [snapshot-sha]"
  valid_task_id "$id" || die "wait: bad task id"
  case "$offset" in ''|*[!0-9]*) die "wait: offset must be a nonnegative integer" ;; esac
  case "$prefix" in ''|*[!A-Fa-f0-9]*) die "wait: prefix-sha256 must be hexadecimal" ;; esac
  [ "${#prefix}" -eq 64 ] || die "wait: prefix-sha256 must be 64 hexadecimal characters"
  case "$secs" in ''|*[!0-9]*) die "wait: seconds must be a nonnegative integer" ;; esac
  [ "$secs" -le 300 ] || die "wait: seconds exceeds the 300-second bound"
  case "$baseline" in *[!A-Fa-f0-9]*) die "wait: snapshot-sha must be hexadecimal" ;; esac
  local snap snap_sha start rc=0 headers payload bytes
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-worker-host.XXXXXX") || die "cannot create a staging directory"
  trap '[ -z "$tmp" ] || rm -rf -- "$tmp"' EXIT
  start=$SECONDS
  if [ -z "$baseline" ]; then
    snap=$(snapshot_json "$id")
    baseline=$(printf '%s' "$snap" | sha256_stdin)
  fi
  while :; do
    snap=$(snapshot_json "$id")
    snap_sha=$(printf '%s' "$snap" | sha256_stdin)
    rc=0
    FM_HOME="$HOME_DIR" "$ROOT/bin/fm-remote-delta-read.sh" "state/$id.status" "$offset" "$prefix" 0 > "$tmp/out" 2>"$tmp/err" || rc=$?
    case "$rc" in
      0)
        headers="$tmp/headers"
        sed -n '1,/^$/p' "$tmp/out" | sed '$d' > "$headers"
        payload="$tmp/payload"
        bytes=$(sed -n 's/^payload_bytes=//p' "$headers")
        if [ "${bytes:-0}" -gt 0 ]; then tail -c "$bytes" "$tmp/out" > "$payload"; else : > "$payload"; fi
        if [ "$(sed -n 's/^status=//p' "$headers")" = delta ]; then
          emit_wait "$id" delta "$snap" "$headers" "$payload"
        else
          emit_wait "$id" continuity-broken "$snap" "$headers" "$payload"
        fi
        return 0
        ;;
      75) : ;;
      *) die "wait: the status reader failed: $(head -c 200 "$tmp/err")" ;;
    esac
    if [ "$snap_sha" != "$baseline" ]; then
      emit_wait "$id" snapshot "$snap"
      return 0
    fi
    if [ $((SECONDS - start)) -ge "$secs" ]; then
      emit_wait "$id" idle "$snap"
      return 0
    fi
    sleep "$POLL_SECONDS"
  done
}

[ "$#" -ge 1 ] || { sed -n '2,/^set -eu/{/^set -eu/!p;}' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
VERB=$1
shift
case "$VERB" in
  -h|--help|help) sed -n '2,/^set -eu/{/^set -eu/!p;}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  setup|doctor|sync-code|ensure-project|inbox-put|wait|gh-token-prepare|gh-token-verify|gh-token-clear|spawn-abort) ;;
  *) die "unknown verb: $VERB" ;;
esac
HOME_DIR=$(home_dir)
case "$VERB" in
  setup) cmd_setup "$@" ;;
  *)
    require_marker
    case "$VERB" in
      doctor) cmd_doctor "$@" ;;
      sync-code) cmd_sync_code "$@" ;;
      ensure-project) cmd_ensure_project "$@" ;;
      inbox-put) cmd_inbox_put "$@" ;;
      wait) cmd_wait "$@" ;;
      gh-token-prepare) cmd_gh_token_prepare "$@" ;;
      gh-token-verify) cmd_gh_token_verify "$@" ;;
      gh-token-clear) cmd_gh_token_clear "$@" ;;
      spawn-abort) cmd_spawn_abort "$@" ;;
    esac
    ;;
esac
