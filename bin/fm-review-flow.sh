#!/usr/bin/env bash
# fm-review-flow.sh - the pre-ready review loop of a ship task as one command.
#
# Usage:
#   fm-review-flow.sh [--wait <secs>] [--test-cmd <command>] <task-id> <base-branch>
#
# Run it from the root of the task's worktree; the review scripts need a clean
# tree. It runs the stages below in order and writes one record per stage to
# data/<task-id>/review-flow/<stage>.json, so a rerun resumes where the last run
# stopped and repeats nothing finished on the same head. The landing gate reads
# these records, so a record is the contract. A record holds stage, status,
# detail, head, at (epoch seconds), plus stage-specific keys.
# Status is pass, fail, waiting, skipped, or skipped-gateway-down.
#
# Stages:
#   simplify   Needs a model agent, so the script never runs it. It prints the
#              instruction for the worker and waits for data/<id>/review-flow/
#              simplify.done, a file the worker writes with one line saying what
#              the simplifier changed. The first line becomes the record's detail.
#              A diff from the base that changes fewer lines (added plus deleted)
#              than review.simplify_min_lines (default 60, 0 always runs it)
#              records skipped and the flow continues.
#   tests      Iteration run: only the tests that map to the files the diff
#              changes. tests/<x>.test.sh maps to itself and bin/<x>.sh to
#              tests/<x>.test.sh, when that file exists. review.test_map in the
#              policy overrides the convention: each key is a path pattern (a
#              trailing / is a directory prefix, anything else a glob) and its
#              value lists the test files for a matching changed path, an empty
#              list meaning none. Each mapped file runs as `bash <file>` from the
#              worktree root; output goes to review-flow/tests.log. A file that
#              sets file times (touch -t/-d/-r, utime, fm_touch_epoch), or whose
#              sourced helper does, never runs: the home forbids backdating
#              files. The record's skipped_files key and the ready line name
#              it. No runnable mapped file skips the stage. The stage also
#              resolves the declared test command (--test-cmd, else
#              fm_test_command in bin/fm-land-gate-lib.sh) and fails when there
#              is none, so a missing command surfaces early. A pass holds until
#              the head changes.
#   pr-agent   Round 1 runs the review script (data/pr-agent/review.sh <id> <base>
#              both). When a finding names a path under a safety path (bin/ is
#              always one, review.safety_paths adds more), the script prints
#              those findings and waits for the worker to commit a fix. Then it
#              runs the next round. At most review.pr_agent_max_rounds rounds run
#              (default 2), and a finding still open at the cap is left for the
#              worker to answer in pr-agent-responses.md, one `skip <path>:
#              <reason>` line per path (the record's open_paths key lists them).
#              A finding is a path named in the review's security-concerns or
#              recommended-focus-areas section or in an improve `### <path>`
#              heading. The record keeps rounds (finished rounds) and, while
#              waiting, reviewed_head. A pass or gateway skip recorded on an
#              older head runs the next round on the new head until the cap.
#   pi-review  Runs data/pr-agent/review-pi.sh <id> <base> only when the diff
#              from the base touches review.high_risk_paths (default: the safety
#              paths). Otherwise the stage is skipped. It then waits until
#              data/pr-agent/check-pi-review.sh <id> exits 0, that is, until the
#              worker has answered each finding in pi-review.md. A head change
#              reruns the review.
#   full-tests Runs the declared test command once, after the reviews and before
#              the final record. Output goes to review-flow/full-tests.log. A pass
#              holds until the head changes. The flow cannot filter the command, so
#              a command that walks every test must skip files that set file times.
#   final      Writes final.json with ready_line, the text the ready `done:` line
#              needs ("simplifier: ...; PR-Agent: <n> rounds ...").
#
# A review script whose output classifies as a model-API fault (server,
# transport or rate_limit in bin/fm-worker-error-lib.sh) or names llm-token
# records skipped-gateway-down for that stage and the flow continues. Any other
# failure records fail and stops.
#
# Policy: `fm-pipeline-policy.sh query review` over config/crew-dispatch.json.
# No policy file, or one without a review section, gives the defaults. A file
# that fails validation stops the flow with exit 2.
#
# --wait <secs> polls up to that long for the simplify marker or the fix commit.
# The default 0 checks once and exits 3, because a worker cannot wait inside one
# foreground command for work it must do itself; run the command again after
# the work is done. Poll interval: FM_REVIEW_POLL_SECS (default 5).
#
# Environment: FM_HOME, FM_DATA_OVERRIDE, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE
# resolve the home like the other bin/ scripts. With FM_TEST_SEAM=1,
# FM_REVIEW_SH, FM_REVIEW_PI_SH and FM_REVIEW_PI_CHECK_SH replace the review
# scripts and the Pi answer check.
#
# Exit: 0 every stage finished; 1 a stage failed; 2 usage error or invalid
# policy; 3 waiting for the worker.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
export FM_HOME
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
POLICY_BIN="$SCRIPT_DIR/fm-pipeline-policy.sh"
REVIEW_SH="$DATA/pr-agent/review.sh"
PI_SH="$DATA/pr-agent/review-pi.sh"
PI_CHECK_SH="$DATA/pr-agent/check-pi-review.sh"
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  [ -z "${FM_REVIEW_SH:-}" ] || REVIEW_SH=$FM_REVIEW_SH
  [ -z "${FM_REVIEW_PI_SH:-}" ] || PI_SH=$FM_REVIEW_PI_SH
  [ -z "${FM_REVIEW_PI_CHECK_SH:-}" ] || PI_CHECK_SH=$FM_REVIEW_PI_CHECK_SH
