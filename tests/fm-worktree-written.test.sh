#!/usr/bin/env bash
# crew_worktree_written_after_epoch: a task worktree counts as written when a
# file in it is newer than an epoch cutoff. The cutoff moves around the file's
# real write time, so no test sets a file time, and it runs on BSD and GNU find.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-worktree-written)

test_cutoff_decides() {
  local state wt now
  state="$TMP_ROOT/state"; wt="$TMP_ROOT/wt"
  mkdir -p "$state" "$wt/src" "$wt/.git"
  printf 'x\n' > "$wt/src/a.c"
  printf 'x\n' > "$wt/.git/churn"
  printf 'kind=ship\nworktree=%s\n' "$wt" > "$state/a.meta"
  now=$(date +%s)
  crew_worktree_written_after_epoch a "$state" $((now - 3600)) || fail 'a file written seconds ago was not newer than an hour ago'
  ! crew_worktree_written_after_epoch a "$state" $((now + 3600)) || fail 'a file written now was newer than an hour from now'
  rm "$wt/src/a.c"
  ! crew_worktree_written_after_epoch a "$state" $((now - 3600)) || fail 'a write under .git counted as progress'
  pass 'the epoch cutoff separates a fresh write from an old one, and .git churn never counts'
}

test_no_evidence_without_a_task_worktree() {
  local state wt now
  state="$TMP_ROOT/state-none"; wt="$TMP_ROOT/wt-mate"
  mkdir -p "$state" "$wt"
  : > "$wt/.fm-secondmate-home"
  now=$(date +%s)
  printf 'kind=ship\n' > "$state/nowt.meta"
  printf 'kind=ship\nworktree=%s\n' "$TMP_ROOT/gone" > "$state/gone.meta"
  printf 'kind=secondmate\nworktree=%s\n' "$wt" > "$state/mate.meta"
  printf 'kind=ship\nworktree=%s\n' "$wt" > "$state/home.meta"
  local id
  for id in nowt gone mate home; do
    ! crew_worktree_written_after_epoch "$id" "$state" $((now - 3600)) || fail "$id reported write evidence"
  done
  pass 'no recorded worktree, a missing one, or a secondmate home gives no evidence'
}

fm_test_run test_cutoff_decides test_no_evidence_without_a_task_worktree
