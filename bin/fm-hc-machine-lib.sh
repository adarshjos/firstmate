#!/usr/bin/env bash
# fm-hc-machine-lib.sh - the Mac side of an hc remote worker host: brief path
# map, project allow-list, host exec wrapper, code sync, and the proxy task
# record fields. Source it; it sets no shell options and has no side effects.
# The host side is bin/fm-worker-host.sh.
#
# config/hc-machines holds one line per machine: `machine=<name>
# projects=<a>,<b> [host_home=<abs path>]`. Blank lines and # comments are
# skipped. A present file replaces the built-in entry for agent-host
# (bqproxyserv and cloudprovisionservice, host home /home/agent/firstmate), so
# an empty file allows nothing.
#
#   fm_hcm_project_allowed <machine> <project>     refuse an unlisted project
#   fm_hcm_host_home <machine>                     the machine's host home
#   fm_hcm_map_brief <file> <mac-root> <host-root> mapped brief on stdout
#   fm_hcm_exec <session> <machine> <secs> [--cwd D] [--env K=V]... [--stdin] -- <argv...>
#   fm_hcm_file_write <session> <machine> <abs path>          (body on stdin)
#   fm_hcm_sync_code <session> <machine> <host-home> <code-root>   prints the head
#   fm_hcm_record_fields <session> <machine> <host-terminal> <host-home> <host-hometag> <host-worktree>
#   fm_hcm_record_is_machine <meta>
#   fm_hcm_record_read <meta>        machine|terminal|host_home|hometag|host_worktree
#   fm_hcm_record_host_worktree <meta>
#   fm_hcm_parse_host_record         (host record on stdin) terminal|worktree
#
# Record fields follow section 4.2 of the hc-remote-design report: backend,
# hc_session, hc_terminal=<machine>/t<n>, window=<session>:<machine>/t<n>,
# hc_machine, host_home, host_hometag, and worktree=<machine>:<host path>,
# prefixed so no local code reads it as a Mac path.
#
# Brief mapping: the Firstmate root maps to the host root where it ends at a
# path boundary. Any root text left over after mapping (for example
# <root>-old/x) is refused, never guessed. Other Mac paths (/Users, /Volumes,
# /private, /Library, /opt/homebrew) stay as written with one warning each.

FM_HCM_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_HCM_DEFAULT_MACHINE=agent-host
FM_HCM_DEFAULT_PROJECTS=bqproxyserv,cloudprovisionservice
FM_HCM_DEFAULT_HOST_HOME=/home/agent/firstmate

if ! type fm_backend_hc_env_run >/dev/null 2>&1 || ! type fm_meta_get >/dev/null 2>&1; then
  # shellcheck source=bin/fm-backend.sh
  . "$FM_HCM_LIB_DIR/fm-backend.sh"
  fm_backend_source hc
fi

fm_hcm_err() { printf 'error: %s\n' "$*" >&2; }

fm_hcm_abs_path_ok() {  # <value>
  case "$1" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *$'\n'*|*$'\r'*|*'|'*|*/../*|*/..) return 1 ;;
  esac
}

fm_hcm_project_atom_ok() {  # <value>
  case "$1" in
    ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

fm_hcm_terminal_ok() {  # <value>: a host-local terminal such as t7
  case "$1" in
    t?*) case "${1#t}" in *[!0-9a-z]*) return 1 ;; esac ;;
    *) return 1 ;;
  esac
}

fm_hcm_config_file() { printf '%s/config/hc-machines\n' "${FM_HOME:?FM_HOME is not set}"; }

# fm_hcm_entry_field <machine> <key>: the value on the machine's line. Returns
# 1 when the machine has no line.
fm_hcm_entry_field() {  # <machine> <key>
  local machine=$1 key=$2 file line tok found=0 value='' toks
  file=$(fm_hcm_config_file)
  if [ ! -e "$file" ]; then
    [ "$machine" = "$FM_HCM_DEFAULT_MACHINE" ] || return 1
    case "$key" in
      projects) printf '%s\n' "$FM_HCM_DEFAULT_PROJECTS" ;;
      host_home) printf '%s\n' "$FM_HCM_DEFAULT_HOST_HOME" ;;
    esac
    return 0
  fi
  [ -r "$file" ] || { fm_hcm_err "cannot read $file"; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    read -r -a toks <<< "$line"
    [ "${toks[0]:-}" = "machine=$machine" ] || continue
    found=1
    for tok in "${toks[@]}"; do
      case "$tok" in "$key="*) value=${tok#*=} ;; esac
    done
    break
  done < "$file"
  [ "$found" = 1 ] || return 1
  printf '%s\n' "$value"
}