fi
# shellcheck source=bin/fm-worker-error-lib.sh
. "$SCRIPT_DIR/fm-worker-error-lib.sh"
# shellcheck source=bin/fm-land-gate-lib.sh
. "$SCRIPT_DIR/fm-land-gate-lib.sh"
POLL="${FM_REVIEW_POLL_SECS:-5}"

usage() {
  sed -n '/^# Usage:/,/^#$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die_usage() {
  printf 'fm-review-flow: %s\n' "$1" >&2
  usage >&2
  exit 2
}

say() { printf 'fm-review-flow: %s\n' "$*"; }

die() { printf 'fm-review-flow: %s\n' "$1" >&2; exit 2; }

WAIT=0
TEST_CMD=''
ID=''
BASE=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --wait)
      [ "$#" -ge 2 ] || die_usage "--wait needs a number of seconds"
      case "$2" in ''|*[!0-9]*) die_usage "--wait takes whole seconds" ;; esac
      WAIT=$2
      shift 2
      ;;
    --test-cmd)
      [ "$#" -ge 2 ] || die_usage "--test-cmd needs a command"
      TEST_CMD=$2
      shift 2
      ;;
    -*) die_usage "unknown option $1" ;;
    *)
      if [ -z "$ID" ]; then ID=$1
      elif [ -z "$BASE" ]; then BASE=$1
      else die_usage "unexpected argument $1"
      fi
      shift
      ;;
  esac
done
[ -n "$ID" ] && [ -n "$BASE" ] || die_usage "need a task id and a base branch"
case "$ID" in *[!A-Za-z0-9._-]*) die_usage "invalid task id $ID" ;; esac
case "$POLL" in ''|*[!0-9]*|0) POLL=5 ;; esac
command -v jq > /dev/null 2>&1 || die "jq is required"

ROOT=$(git rev-parse --show-toplevel 2> /dev/null) || die "run this inside the task worktree"
cd "$ROOT" || exit 2
if git rev-parse --verify --quiet "refs/heads/$BASE" > /dev/null; then
  BASE_REF="refs/heads/$BASE"
elif git rev-parse --verify --quiet "refs/remotes/origin/$BASE" > /dev/null; then
  BASE_REF="refs/remotes/origin/$BASE"
else
  die "neither local branch '$BASE' nor origin/$BASE exists"
fi

