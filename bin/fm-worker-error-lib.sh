#!/usr/bin/env bash
# fm-worker-error-lib.sh - classify a worker pane tail as a model-API fault.
#
# Source this file; it defines functions only.
#
#   fm_worker_error_class <harness> <pane-tail-file>
#       prints one of: transport server auth rate_limit permission_wait none
#   fm_worker_error_class_text <harness> <text>
#       the same classification for text in a variable instead of a file
#   fm_worker_error_line <harness> <pane-tail-file>
#       prints the one-line detail for the class (a permission prompt adds its
#       tool and command lines); empty for none
#   fm_worker_error_signature <harness> <pane-tail-file>
#       prints the latest transport or server error or retry line with digit
#       runs folded to '#', so "attempt 2/10" and "attempt 3/10" are identical
#   fm_worker_error_repeat_count <harness> <pane-tail-file>
#       prints how many times the most repeated such line (by signature)
#       appears in the window; 0 when there is none
#
# Only the last FM_WORKER_ERROR_WINDOW (default 12) non-blank lines are read, so
# an error the worker has scrolled past does not count. The signature and repeat
# count read only the last FM_WORKER_ERROR_RECENT (default 6): a live retry loop
# keeps its lines at the bottom, while a recovered worker's old lines move up. One class wins per
# window, in this order: permission_wait, auth, rate_limit, server, transport.
# A bare retry line is transport only when nothing else matches.
# Patterns are per harness over a generic base; the fixtures in
# tests/fixtures/worker-errors/ pin them. A harness the library does not know
# gets the generic base. This library only reads; bin/fm-watch.sh owns every
# action taken on a class.

_fm_we_window() {  # <file> [lines] -> last N non-blank lines
  local n=${2:-${FM_WORKER_ERROR_WINDOW:-12}}
  case "$n" in ''|*[!0-9]*|0) n=12 ;; esac
  [ -r "$1" ] || return 0
  grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n "$n"
}

# Case-insensitive ERE for <harness> <class>, or nothing.
_fm_we_pattern() {  # <harness> <class>
  local sc="(API Error|Error|status|HTTP)[: ]+"
  case "$2" in
    auth) printf '%s' "${sc}(401|403)([^0-9]|\$)|authentication_error|Invalid API key|invalid x-api-key|Incorrect API key|Please run /login|token has expired|401 Unauthorized|403 Forbidden" ;;
    rate_limit) printf '%s' "${sc}429([^0-9]|\$)|rate_limit_error|rate limit|Too Many Requests|usage limit|quota exceeded" ;;
    server) printf '%s' "${sc}5[0-9][0-9]([^0-9]|\$)|overloaded_error|Overloaded|Internal server error|Service Unavailable|Bad Gateway|Gateway Timeout|api_error" ;;
    transport) printf '%s' "Can't reach the API server|check your internet|ENOTFOUND|ECONNRESET|ECONNREFUSED|ETIMEDOUT|EAI_AGAIN|Connection lost|Connection error|socket hang up|fetch failed|network error|stream disconnected|Unable to connect|Reconnecting\\.\\.\\." ;;
    retry) printf '%s' "Retrying in [0-9]+|attempt [0-9]+/[0-9]+|Reconnecting\\.\\.\\. [0-9]+/[0-9]+" ;;
  esac
}

# Case-sensitive ERE for a prompt the harness renders while it waits for a person.
_fm_we_permission_pattern() {  # <harness>
  case "$1" in
    pi) printf '%s' 'Permission Required' ;;
  esac
}

_fm_we_has() {  # <window-text> <ere> [-s for case-sensitive]
  [ -n "$2" ] || return 1
  if [ "${3-}" = -s ]; then
    printf '%s\n' "$1" | grep -Eq -- "$2"
  else
    printf '%s\n' "$1" | grep -Eiq -- "$2"
  fi
}

fm_worker_error_class() {  # <harness> <file>
  local harness=$1 win class re
  win=$(_fm_we_window "$2")
  [ -n "$win" ] || { printf 'none\n'; return 0; }
  re=$(_fm_we_permission_pattern "$harness")
  if _fm_we_has "$win" "$re" -s; then printf 'permission_wait\n'; return 0; fi
  for class in auth rate_limit server transport; do
    if _fm_we_has "$win" "$(_fm_we_pattern "$harness" "$class")"; then
      printf '%s\n' "$class"
      return 0
    fi
  done
  if _fm_we_has "$win" "$(_fm_we_pattern "$harness" retry)"; then
    printf 'transport\n'
    return 0
  fi
  printf 'none\n'
}

fm_worker_error_class_text() {  # <harness> <text>
  fm_worker_error_class "$1" <(printf '%s\n' "$2")
}

_fm_we_clean() {  # stdin line -> one line, no control bytes, no leading glyphs, capped
  LC_ALL=C tr -d '\000-\010\013-\037\177' \
    | sed -e 's/^[^A-Za-z0-9]*//' -e 's/[[:space:]][[:space:]]*/ /g' | cut -c1-200
}

fm_worker_error_line() {  # <harness> <file>
  local harness=$1 win class re hit
  win=$(_fm_we_window "$2")
  [ -n "$win" ] || return 0
  class=$(fm_worker_error_class "$harness" "$2")
  case "$class" in
    none) return 0 ;;
    permission_wait)
      re=$(_fm_we_permission_pattern "$harness")
      printf '%s\n' "$win" | awk -v re="$re" '
        found && n < 3 { out = out " | " $0; n++; next }
        !found && $0 ~ re { found = 1; out = $0; n = 1 }
        END { print out }' | _fm_we_clean
      return 0
      ;;
  esac
  re=$(_fm_we_pattern "$harness" "$class")
  hit=$(printf '%s\n' "$win" | grep -Ei -- "$re" | tail -n 1)
  [ -n "$hit" ] || hit=$(printf '%s\n' "$win" | grep -Ei -- "$(_fm_we_pattern "$harness" retry)" | tail -n 1)
  printf '%s\n' "$hit" | _fm_we_clean
}

_fm_we_fold() {  # stdin lines -> like _fm_we_clean, digit runs folded to '#'
  _fm_we_clean | sed 's/[0-9][0-9]*/#/g'
}

_fm_we_fault_lines() {  # <harness> <file> -> signatures, one per matching line
  local win re_t re_s re_r
  win=$(_fm_we_window "$2" "${FM_WORKER_ERROR_RECENT:-6}")
  [ -n "$win" ] || return 0
  re_t=$(_fm_we_pattern "$1" transport)
  re_s=$(_fm_we_pattern "$1" server)
  re_r=$(_fm_we_pattern "$1" retry)
  printf '%s\n' "$win" | grep -Ei -- "$re_t|$re_s|$re_r" | _fm_we_fold
}

fm_worker_error_signature() {  # <harness> <file>
  _fm_we_fault_lines "$1" "$2" | tail -n 1
}

fm_worker_error_repeat_count() {  # <harness> <file>
  local top
  top=$(_fm_we_fault_lines "$1" "$2" | sort | uniq -c | sort -rn | head -n 1 | awk '{ print $1 }')
  printf '%s\n' "${top:-0}"
}
