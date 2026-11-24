#!/usr/bin/env bash
# fm-status-ingest-lib.sh - shared status-stream ingest for the adapters that
# mirror another machine's status lines into a parent state/<id>.status.
# Sourced by bin/fm-procevent-remote-reply.sh and bin/fm-procevent-hc-machine.sh.
#
# Needs fm-classify-lib.sh sourced first only for callers that stamp their own
# notes. Every function here is pure file work: no locking (callers hold their
# own ingest lock), no cursor state, no transport.
#
#   fm_status_ingest_normalize <source> <destination>
#       NUL and every other C0 control except tab and newline, plus DEL,
#       become '?'. Printable ASCII and high bytes pass through, so UTF-8 notes
#       mirror exactly. Newlines stay framing.
#   fm_status_ingest_append_once <status-file> <line>
#       Exact-byte append suppression for adapter-authored lines. Returns 0
#       appended, 1 already present, 2 the write failed.
#   fm_status_ingest_stage <source> <rewritten> <source-record> <status> <status-additions> <source-additions>
#       Stage additions by exact normalized source line. Blank lines and lines
#       already in <source-record> are skipped. <rewritten> holds the same lines
#       after pointer rewriting, one per source line.
#   fm_status_ingest_apply <source> <rewritten> <source-record> <status> <staging-dir>
#       Stage, append status additions first and source identities second
#       (the reverse order could record a line the parent never received),
#       then print the number of status lines appended. Returns 1 on any
#       failure.
#
# The source record outlives the cursor and the adapter because the parent
# status stream it describes does.

fm_status_ingest_normalize() { # <source> <destination>
  LC_ALL=C tr '\000-\010\013-\037\177' '?' < "$1" > "$2"
}

fm_status_ingest_append_once() { # <status-file> <line>
  grep -Fqx -- "$2" "$1" 2>/dev/null && return 1
  printf '%s\n' "$2" >> "$1" || return 2
  return 0
}

fm_status_ingest_stage() { # <source> <rewritten> <source-record> <status> <status-additions> <source-additions>
  LC_ALL=C awk \
    -v rewritten_file="$2" \
    -v source_record="$3" \
    -v status_file="$4" \
    -v status_additions="$5" \
    -v source_additions="$6" '
    BEGIN {
      printf "%s", "" > status_additions
      printf "%s", "" > source_additions
      while ((getline line < source_record) > 0) mirrored[line] = 1
      close(source_record)
      while ((getline line < status_file) > 0) present[line] = 1
      close(status_file)
    }
    {
      source = $0
      read_result = getline rewritten < rewritten_file
      if (read_result <= 0) {
        failed = 1
        exit 1
      }
      if (source == "" || (source in mirrored)) next
      mirrored[source] = 1
      print source > source_additions
      if (!(rewritten in present)) {
        present[rewritten] = 1
        print rewritten > status_additions
      }
    }
    END {
      if (!failed && (getline extra < rewritten_file) > 0) failed = 1
      close(rewritten_file)
      if (close(status_additions) != 0) failed = 1
      if (close(source_additions) != 0) failed = 1
      if (failed) exit 1
    }
  ' "$1"
}

fm_status_ingest_apply() { # <source> <rewritten> <source-record> <status> <staging-dir>
  local status_additions="$5/status-additions" source_additions="$5/source-additions"
  : > "$status_additions" && : > "$source_additions" || return 1
  fm_status_ingest_stage "$1" "$2" "$3" "$4" "$status_additions" "$source_additions" || return 1
  cat "$status_additions" >> "$4" || return 1
  LC_ALL=C awk 'END { print NR + 0 }' "$status_additions" || return 1
  cat "$source_additions" >> "$3" || return 1
}