TASK_DATA="$DATA/$ID"
FLOW_DIR="$TASK_DATA/review-flow"
mkdir -p "$FLOW_DIR" || exit 2
MARKER="$FLOW_DIR/simplify.done"

RERUN=$(printf '%q ' bash "$SCRIPT_DIR/fm-review-flow.sh")
[ -z "$TEST_CMD" ] || RERUN="$RERUN$(printf '%q %q ' --test-cmd "$TEST_CMD")"
RERUN="$RERUN$(printf '%q %q' "$ID" "$BASE")"

head_sha() { git rev-parse HEAD; }

changed_paths() { git diff --name-only --no-renames "$BASE_REF"...HEAD; }

bullet_list() { printf '%s\n' "$1" | sed 's/^/  - /'; }

now() {
  local t=${FM_NOW:-}
  case "$t" in ''|*[!0-9]*) t=$(date +%s) ;; esac
  printf '%s' "$t"
}

# write_record <stage> <status> <detail> [<extra-json-object>]
write_record() {
  local stage=$1 status=$2 detail=$3 extra=${4:-'{}'} tmp
  detail=$(printf '%s' "$detail" | tr '\n\r' '  ')
  tmp=$(mktemp "$FLOW_DIR/.$stage.XXXXXX") || { say "cannot write the $stage record"; exit 1; }
  if jq -n --arg stage "$stage" --arg status "$status" --arg detail "$detail" \
    --arg head "$(head_sha)" --argjson at "$(now)" --argjson extra "$extra" \
    '{stage: $stage, status: $status, detail: $detail, head: $head, at: $at} + $extra' > "$tmp"; then
    mv "$tmp" "$FLOW_DIR/$stage.json"
  else
    rm -f "$tmp"
    say "cannot write the $stage record"
    exit 1
  fi
  say "$stage $status - $detail"
}

rec_get() {  # <stage> <key>
  jq -r --arg k "$2" '.[$k] // empty' "$FLOW_DIR/$1.json" 2> /dev/null
}

# wait_until <secs> <command...>: true as soon as the command succeeds, polling.
wait_until() {
  local limit=$1 waited=0
  shift
  while ! "$@"; do
    [ "$waited" -lt "$limit" ] || return 1
    sleep "$POLL"
    waited=$((waited + POLL))
  done
  return 0
}

gateway_down() {  # <text>
  case $(fm_worker_error_class_text review "$1") in server|transport|rate_limit) return 0 ;; esac
  printf '%s' "$1" | grep -Fiq 'llm-token'
}

# --- policy ------------------------------------------------------------------

MAX_ROUNDS=2
SIMPLIFY_MIN_LINES=60
SAFETY_PATHS=''
HIGH_RISK_PATHS=''
TEST_MAP=''

load_policy() {
  local file="$CONFIG/crew-dispatch.json" out rc extra='' tab kind a b
  if [ -f "$file" ]; then
    out=$(bash "$POLICY_BIN" query review --file "$file" 2> "$FLOW_DIR/.policy.err") && rc=0 || rc=$?
    case "$rc" in
      0)
        tab=$(printf '\t')
        while IFS="$tab" read -r kind a b; do
          case "$kind" in
            R) MAX_ROUNDS=$a ;;
            L) SIMPLIFY_MIN_LINES=$a ;;
            S) extra="$extra$a"$'\n' ;;
            M) TEST_MAP="$TEST_MAP$a$tab$b"$'\n' ;;
            H) HIGH_RISK_PATHS="$HIGH_RISK_PATHS$a"$'\n' ;;
          esac
        done <<EOF