fm_hcm_project_allowed() {  # <machine> <project>
  local machine=${1:-} project=${2:-} projects p parts
  fm_backend_hc_atom_valid "$machine" || { fm_hcm_err "refusing hc machine name '$machine'"; return 1; }
  fm_hcm_project_atom_ok "$project" || { fm_hcm_err "refusing project name '$project'"; return 1; }
  projects=$(fm_hcm_entry_field "$machine" projects) \
    || { fm_hcm_err "hc machine '$machine' is not in the allow-list $(fm_hcm_config_file)"; return 1; }
  IFS=, read -r -a parts <<< "$projects"
  for p in ${parts[@]+"${parts[@]}"}; do
    [ "$p" = "$project" ] && return 0
  done
  fm_hcm_err "project '$project' is not allowed on hc machine '$machine'"
  return 1
}

fm_hcm_host_home() {  # <machine>
  local machine=${1:-} home
  fm_backend_hc_atom_valid "$machine" || { fm_hcm_err "refusing hc machine name '$machine'"; return 1; }
  home=$(fm_hcm_entry_field "$machine" host_home) \
    || { fm_hcm_err "hc machine '$machine' is not in the allow-list $(fm_hcm_config_file)"; return 1; }
  [ -n "$home" ] || home=$FM_HCM_DEFAULT_HOST_HOME
  fm_hcm_abs_path_ok "$home" || { fm_hcm_err "host home '$home' for '$machine' is not an absolute path"; return 1; }
  printf '%s\n' "$home"
}

fm_hcm_map_brief() {  # <file> <mac-root> <host-root>
  local file=${1:-} mac=${2:-} host=${3:-} tmp rc=0 path
  [ -f "$file" ] || { fm_hcm_err "no brief at '$file'"; return 1; }
  mac=${mac%/}
  host=${host%/}
  case "$mac" in /?*) ;; *) fm_hcm_err "the Mac root '$mac' is not an absolute path"; return 1 ;; esac
  case "$host" in /?*) ;; *) fm_hcm_err "the host root '$host' is not an absolute path"; return 1 ;; esac
  case "$mac$host" in *[!A-Za-z0-9._/-]*) fm_hcm_err "the roots may hold only letters, digits and . _ / -"; return 1 ;; esac
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-hcm-map.XXXXXX") || return 1
  awk -v root="$mac" -v host="$host" '
    function boundary(rest,   c) {
      c = substr(rest, 1, 1)
      if (c == "") return 1
      if (c == ".") { c = substr(rest, 2, 1); return (c == "" || c == " " || c == "\t") }
      return index("/ \t\"`\047()[]<>,;:", c) > 0
    }
    {
      line = $0; out = ""
      while ((i = index(line, root)) > 0) {
        n = i + length(root) - 1
        if (boundary(substr(line, n + 1))) out = out substr(line, 1, i - 1) host
        else { out = out substr(line, 1, n); left++; if (!seen[NR]++) print "error: leftover Mac root " root " on line " NR " after mapping" > "/dev/stderr" }
        line = substr(line, n + 1)
      }
      print out line
    }
    END { exit (left ? 3 : 0) }
  ' "$file" > "$tmp" || rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f "$tmp"
    [ "$rc" -eq 3 ] || fm_hcm_err "could not map the brief"
    return 1
  fi
  grep -Eo '/(Users|Volumes|private|Library|opt/homebrew)/[^[:space:]"`'"'"'()<>,;]*' "$tmp" 2>/dev/null \
    | sed -E 's/[.:]+$//' | awk '!s[$0]++' | while IFS= read -r path; do
      printf 'warning: the brief names a Mac path the worker cannot read: %s\n' "$path" >&2
    done
  cat "$tmp"
  rm -f "$tmp"
}

