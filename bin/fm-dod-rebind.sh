#!/usr/bin/env bash
# Carry a local-only task's recorded done head onto its rebased branch head.
# The task's local_done_head= pin moves only when bin/fm-dod-lib.sh's
# fm_head_bind reports the branch tip patch-equal to the pinned head, the tip
# fast-forwards the default branch, and the pinned head is not an ancestor of
# the tip (an advanced branch is revised work, not a rebase). The old pin is
# kept as local_done_head_superseded=. Any other head refuses and changes
# nothing, so revised work still needs a new readiness report and approval.
# The rewrite runs under the task's control and meta locks and replaces the
# record in one publish; never edit a pin by hand.
#
# Standalone, it then reruns readiness against the worker copy and restores the
# old record when readiness refuses. bin/fm-merge-local.sh calls it with
# --merge-locked while it holds those locks; that call skips readiness because
# landing re-checks the head itself.
# tests/fm-merge-local.test.sh covers the carry-over and its refusals.
# Usage: fm-dod-rebind.sh <task-id> [--base <branch>] [--merge-locked]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-tangle-lib.sh
. "$SCRIPT_DIR/fm-tangle-lib.sh"

usage() {
  echo "usage: fm-dod-rebind.sh <task-id> [--base <branch>] [--merge-locked]" >&2
  exit 2
}

[ "$#" -ge 1 ] || usage
ID=$1
shift
fm_pr_task_id_valid "$ID" || { echo "error: invalid task id" >&2; exit 2; }
BASE_BRANCH=
LOCKED=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --base) [ "$#" -ge 2 ] || usage; BASE_BRANCH=$2; shift 2 ;;
    --merge-locked) LOCKED=1; shift ;;
    *) usage ;;
  esac
done

META="$STATE/$ID.meta"
[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }

CONTROL_LOCK=
META_LOCK=
saved=
staged=
rebind_cleanup() {
  rm -f -- ${saved:+"$saved"} ${staged:+"$staged"}
  [ -z "$META_LOCK" ] || fm_lock_release "$META_LOCK" || true
  [ -z "$CONTROL_LOCK" ] || fm_lock_release "$CONTROL_LOCK" || true
}
trap rebind_cleanup EXIT
if [ "$LOCKED" = 0 ]; then
  CONTROL_LOCK="$STATE/.control-$ID.lock"
  fm_lock_acquire_wait "$CONTROL_LOCK"
  META_LOCK=$(fm_meta_lock_path "$META")
  fm_lock_acquire_wait "$META_LOCK"
fi

PROJ=$(fm_dod_meta_value "$META" project)
MODE=$(fm_dod_meta_value "$META" mode)
BRANCH=$(fm_dod_meta_value "$META" branch)
[ -n "$BRANCH" ] || BRANCH="fm/$ID"
[ "$MODE" = local-only ] || { echo "error: task $ID is mode=$MODE, not local-only" >&2; exit 1; }
git check-ref-format --branch "$BRANCH" >/dev/null 2>&1 || { echo "error: task $ID has an invalid recorded ship branch '$BRANCH'" >&2; exit 1; }
OLD=$(fm_dod_local_done_head "$META") || {
  echo "error: missing or malformed local done head for task $ID; report readiness first" >&2
  exit 1
}
NEW=$(git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BRANCH^{commit}") || {
  echo "error: branch $BRANCH does not resolve in $PROJ" >&2
  exit 1
}
[ -n "$BASE_BRANCH" ] || BASE_BRANCH=$(fm_default_branch "$PROJ") || {
  echo "error: cannot determine default branch for $PROJ" >&2
  exit 1
}

carried=0
if [ "$NEW" != "$OLD" ]; then
  verdict=$(fm_head_bind "$PROJ" "$OLD" "$NEW" "$BASE_BRANCH") || verdict=changed
  if [ "$verdict" != patch-equal ] || git -C "$PROJ" merge-base --is-ancestor "$OLD" "$NEW"; then
    echo "REFUSED: $BRANCH is not a clean rebase of the approved head onto $BASE_BRANCH; revised work needs a new readiness report and approval." >&2
    exit 1
  fi
  saved=$(mktemp "$STATE/.rebind-saved-$ID.XXXXXX")
  staged=$(mktemp "$STATE/.rebind-$ID.XXXXXX")
  cp "$META" "$saved"
  { grep -v '^local_done_head=' "$saved" || true
    printf 'local_done_head_superseded=%s\nlocal_done_head=%s\n' "$OLD" "$NEW"
  } > "$staged"
  fm_backlog_record_publish "$staged" "$META" 'local readiness metadata' "$STATE" || {
    echo "error: could not record the rebound head: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
  carried=1
fi

if [ "$LOCKED" = 0 ]; then
  WT=$(fm_dod_meta_value "$META" worktree)
  line="done [at=${FM_NOW:-$(date +%s)}]: ready in branch $BRANCH"
  if ! reason=$(fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" "$line" "$STATE" "$ID" "$META" meta-locked); then
    if [ "$carried" = 1 ]; then
      cp "$saved" "$staged"
      fm_backlog_record_publish "$staged" "$META" 'local readiness metadata' "$STATE" || {
        echo "error: could not restore the previous local done head; task $ID still pins $NEW (superseded $OLD) and needs review: $FM_BACKLOG_TRANSITION_ERROR" >&2
      }
    fi
    echo "REFUSED: readiness failed for the rebound head: $reason" >&2
    exit 1
  fi
fi

if [ "$carried" = 1 ]; then
  echo "rebound $ID: $OLD -> $NEW"
else
  echo "$ID already pins $NEW"
fi