$(printf '%s' "$out" | jq -r '"R\t\(.pr_agent_max_rounds // 2)",
  "L\t\(.simplify_min_lines // 60)",
  ((.safety_paths // [])[] | "S\t\(.)"),
  ((.test_map // {}) | to_entries[] | "M\t\(.key)\t\(.value | join(" "))"),
  ((.high_risk_paths // [])[] | "H\t\(.)")')
EOF
        ;;
      1) ;;
      *) cat "$FLOW_DIR/.policy.err" >&2; rm -f "$FLOW_DIR/.policy.err"; exit 2 ;;
    esac
    rm -f "$FLOW_DIR/.policy.err"
  fi
  SAFETY_PATHS=$(printf 'bin/\n%s\n' "$extra" | awk 'NF && !seen[$0]++')
  [ -n "$HIGH_RISK_PATHS" ] || HIGH_RISK_PATHS=$SAFETY_PATHS
}

# path_matches <path> <newline-separated patterns>: a pattern ending in / is a
# directory prefix, any other pattern is a glob.
path_matches() {
  local p=${1#./} pat
  while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    case "$pat" in
      */) case "$p" in "$pat"*) return 0 ;; esac ;;
      *)
        # shellcheck disable=SC2254  # the pattern is a deliberate glob
        case "$p" in $pat) return 0 ;; esac
        ;;
    esac
  done <<EOF
$2
EOF
  return 1
}

# --- findings ----------------------------------------------------------------

review_finding_text() {
  [ -f "$TASK_DATA/pr-agent-review.md" ] || return 0
  awk '
    /^### / { insec = 0 }
    /^### .*(Security concerns|Recommended focus areas)/ { insec = 1; next }
    insec { print }
  ' "$TASK_DATA/pr-agent-review.md"
}

finding_paths() {
  {
    review_finding_text \
      | sed -E 's#\(https?:[^)]*\)##g; s#https?://[^[:space:])]*##g' \
      | grep -Eo '[A-Za-z0-9_.@-]+(/[A-Za-z0-9_.@-]+)+' || true
    if [ -f "$TASK_DATA/pr-agent-improve.md" ]; then
      awk '/^### / { p = $0; sub(/^### /, "", p); sub(/ \[[^]]*\]$/, "", p); print p }' "$TASK_DATA/pr-agent-improve.md"
    fi
  } | sed 's#^\./##' | awk 'NF && !seen[$0]++'
}

safety_hits() {
  local path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    ! path_matches "$path" "$SAFETY_PATHS" || printf '%s\n' "$path"
  done <<EOF
$(finding_paths)
EOF
}

# --- stages ------------------------------------------------------------------

stage_simplify() {
  local line changed numstat
  [ "$(rec_get simplify status)" = pass ] && { say "simplify already passed"; return 0; }
  if numstat=$(git diff --numstat --no-renames "$BASE_REF"...HEAD 2> /dev/null); then
    changed=$(printf '%s\n' "$numstat" | awk '$1 != "-" { n += $1 + $2 } END { print n + 0 }')
  else
    changed=$SIMPLIFY_MIN_LINES
  fi
  if [ "$changed" -lt "$SIMPLIFY_MIN_LINES" ]; then
    write_record simplify skipped "$changed changed lines, under review.simplify_min_lines $SIMPLIFY_MIN_LINES"
    return 0
  fi
  if ! wait_until "$WAIT" test -s "$MARKER"; then
    write_record simplify waiting "waiting for $MARKER"
    cat <<EOF
Simplifier step for the worker:
  1. Simplify the diff ${BASE}...HEAD of this worktree: remove duplication, dead code and comments that restate the code. A Claude worker can use the code-simplifier:code-simplifier agent; any other worker does it by hand. Reading the diff without changing it does not count.
  2. Commit the changes you accept.
  3. Write one line with the result (for example "no changes" or "committed <sha>") to:
     $MARKER
  4. Run the same command again:
     $RERUN
EOF
    exit 3
  fi
  line=$(head -n 1 "$MARKER" | tr ';' ',')
  write_record simplify pass "${line:-simplifier done}"
}

resolve_test_cmd() {
  TEST_CMD_RESOLVED=${TEST_CMD:-$(fm_test_command "$STATE/$ID.meta" "$TASK_DATA/brief.md" "$ROOT")}
  [ -n "$TEST_CMD_RESOLVED" ]
}

# mapped_tests: test files that map to the changed paths, one per line (they may not exist).
mapped_tests() {
  local path pat files f over tab
  tab=$(printf '\t')
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    over=0
    while IFS="$tab" read -r pat files; do
      [ -n "$pat" ] || continue
      if path_matches "$path" "$pat"; then
        over=1
        for f in $files; do printf '%s\n' "$f"; done
      fi
    done <<EOF
$TEST_MAP
EOF
    [ "$over" -eq 0 ] || continue
    case "$path" in
      tests/*.test.sh) printf '%s\n' "$path" ;;
      bin/*.sh)
        f=${path#bin/}
        printf 'tests/%s.test.sh\n' "${f%.sh}"
        ;;
    esac
  done <<EOF
$(changed_paths)
EOF
}

# sets_file_times <test file>: true when the file, or a helper it sources besides
# lib.sh (which only defines fm_touch_epoch), backdates files.
sets_file_times() {
  local f
  for f in "$1" $(sed -nE 's#^[[:space:]]*(\.|source)[[:space:]].*/([A-Za-z0-9_.-]*\.sh).*#tests/\2#p' "$1" | grep -v '/lib\.sh$'); do
    [ -f "$f" ] && grep -Eq 'touch( +-[A-Za-z]+)* +(-[A-Za-z]*[tdr]|--(date|reference))|utime|fm_touch_epoch|SetFile' "$f" && return 0
  done
  return 1
}

stage_tests() {
  local list='' skipped='' f failed='' ran=0 log extra='{}'
  if [ "$(rec_get tests status)" = pass ] && [ "$(rec_get tests head)" = "$(head_sha)" ]; then
    say "tests already passed on this head"
    return 0
  fi
  if ! resolve_test_cmd; then
    write_record tests fail "no test command: pass --test-cmd '<command>' (firstmate records one at spawn when the project has a make test target)"
    exit 1
  fi
  for f in $(mapped_tests | awk '!seen[$0]++'); do
    [ -f "$f" ] || continue
    if sets_file_times "$f"; then skipped="$skipped $f"; else list="$list $f"; fi
  done
  [ -z "$skipped" ] || extra=$(jq -n --arg s "${skipped# }" '{skipped_files: $s}')
  if [ -z "$list" ]; then
    write_record tests skipped "no runnable test file maps to the changed paths${skipped:+; not run, they set file times:$skipped}; the full run comes last" "$extra"
    return 0
  fi
  log="$FLOW_DIR/tests.log"
  : > "$log"
  for f in $list; do
    ran=$((ran + 1))
    printf '== %s\n' "$f" >> "$log"
    bash "$f" >> "$log" 2>&1 || failed="$failed $f"
  done
  if [ -n "$failed" ]; then
    tail -n 15 "$log"
    write_record tests fail "failed:$failed; full output in $log" "$extra"
    exit 1
  fi
  write_record tests pass "ran $ran mapped test files:$list${skipped:+; not run, they set file times:$skipped}" "$extra"
}

stage_full_tests() {
  local log rc=0
  if [ "$(rec_get full-tests status)" = pass ] && [ "$(rec_get full-tests head)" = "$(head_sha)" ]; then
    say "full tests already passed on this head"
    return 0
  fi
  resolve_test_cmd || { write_record full-tests fail "no test command"; exit 1; }
  log="$FLOW_DIR/full-tests.log"
  bash -c "$TEST_CMD_RESOLVED" > "$log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    tail -n 15 "$log"
    write_record full-tests fail "$TEST_CMD_RESOLVED exited $rc; full output in $log"
    exit 1
  fi
  write_record full-tests pass "$TEST_CMD_RESOLVED"
}

# run_review_script <script> <args...>: sets RUN_RC and RUN_OUT.
run_review_script() {
  RUN_RC=0
  RUN_OUT=$("$@" 2>&1) || RUN_RC=$?
  [ -z "$RUN_OUT" ] || printf '%s\n' "$RUN_OUT"
}

# record_review_failure <stage> <rounds-json-extra>: a gateway outage skips the
# stage, anything else fails it and stops the flow.
record_review_failure() {
  local stage=$1 extra=${2:-'{}'}
  if gateway_down "$RUN_OUT"; then
    write_record "$stage" skipped-gateway-down "the review gateway is unavailable; continuing without it" "$extra"
    return 0
  fi
  write_record "$stage" fail "the review script failed (exit $RUN_RC): $(printf '%s' "$RUN_OUT" | tail -n 3)" "$extra"
  exit 1
}

pr_agent_round() {  # sets RUN_RC; moves old outputs aside so a silent failure shows
  local f ok=1
  for f in review improve; do
    [ ! -f "$TASK_DATA/pr-agent-$f.md" ] || mv -f "$TASK_DATA/pr-agent-$f.md" "$TASK_DATA/.pr-agent-$f.prev"
  done
  run_review_script "$REVIEW_SH" "$ID" "$BASE" both
  for f in review improve; do
    [ -s "$TASK_DATA/pr-agent-$f.md" ] || ok=0
  done
  if [ "$RUN_RC" -eq 0 ] && [ "$ok" -eq 0 ]; then
    RUN_RC=1
    RUN_OUT="${RUN_OUT:+$RUN_OUT }the review wrote no output files"
  fi
  if [ "$RUN_RC" -ne 0 ]; then
    for f in review improve; do
      [ ! -f "$TASK_DATA/.pr-agent-$f.prev" ] || mv -f "$TASK_DATA/.pr-agent-$f.prev" "$TASK_DATA/pr-agent-$f.md"
    done
  else
    rm -f "$TASK_DATA/.pr-agent-review.prev" "$TASK_DATA/.pr-agent-improve.prev"
  fi
}

head_is_not() { [ "$(head_sha)" != "$1" ]; }

stage_pr_agent() {
  local st rounds reviewed hits count
  st=$(rec_get pr-agent status)
  rounds=$(rec_get pr-agent rounds)
  case "$rounds" in ''|*[!0-9]*) rounds=0 ;; esac
  case "$st" in
    pass|skipped-gateway-down)
      if [ "$(rec_get pr-agent head)" = "$(head_sha)" ] || [ "$rounds" -ge "$MAX_ROUNDS" ]; then
        say "pr-agent already finished ($st)"
        return 0
      fi
      ;;
    waiting)
      reviewed=$(rec_get pr-agent reviewed_head)
      if [ "$(head_sha)" = "$reviewed" ] && ! wait_until "$WAIT" head_is_not "$reviewed"; then
        say "pr-agent round $rounds found safety-path findings; commit a fix, then run: $RERUN"
        exit 3
      fi
      ;;
  esac
  while :; do
    pr_agent_round
    if [ "$RUN_RC" -ne 0 ]; then
      record_review_failure pr-agent "$(jq -n --argjson r "$rounds" '{rounds: $r}')"
      return 0
    fi
    rounds=$((rounds + 1))
    hits=$(safety_hits)
    if [ -z "$hits" ]; then
      write_record pr-agent pass "round $rounds found nothing under a safety path" "$(jq -n --argjson r "$rounds" '{rounds: $r, safety_findings: 0}')"
      return 0
    fi
    count=$(printf '%s\n' "$hits" | wc -l | tr -d ' ')
    if [ "$rounds" -ge "$MAX_ROUNDS" ]; then
      printf 'Findings still open under a safety path:\n%s\n' "$(bullet_list "$hits")"
      printf 'Answer each with one line "skip <path>: <reason>" in %s/pr-agent-responses.md; a fix counts as "skip <path>: fixed in <sha>".\n' "$TASK_DATA"
      write_record pr-agent pass "round cap reached (pr_agent_max_rounds=$MAX_ROUNDS) with $count safety-path findings open" \
        "$(printf '%s\n' "$hits" | jq -Rn --argjson r "$rounds" '[inputs] as $p | {rounds: $r, safety_findings: ($p | length), open_paths: $p}')"
      return 0
    fi
    reviewed=$(head_sha)
    printf 'PR-Agent round %s found findings under a safety path (%s):\n%s\n' "$rounds" "$(printf '%s' "$SAFETY_PATHS" | tr '\n' ' ')" "$(bullet_list "$hits")"
    printf 'Findings text (full files: %s/pr-agent-review.md and pr-agent-improve.md):\n' "$TASK_DATA"
    review_finding_text | head -n 40
    write_record pr-agent waiting "round $rounds has $count safety-path findings; waiting for a fix commit" \
      "$(jq -n --argjson r "$rounds" --arg h "$reviewed" '{rounds: $r, reviewed_head: $h}')"
    if ! wait_until "$WAIT" head_is_not "$reviewed"; then
      printf 'Fix the findings above, commit, and run the same command again:\n  %s\n' "$RERUN"
      exit 3
    fi
  done
}

