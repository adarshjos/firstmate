#!/usr/bin/env bash
# Behavioral coverage for bounded inactive terminal-outcome reconciliation.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RECON="$ROOT/bin/fm-inactive-reconcile.sh"
TMP_ROOT=$(fm_test_tmproot fm-inactive-reconcile)
fm_git_identity fmtest fmtest@example.invalid

make_tools() { # <world>
  local world=$1 fake
  fake="$world/fakebin"
  mkdir -p "$fake"
  # Mirrors bin/fm-crew-state.sh's one canonical line, including the source and
  # detail fields a terminal outcome must take its PR identity from.
  cat > "$fake/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'state: %s · source: %s%s\n' "${FM_FAKE_CREW_STATE:-unknown}" \
  "${FM_FAKE_CREW_SOURCE:-fake}" "${FM_FAKE_CREW_DETAIL:+ · $FM_FAKE_CREW_DETAIL}"
SH
  cat > "$fake/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) [ -z "${FM_FAKE_PANE_CMD:-}" ] || printf 'fm-%s\n' "${FM_FAKE_TASK_ID:?}" ;;
  display-message)
    case "$*" in
      *pane_tty*) ;;
      *pane_current_command*) printf '%s\n' "${FM_FAKE_PANE_CMD:-zsh}" ;;
      *) printf '%%1\n' ;;
    esac
    ;;
  capture-pane) printf 'idle\n> \n' ;;
esac
SH
  local tool
  for tool in gh gh-axi curl; do
    cat > "$fake/$tool" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$(basename "$0")" >> "${FM_FORGE_LOG:?}"
exit 97
SH
  done
  chmod +x "$fake"/*
}

make_world() { # <name>
  WORLD="$TMP_ROOT/$1"
  MAIN="$WORLD/main"
  MATE="$WORLD/mate"
  mkdir -p "$WORLD/root" "$MAIN"/{state,data,config,projects} "$MATE"/{state,data,config,projects,bin}
  : > "$MATE/AGENTS.md"
  make_tools "$WORLD"
  : > "$WORLD/forge.log"
}

bind_secondmate() { # <local|remote>
  local route=$1
  printf 'mate\n' > "$MATE/.fm-secondmate-home"
  if [ "$route" = local ]; then
    cat > "$MATE/.fm-secondmate-parent" <<EOF
schema=fm-secondmate-parent.v1
route=local
parent_home=$MAIN
EOF
  else
    cat > "$MATE/.fm-secondmate-parent" <<'EOF'
schema=fm-secondmate-parent.v1
route=remote
EOF
  fi
}

run_reconcile() { # <home> [--startup]
  local home=$1 option=${2:-}
  PATH="$WORLD/fakebin:$PATH" FM_ROOT_OVERRIDE="$WORLD/root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_INACTIVE_RECONCILE_SECS=60 FM_INACTIVE_CREW_STATE_BIN="$WORLD/fakebin/fm-crew-state.sh" \
    FM_FORGE_LOG="$WORLD/forge.log" "$RECON" scan ${option:+"$option"}
}

# The teardown-side entry point: deliver one child's terminal ledger line for a
# caller holding its meta lock.
run_report() { # <home> <child>
  local home=$1 child=$2
  PATH="$WORLD/fakebin:$PATH" FM_ROOT_OVERRIDE="$WORLD/root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_INACTIVE_CREW_STATE_BIN="$WORLD/fakebin/fm-crew-state.sh" \
    FM_FORGE_LOG="$WORLD/forge.log" "$RECON" report "$child"
}

outcome_count() { # <home> <suffix>
  find "$1/state/terminal-outcomes" -type f -name "*.$2" 2>/dev/null | wc -l | tr -d ' '
}

# Local readiness is recorded by the real ledger pass while it owns metadata.
test_local_done_head_is_pinned_before_parent_delivery() {
  local project worker sha
  make_world local-done-head
  bind_secondmate local
  project="$MATE/projects/local"
  worker="$WORLD/worker"
  fm_git_worktree "$project" "$worker" fm/child
  git -C "$worker" commit -q --allow-empty -m approved
  sha=$(git -C "$worker" rev-parse HEAD)
  fm_write_meta "$MATE/state/child.meta" \
    "window=firstmate:fm-child" "worktree=$worker" "project=$project" \
    'harness=codex' 'kind=ship' 'mode=local-only' 'yolo=off' 'spawn_gen=local-one'
  printf 'done: approved local work\n' > "$MATE/state/child.status"
  FM_FAKE_CREW_STATE=busy run_reconcile "$MATE"
  [ "$(sed -n 's/^local_done_head=//p' "$MATE/state/child.meta")" = "$sha" ] \
    || fail 'the ledger scan did not pin the local done head'
  [ "$(outcome_count "$MATE" reported)" = 1 ] || fail 'local done report was not delivered'
  grep -Fq 'child child done: approved local work' "$MAIN/state/mate.status" \
    || fail 'the parent did not receive the local done report'
  run_report "$MATE" child || fail 'repeated locked report failed'
  [ "$(outcome_count "$MATE" reported)" = 1 ] || fail 'the same done report was delivered twice'
  git -C "$worker" commit -q --allow-empty -m later
  printf 'done: later local work\n' >> "$MATE/state/child.status"
  FM_FAKE_CREW_STATE=busy run_reconcile "$MATE"
  [ "$(sed -n 's/^local_done_head=//p' "$MATE/state/child.meta")" = "$sha" ] \
    || fail 'a later head replaced the first readiness pin'
  [ "$(outcome_count "$MATE" reported)" = 1 ] || fail 'an unapproved later head was reported'
  pass 'inactive reconciliation pins local readiness under its existing lock before one parent delivery'
}

test_local_done_head_is_pinned_before_parent_delivery

echo "all inactive reconciliation tests passed"
