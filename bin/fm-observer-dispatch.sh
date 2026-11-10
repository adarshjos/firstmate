#!/usr/bin/env bash
# fm-observer-dispatch.sh - file the daily brain observer scout task when the brain gate passes.
#
# Usage: fm-observer-dispatch.sh
#        fm-observer-dispatch.sh --help
#
# Run once a day from launchd (docs/examples/observer-dispatch/ holds the plist
# template; installing it is the operator's call). The optional `brain-v2`
# command owns the gate: `brain-v2 observe` exits 0 only when one scorer has
# enough failures over enough graded runs, and exits 1 until then.
#
# Gate closed: nothing is filed and the script exits 0.
# Gate open: it files ONE scout task through bin/fm-tasks-axi.sh, tagged
# `tag: brain-proposal` in its body, and writes the scout's brief with
# bin/fm-brief.sh --scout, filled for the brain-observer skill. It never
# spawns a worker. The queued task is dispatched by the normal supervision
# flow when firstmate re-evaluates queued work.
#
# Limits, so a bad day cannot flood the backlog:
#   - one observer task a day (state/observer-dispatch.last holds the last day);
#   - at most 3 proposals a day. A proposal is a tagged non-scout task created
#     today, in any state; the brief tells the scout how many of the 3 remain,
#     and with none left the script files nothing.
#
# Exit codes: 0 gate closed, capped, already done today, filed, or brain-v2
# absent; 1 unexpected gate exit, tasks-axi missing from PATH, a failed cap check
# (the message keeps the first stderr line of the failed list call), or a filing
# failure (a failed filing is rolled back, so the next run retries).
#
# launchd starts with a short PATH. The plist template's __NODE_BIN__ placeholder
# must hold the directory of `command -v tasks-axi`; docs/configuration.md has the
# command that fills it.
#
# Environment:
#   FM_HOME                  firstmate home (default: the code root)
#   FM_OBSERVER_BRAIN        gate command (default brain-v2)
#   FM_OBSERVER_REPO         repo name the scout works on (default dotfiles-live)
#   FM_OBSERVER_TODAY        YYYY-MM-DD, replaces the local date (tests)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  "") ;;
  *) echo "error: fm-observer-dispatch.sh takes no arguments" >&2; exit 2 ;;
esac

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
export FM_HOME
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
BRAIN="${FM_OBSERVER_BRAIN:-brain-v2}"
REPO="${FM_OBSERVER_REPO:-dotfiles-live}"
TODAY="${FM_OBSERVER_TODAY:-$(date +%F)}"
MAX_PROPOSALS=3
LEDGER="$STATE/observer-dispatch.last"
TAG='tag: brain-proposal'

if ! command -v "$BRAIN" >/dev/null 2>&1; then
  echo "observer-dispatch: $BRAIN is not on PATH; nothing to do" >&2
  exit 0
fi

if [ -f "$LEDGER" ] && [ "$(cat "$LEDGER")" = "$TODAY" ]; then
  exit 0
fi

"$BRAIN" observe >/dev/null 2>&1
gate=$?
case "$gate" in
  0) ;;
  1) exit 0 ;;
  *) echo "observer-dispatch: $BRAIN observe gate failed with exit $gate" >&2; exit 1 ;;
esac

if ! command -v tasks-axi >/dev/null 2>&1; then
  echo "observer-dispatch: tasks-axi is not on PATH; set the __NODE_BIN__ placeholder in the launchd plist to the directory of \`command -v tasks-axi\` (see docs/configuration.md)" >&2
  exit 1
fi

# The default list omits done tasks, so count them in a second pass.
count_proposals() {
  local state_args out total=0 n errf reason
  errf=$(mktemp) || return 1
  for state_args in "" "--state done"; do
    # shellcheck disable=SC2086
    out=$("$SCRIPT_DIR/fm-tasks-axi.sh" list $state_args --fields body,created 2>"$errf") || {
      reason=$(head -n 1 "$errf")
      rm -f "$errf"
      echo "observer-dispatch: could not list tasks to check the daily cap${reason:+: $reason}" >&2
      return 1
    }
    n=$(printf '%s\n' "$out" | awk -F, -v tag="$TAG" -v day="$TODAY" \
      'index($0, tag) && $3 != "scout" && $NF == day { n++ } END { print n + 0 }')
    total=$((total + n))
  done
  rm -f "$errf"
  printf '%s\n' "$total"
}

proposals=$(count_proposals) || exit 1
remaining=$((MAX_PROPOSALS - proposals))
if [ "$remaining" -le 0 ]; then
  exit 0
fi

ID="brain-observer-${TODAY//-/}"
if [ "$remaining" -eq 1 ]; then noun=proposal; else noun=proposals; fi

# A brief already on disk means an earlier run filed today's task and lost its ledger.
if [ -e "$DATA/$ID" ]; then
  mkdir -p "$STATE" && printf '%s\n' "$TODAY" > "$LEDGER"
  exit 0
fi

"$SCRIPT_DIR/fm-tasks-axi.sh" add "$ID" "brain observer scout for $TODAY" \
  --kind scout --repo "$REPO" --body "$TAG; daily brain observer scout, gate passed $TODAY" >/dev/null || {
  echo "observer-dispatch: could not file $ID" >&2
  exit 1
}

rollback() {
  "$SCRIPT_DIR/fm-tasks-axi.sh" rm "$ID" >/dev/null 2>&1 || true
  rm -rf "${DATA:?}/$ID"
  echo "observer-dispatch: $1; rolled back $ID" >&2
  exit 1
}

"$SCRIPT_DIR/fm-brief.sh" "$ID" "$REPO" --scout >/dev/null || rollback "could not scaffold the brief"
BRIEF="$DATA/$ID/brief.md"

INTENT="Design call B5 queues the brain observer's proposals as backlog tasks tagged brain-proposal, at most 3 a day, and landing still needs the captain's approval. The daily gate passed on $TODAY: \`$BRAIN observe\` found a scorer with enough failures over enough graded runs. Run the brain-observer skill on that evidence."
SPEC="Load the brain-observer skill and follow it. Run \`$BRAIN observe\` for the evidence pack and write the report to $DATA/$ID/report.md.
File at most $remaining $noun today ($remaining of $MAX_PROPOSALS remain). File each with: FM_HOME=$FM_HOME $SCRIPT_DIR/fm-tasks-axi.sh add <id> \"<title>\" --kind ship --repo $REPO --body \"$TAG; <run ids and target scorer>\"
File a proposal only when the report has a lesson. Never start, spawn or dispatch a proposal, and never edit the factory tree."

filled=$(
  INTENT="$INTENT" SPEC="$SPEC" awk '
    $0 == "{TASK}" { print ENVIRON["INTENT"]; next }
    $0 == "{FIRSTMATE_SPEC}" { print ENVIRON["SPEC"]; next }
    { print }
  ' "$BRIEF"
) || rollback "could not fill the brief"
case "$filled" in
  *"{TASK}"*|*"{FIRSTMATE_SPEC}"*) rollback "brief placeholders were not filled" ;;
esac
printf '%s\n' "$filled" > "$BRIEF" || rollback "could not write the brief"

mkdir -p "$STATE" || rollback "could not create the state directory"
printf '%s\n' "$TODAY" > "$LEDGER" || rollback "could not record the dispatch day"
echo "observer-dispatch: filed $ID ($remaining $noun left today)"