# pi_answered: true when the worker has answered every finding in pi-review.md.
pi_answered() {
  RUN_RC=0
  RUN_OUT=$(bash "$PI_CHECK_SH" "$ID" 2>&1) || RUN_RC=$?
  [ "$RUN_RC" -eq 0 ]
}

stage_pi_review() {
  local st path hit=0
  st=$(rec_get pi-review status)
  case "$st" in
    pass|skipped|skipped-gateway-down)
      if [ "$(rec_get pi-review head)" = "$(head_sha)" ]; then
        say "pi-review already finished on this head ($st)"
        return 0
      fi
      ;;
  esac
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if path_matches "$path" "$HIGH_RISK_PATHS"; then hit=1; break; fi
  done <<EOF
$(changed_paths)
EOF
  if [ "$hit" -eq 0 ]; then
    write_record pi-review skipped "the diff touches no high-risk path"
    return 0
  fi
  if [ "$st" != waiting ] || [ "$(rec_get pi-review head)" != "$(head_sha)" ]; then
    run_review_script "$PI_SH" "$ID" "$BASE"
    if [ "$RUN_RC" -ne 0 ]; then
      record_review_failure pi-review
      return 0
    fi
  fi
  if ! wait_until "$WAIT" pi_answered; then
    printf '%s\n' "$RUN_OUT"
    write_record pi-review waiting "waiting for a response to each finding in $TASK_DATA/pi-review.md"
    printf 'Answer each finding under ## Responses ("N: fixed in <sha>" or "N: skipped because <reason>"). A fix commit needs a new review, so run the same command again:\n  %s\n' "$RERUN"
    exit 3
  fi
  write_record pi-review pass "every finding in $TASK_DATA/pi-review.md has a response"
}

