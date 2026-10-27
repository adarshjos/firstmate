#!/usr/bin/env bash
# Find live tasks that overlap a pattern, so a new task is not spawned for work a crew already owns.
# Usage: fm-task-find.sh [--exclude <task-id>] <pattern>...
#   Each pattern is a case-insensitive extended regex (for example a Jira key such as DTBDCEO-3502,
#   a branch name, or a repo name). A live task matches when a pattern appears in its task id, its
#   state/<id>.meta (branch, project, worktree, base branch), or its data/<id>/brief.md.
#   --exclude skips one task id, normally the id of the task being created.
# Output: one tab-separated line per matching task: <id> <kind> <branch> <project> <matched-in>.
# Exit: 0 when at least one live task matches, 1 when none does, 2 on bad usage.
# Read-only: it never writes state, never starts a server and never contacts a backend.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

EXCLUDE=
PATTERNS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --exclude)
      [ $# -ge 2 ] || { echo "error: --exclude requires a task id" >&2; exit 2; }
      EXCLUDE=$2; shift 2 ;;
    --exclude=*) EXCLUDE=${1#--exclude=}; shift ;;
    -h|--help) sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --*) echo "error: unknown option $1" >&2; exit 2 ;;
    *) PATTERNS+=("$1"); shift ;;
  esac
done
[ "${#PATTERNS[@]}" -gt 0 ] || { echo "usage: fm-task-find.sh [--exclude <task-id>] <pattern>..." >&2; exit 2; }

# meta_value <file> <key>: the first KEY=value line's value, empty when absent.
meta_value() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1
}

found=1
for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] || continue
  id=$(basename "$meta" .meta)
  [ "$id" != "$EXCLUDE" ] || continue
  kind=$(meta_value "$meta" kind)
  branch=$(meta_value "$meta" branch)
  project=$(meta_value "$meta" project)
  brief="$DATA/$id/brief.md"
  where=
  for pat in "${PATTERNS[@]}"; do
    if printf '%s' "$id" | grep -Eiq -- "$pat"; then
      where="id"
    elif grep -Eiq -- "$pat" "$meta" 2>/dev/null; then
      where="meta"
    elif [ -f "$brief" ] && grep -Eiq -- "$pat" "$brief" 2>/dev/null; then
      where="brief"
    fi
    [ -z "$where" ] || break
  done
  [ -n "$where" ] || continue
  printf '%s\t%s\t%s\t%s\t%s\n' "$id" "${kind:--}" "${branch:--}" "${project:--}" "$where"
  found=0
done
exit "$found"