# fm_hcm_exec: one `hc exec --on` call. stdin is detached unless --stdin.
fm_hcm_exec() {  # <session> <machine> <secs> [opts] -- <argv...>
  local session=${1:-} machine=${2:-} secs=${3:-} stdin=0 args=()
  [ "$#" -ge 3 ] || { fm_hcm_err "fm_hcm_exec: usage: <session> <machine> <secs> [opts] -- <argv...>"; return 1; }
  shift 3
  fm_backend_hc_atom_valid "$session" || { fm_hcm_err "refusing hc session '$session'"; return 1; }
  fm_backend_hc_atom_valid "$machine" || { fm_hcm_err "refusing hc machine name '$machine'"; return 1; }
  case "$secs" in ''|*[!0-9]*) fm_hcm_err "the exec timeout '$secs' is not a number of seconds"; return 1 ;; esac
  { [ "$secs" -ge 1 ] && [ "$secs" -le 600 ]; } || { fm_hcm_err "the exec timeout must be 1 to 600 seconds"; return 1; }
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --cwd)
        if [ "$#" -lt 2 ] || ! fm_hcm_abs_path_ok "$2"; then fm_hcm_err "--cwd needs an absolute path"; return 1; fi
        args+=(--cwd "$2"); shift 2 ;;
      --env)
        case "${2:-}" in
          [A-Za-z_]*=*) ;;
          *) fm_hcm_err "--env needs NAME=value"; return 1 ;;
        esac
        args+=(--env "$2"); shift 2 ;;
      --stdin) stdin=1; args+=(-i); shift ;;
      --) shift; break ;;
      *) fm_hcm_err "unknown exec option '$1'"; return 1 ;;
    esac
  done
  [ "$#" -gt 0 ] && [ -n "$1" ] || { fm_hcm_err "no command to run on '$machine'"; return 1; }
  if [ "$stdin" = 1 ]; then
    fm_backend_hc_env_run "$session" exec --on "$machine" --timeout "$secs" ${args[@]+"${args[@]}"} -- "$@"
  else
    fm_backend_hc_env_run "$session" exec --on "$machine" --timeout "$secs" ${args[@]+"${args[@]}"} -- "$@" </dev/null
  fi
}

fm_hcm_file_write() {  # <session> <machine> <abs path>  (body on stdin)
  local session=${1:-} machine=${2:-} path=${3:-}
  fm_backend_hc_atom_valid "$session" || { fm_hcm_err "refusing hc session '$session'"; return 1; }
  fm_backend_hc_atom_valid "$machine" || { fm_hcm_err "refusing hc machine name '$machine'"; return 1; }
  fm_hcm_abs_path_ok "$path" || { fm_hcm_err "the host path '$path' is not an absolute path"; return 1; }
  fm_backend_hc_env_run "$session" file write --on "$machine" "$path" >/dev/null
}

# fm_hcm_sync_code: put the code root's HEAD on the host. The bundle holds
# origin/main..HEAD, so it is skipped when HEAD is already on origin/main.
fm_hcm_sync_code() {  # <session> <machine> <host-home> <code-root>
  local session=${1:-} machine=${2:-} host_home=${3:-} code=${4:-} sha dir bundle='' out head size
  local max=${FM_HCM_BUNDLE_MAX_BYTES:-8388608}
  fm_hcm_abs_path_ok "$host_home" || { fm_hcm_err "the host home '$host_home' is not an absolute path"; return 1; }
  git -C "$code" rev-parse --git-dir >/dev/null 2>&1 || { fm_hcm_err "no git checkout at '$code'"; return 1; }
  git -C "$code" diff --quiet HEAD -- 2>/dev/null \
    || { fm_hcm_err "the code checkout at '$code' has uncommitted tracked changes"; return 1; }
  sha=$(git -C "$code" rev-parse HEAD) || return 1
  if git -C "$code" rev-parse --verify --quiet refs/remotes/origin/main >/dev/null \
    && [ -n "$(git -C "$code" rev-list -1 origin/main..HEAD)" ]; then
    dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-hcm-sync.XXXXXX") || return 1
    git -C "$code" bundle create "$dir/code.bundle" origin/main..HEAD >/dev/null 2>&1 \
      || { rm -rf "$dir"; fm_hcm_err "could not bundle $sha"; return 1; }
    size=$(wc -c < "$dir/code.bundle" | tr -d ' ')
    if [ "$size" -gt "$max" ]; then
      rm -rf "$dir"
      fm_hcm_err "the code bundle is too large ($size bytes, the write cap is $max)"
      return 1
    fi
    bundle="$host_home/state/code-sync/$sha.bundle"
    if ! fm_hcm_file_write "$session" "$machine" "$bundle" < "$dir/code.bundle"; then
      rm -rf "$dir"
      fm_hcm_err "could not write the code bundle to '$machine'"
      return 1
    fi
    rm -rf "$dir"
  fi
  out=$(fm_hcm_exec "$session" "$machine" 300 --cwd "$host_home" --env "FM_HOME=$host_home" -- \
    "$host_home/bin/fm-worker-host.sh" sync-code "$sha" ${bundle:+"$bundle"}) \
    || { fm_hcm_err "sync-code failed on '$machine'"; return 1; }
  head=$(printf '%s\n' "$out" | sed -n 's/^head=//p' | tail -1)
  [ "$head" = "$sha" ] || { fm_hcm_err "host '$machine' is at '${head:-unknown}', wanted $sha"; return 1; }
  printf '%s\n' "$sha"
}