stage_final() {
  local rounds pr_status pi_status pr_part pi_part open untested line
  rounds=$(rec_get pr-agent rounds)
  case "$rounds" in ''|*[!0-9]*) rounds=0 ;; esac
  pr_status=$(rec_get pr-agent status)
  pi_status=$(rec_get pi-review status)
  pr_part="PR-Agent: $rounds round"
  [ "$rounds" -eq 1 ] || pr_part="${pr_part}s"
  [ "$pr_status" = pass ] || pr_part="$pr_part ($pr_status)"
  open=$(rec_get pr-agent safety_findings)
  case "$open" in ''|0|*[!0-9]*) ;; *) pr_part="$pr_part, $open safety findings open" ;; esac
  pi_part="Pi review: $pi_status"
  [ "$pi_status" != pass ] || pi_part="Pi review: done"
  untested=$(rec_get tests skipped_files)
  line="simplifier: $(rec_get simplify detail); tests: targeted $(rec_get tests status), full $(rec_get full-tests status)${untested:+ (not run, they set file times: $untested)}; $pr_part; $pi_part"
  write_record final pass "every stage finished" \
    "$(jq -n --arg l "$line" --argjson r "$rounds" '{ready_line: $l, rounds: $r}')"
  printf 'Put this in your ready done line:\n  %s\n' "$line"
}

load_policy
stage_simplify
stage_tests
stage_pr_agent
stage_pi_review
stage_full_tests
stage_final