fm_hcm_record_fields() {  # <session> <machine> <host-terminal> <host-home> <host-hometag> <host-worktree>
  local session=${1:-} machine=${2:-} term=${3:-} home=${4:-} tag=${5:-} wt=${6:-}
  fm_backend_hc_atom_valid "$session" || { fm_hcm_err "refusing hc session '$session'"; return 1; }
  fm_backend_hc_atom_valid "$machine" || { fm_hcm_err "refusing hc machine name '$machine'"; return 1; }
  fm_backend_hc_atom_valid "$tag" || { fm_hcm_err "refusing host home tag '$tag'"; return 1; }
  fm_hcm_terminal_ok "$term" || { fm_hcm_err "the host terminal must look like t7, without a machine"; return 1; }
  fm_hcm_abs_path_ok "$home" || { fm_hcm_err "the host home '$home' is not an absolute path"; return 1; }
  fm_hcm_abs_path_ok "$wt" || { fm_hcm_err "the host worktree '$wt' is not an absolute path"; return 1; }
  printf 'backend=hc\nhc_session=%s\nhc_terminal=%s/%s\nwindow=%s:%s/%s\nhc_machine=%s\nhost_home=%s\nhost_hometag=%s\nworktree=%s:%s\n' \
    "$session" "$machine" "$term" "$session" "$machine" "$term" "$machine" "$home" "$tag" "$machine" "$wt"
}

fm_hcm_record_is_machine() {  # <meta>
  [ "$(fm_meta_get "$1" backend)" = hc ] && [ -n "$(fm_meta_get "$1" hc_machine)" ]
}

fm_hcm_record_read() {  # <meta>
  local meta=${1:-} machine term wt session
  fm_hcm_record_is_machine "$meta" || { fm_hcm_err "'$meta' is not a machine task record"; return 1; }
  machine=$(fm_meta_get "$meta" hc_machine)
  session=$(fm_meta_get "$meta" hc_session)
  term=$(fm_meta_get "$meta" hc_terminal)
  wt=$(fm_meta_get "$meta" worktree)
  [ "${term%%/*}" = "$machine" ] || { fm_hcm_err "the record's terminal '$term' is not on machine '$machine'"; return 1; }
  [ "$(fm_meta_get "$meta" window)" = "$session:$term" ] \
    || { fm_hcm_err "the record's window does not match its session and terminal"; return 1; }
  case "$wt" in "$machine:/"*) ;; *) fm_hcm_err "the record's worktree is not prefixed with '$machine:'"; return 1 ;; esac
  printf '%s|%s|%s|%s|%s\n' "$machine" "${term#*/}" "$(fm_meta_get "$meta" host_home)" \
    "$(fm_meta_get "$meta" host_hometag)" "${wt#"$machine":}"
}

fm_hcm_record_host_worktree() {  # <meta>
  local row
  row=$(fm_hcm_record_read "$1") || return 1
  printf '%s\n' "${row##*|}"
}

fm_hcm_parse_host_record() {  # stdin: the host task record
  local line term='' wt=''
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      hc_terminal=*) term=${line#*=} ;;
      worktree=*) wt=${line#*=} ;;
    esac
  done
  fm_hcm_terminal_ok "$term" || { fm_hcm_err "the host record has no usable hc_terminal"; return 1; }
  fm_hcm_abs_path_ok "$wt" || { fm_hcm_err "the host record has no usable worktree"; return 1; }
  printf '%s|%s\n' "$term" "$wt"
}
