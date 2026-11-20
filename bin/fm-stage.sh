#!/usr/bin/env bash
# fm-stage.sh - fan one pipeline stage out to its role lanes, then join their reports.
#
# Usage:
#   fm-stage.sh fanout <parent> <stage> --project <dir> --question <file> [--evidence <file>]
#                      [--pipeline-mode <mode>] [--attempt <n>] [--with <optional-role>...]
#   fm-stage.sh join <parent> <stage> [--attempt <n>]
#
# The stage comes from the pipeline policy in config/crew-dispatch.json
# (bin/fm-pipeline-policy.sh owns its schema). Every lane is a scout: it writes
# data/<lane>/report.md and never touches the project.
#
# fanout writes one brief per role from the SAME question and evidence pack,
# a dispatch record from the role profile, then spawns the lane through
# bin/fm-spawn.sh with --role, --stage, --parent, --pipeline-mode, --attempt and
# one shared --input-digest. The stage's required roles run; --with adds named
# optional roles. It prints the lane ids, one per line, and never merges, pushes
# or tears down. Lane id: <parent>-<role>, plus -a<n> from attempt 2.
# A rerun for the same parent, stage and attempt spawns only the lanes that are
# not recorded yet, so an interrupted fanout resumes and a finished one is a
# no-op. A different question or evidence pack, or a different role set, for an
# attempt that already fanned out is refused: start a new --attempt instead.
#
# join exits 0 only when every recorded lane's latest status line is `done` and
# its report exists. Otherwise it exits 3 and prints one line per waiting lane
# (`<lane> <reason>`). When all are ready it runs data/blind-merge/blind.sh over
# the reports (sorted by lane id) if the stage's `blind` is true, and writes
# inputs.json last, so inputs.json is the join marker: a rerun with it present
# is a no-op that writes nothing. A failed blinding writes no inputs.json, so a retry runs it again.
# inputs.json lists each blinded file's name and sha256 and names no lane or
# role. After the merge, reveal with the same arguments blind.sh got:
#   blind.sh --seed <parent>/<stage>/<attempt> --out <stage-dir> --reveal <reports sorted by lane id>
# A stage with `blind` off lists the raw reports by lane id and runs no blinding.
#
# Files (<attempt 1> uses <stage-dir> itself; attempt n>1 uses <stage-dir>/attempt-<n>):
#   data/<parent>/<stage>/stage.json    roles, shared digest, spawned lanes
#   data/<parent>/<stage>/inputs.json   written by join
#   data/<parent>/<stage>/report-A.md   blinded reports, written by join
#
# Environment: FM_HOME, FM_DATA_OVERRIDE, FM_STATE_OVERRIDE and FM_CONFIG_OVERRIDE
# resolve the home like the other bin/ scripts. With FM_TEST_SEAM=1,
# FM_STAGE_SPAWN_BIN and FM_STAGE_BRIEF_BIN replace bin/fm-spawn.sh and bin/fm-brief.sh.
#
# The stage.joined ledger event the design names is not written: that needs a
# new event in bin/fm-fleet-ledger.sh and docs/fleet-ledger.md.
#
# Exit: 0 ok; 1 a lane could not be spawned or blinding failed; 2 usage error or
# refused input; 3 join is waiting on lanes.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
export FM_HOME
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
POLICY="$CONFIG/crew-dispatch.json"
POLICY_BIN="$SCRIPT_DIR/fm-pipeline-policy.sh"
BRIEF_BIN="$SCRIPT_DIR/fm-brief.sh"
SPAWN_BIN="$SCRIPT_DIR/fm-spawn.sh"
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  [ -z "${FM_STAGE_SPAWN_BIN:-}" ] || SPAWN_BIN=$FM_STAGE_SPAWN_BIN
  [ -z "${FM_STAGE_BRIEF_BIN:-}" ] || BRIEF_BIN=$FM_STAGE_BRIEF_BIN
fi
BLIND_BIN="$DATA/blind-merge/blind.sh"

usage() {
  sed -n '/^# Usage:/,/^#$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
}

die() {  # <exit-code> <message>
  local rc=$1
  shift
  printf 'fm-stage: %s\n' "$*" >&2
  exit "$rc"
}

die_usage() {
  printf 'fm-stage: %s\n' "$1" >&2
  usage
  exit 2
}

id_ok() {
  case "$1" in
    '' | .* | *[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

attempt_ok() {
  case "$1" in
    '' | *[!0-9]* | 0* ) return 1 ;;
  esac
  [ "${#1}" -le 9 ]
}

hash_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    sha256sum | awk '{print $1}'
  fi
}

stage_dir() {  # <parent> <stage> <attempt>
  if [ "$3" -eq 1 ]; then
    printf '%s/%s/%s\n' "$DATA" "$1" "$2"
  else
    printf '%s/%s/%s/attempt-%s\n' "$DATA" "$1" "$2" "$3"
  fi
}

lane_id() {  # <parent> <role> <attempt>
  if [ "$3" -eq 1 ]; then
    printf '%s-%s\n' "$1" "$2"
  else
    printf '%s-%s-a%s\n' "$1" "$2" "$3"
  fi
}

policy_stage() {  # <stage>: prints the stage object or exits 2
  local out rc=0
  out=$("$POLICY_BIN" query stage "$1" --file "$POLICY" 2>&1) || rc=$?
  case "$rc" in
    0) printf '%s\n' "$out" ;;
    1) die 2 "stage '$1' is not defined in $POLICY" ;;
    *) die 2 "$out" ;;
  esac
}

write_atomic() {  # <dest>: copy stdin to dest through a temp file
  local dest=$1 tmp="$1.tmp.$$"
  if cat > "$tmp" && mv -f "$tmp" "$dest"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

record_update() {  # <record> <filter> [jq-args...]
  local rec=$1 filter=$2 out
  shift 2
  out=$(jq "$@" "$filter" "$rec") || return 1
  printf '%s\n' "$out" | write_atomic "$rec"
}

spawn_lane() {  # <role> <id>; uses fanout's variables
  local role=$1 id=$2 profile harness model effort brief spec tmp
  profile=$("$POLICY_BIN" query role "$role" --file "$POLICY" 2>&1) || die 2 "role $role: $profile"
  harness=$(jq -r '.harness' <<<"$profile")
  model=$(jq -r '.model // ""' <<<"$profile")
  effort=$(jq -r '.effort // ""' <<<"$profile")

  brief="$DATA/$id/brief.md"
  rm -f "$brief"
  FM_HOME="$FM_HOME" bash "$BRIEF_BIN" "$id" "$(basename "$project")" --scout >/dev/null || return 1

  spec="$DATA/$id/.stage-spec.$$"
  {
    printf 'You are the %s lane of the %s stage (attempt %s).\n' "$role" "$stage" "$attempt"
    printf 'Answer the question above on your own. Other lanes answer the same question; never read their output.\n'
    if [ -n "$evidence" ]; then
      printf '\nEvidence pack:\n'
      cat "$evidence"
    fi
  } > "$spec"
  tmp="$brief.tmp.$$"
  QUESTION_FILE=$question SPEC_FILE=$spec awk '
    $0 == "{TASK}" { while ((getline line < ENVIRON["QUESTION_FILE"]) > 0) print line; close(ENVIRON["QUESTION_FILE"]); next }
    $0 == "{FIRSTMATE_SPEC}" { while ((getline line < ENVIRON["SPEC_FILE"]) > 0) print line; close(ENVIRON["SPEC_FILE"]); next }
    { print }' "$brief" > "$tmp" && mv -f "$tmp" "$brief"
  local fill_rc=$?
  rm -f "$spec" "$tmp"
  [ "$fill_rc" -eq 0 ] || return 1

  jq -cn --arg id "$id" --arg h "$harness" --arg m "$model" --arg e "$effort" '
    def opt: if . == "" then null else . end;
    {task: $id, status: "clear", source: "fm-stage",
     profile: {harness: $h, model: ($m | opt), effort: ($e | opt)}}' \
    > "$DATA/$id/dispatch-resolution.json" || return 1

  local args=("$id" "$project" --scout --harness "$harness")
  [ -z "$model" ] || args+=(--model "$model")
  [ -z "$effort" ] || args+=(--effort "$effort")
  args+=(--role "$role" --stage "$stage" --parent "$parent" --pipeline-mode "$pipeline_mode"
    --attempt "$attempt" --input-digest "sha256:$digest")
  "$SPAWN_BIN" "${args[@]}" >&2
}

cmd_fanout() {
  [ "$#" -ge 2 ] || die_usage "fanout needs <parent> <stage>"
  parent=$1
  stage=$2
  shift 2
  project="" question="" evidence="" pipeline_mode=full attempt=1
  local with=() value
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --project | --question | --evidence | --pipeline-mode | --attempt)
        [ "$#" -ge 2 ] || die_usage "$1 needs a value"
        value=$2
        case "$1" in
          --project) project=$value ;;
          --question) question=$value ;;
          --evidence) evidence=$value ;;
          --pipeline-mode) pipeline_mode=$value ;;
          --attempt) attempt=$value ;;
        esac
        shift 2
        ;;
      --with)
        shift
        [ "$#" -gt 0 ] || die_usage "--with needs a role"
        case "$1" in --*) die_usage "--with needs a role" ;; esac
        while [ "$#" -gt 0 ]; do
          case "$1" in --*) break ;; esac
          with+=("$1")
          shift
        done
        ;;
      *) die_usage "unknown argument: $1" ;;
    esac
  done

  id_ok "$parent" || die_usage "parent '$parent' must be letters, digits, dot, dash and underscore"
  id_ok "$stage" || die_usage "stage '$stage' must be letters, digits, dot, dash and underscore"
  id_ok "$pipeline_mode" || die_usage "--pipeline-mode must be letters, digits, dot, dash and underscore"
  attempt_ok "$attempt" || die_usage "--attempt must be a positive integer"
  [ -n "$project" ] && [ -d "$project" ] || die_usage "--project must name a directory"
  [ -n "$question" ] && [ -r "$question" ] || die_usage "--question must name a readable file"
  [ -z "$evidence" ] || [ -r "$evidence" ] || die_usage "--evidence must name a readable file"

  local stage_json role roles=() roles_json optional_json
  stage_json=$(policy_stage "$stage") || exit $?
  while IFS= read -r role; do
    [ -z "$role" ] || roles+=("$role")
  done < <(jq -r '.roles[]' <<<"$stage_json")
  optional_json=$(jq -c '.optional // []' <<<"$stage_json")
  for role in ${with[@]+"${with[@]}"}; do
    jq -e --arg r "$role" 'index($r) != null' <<<"$optional_json" >/dev/null ||
      die 2 "role '$role' is not an optional role of stage '$stage'"
    case " ${roles[*]} " in *" $role "*) continue ;; esac
    roles+=("$role")
  done
  roles_json=$(printf '%s\n' "${roles[@]}" | jq -nRc '[inputs]')

  digest=$({
    printf 'question:%s\n' "$(hash_stdin < "$question")"
    if [ -n "$evidence" ]; then
      printf 'evidence:%s\n' "$(hash_stdin < "$evidence")"
    else
      printf 'evidence:none\n'
    fi
  } | hash_stdin)

  local dir rec out
  dir=$(stage_dir "$parent" "$stage" "$attempt")
  rec="$dir/stage.json"
  if [ -f "$rec" ]; then
    jq -e --arg d "$digest" '.input_digest == $d' "$rec" >/dev/null ||
      die 2 "stage '$stage' of '$parent' already fanned out for attempt $attempt with a different question or evidence pack; use --attempt <n> for a new round"
    jq -e --argjson r "$roles_json" '(.roles | sort) == ($r | sort)' "$rec" >/dev/null ||
      die 2 "stage '$stage' of '$parent' already fanned out for attempt $attempt with a different role set; use --attempt <n> for a new round"
  else
    mkdir -p "$dir" || die 1 "cannot create $dir"
    out=$(jq -n --arg parent "$parent" --arg stage "$stage" --arg mode "$pipeline_mode" --arg digest "$digest" \
      --argjson attempt "$attempt" --argjson roles "$roles_json" \
      '{parent: $parent, stage: $stage, mode: $mode, attempt: $attempt, input_digest: $digest, roles: $roles, children: []}') || die 1 "cannot build $rec"
    printf '%s\n' "$out" | write_atomic "$rec" || die 1 "cannot write $rec"
  fi

  local id
  for role in "${roles[@]}"; do
    id=$(lane_id "$parent" "$role" "$attempt")
    if jq -e --arg id "$id" '.children | map(.id) | index($id) != null' "$rec" >/dev/null; then
      continue
    fi
    if [ ! -e "$STATE/$id.meta" ]; then
      spawn_lane "$role" "$id" || die 1 "lane $id failed to spawn; rerun the same fanout to resume"
    fi
    # shellcheck disable=SC2016  # jq variables
    record_update "$rec" '.children += [{id: $id, role: $role}]' --arg id "$id" --arg role "$role" ||
      die 1 "lane $id spawned but $rec could not be updated; rerun the same fanout"
  done
  jq -r '.children[].id' "$rec"
}

# Prints "ready" or the reason a lane is still waiting.
lane_state() {  # <id>
  local last
  last=$(awk 'NF { l = $0 } END { print l }' "$STATE/$1.status" 2>/dev/null)
  case "$last" in
    done | done\ * | done:*) ;;
    *) printf 'not done\n'; return ;;
  esac
  [ -f "$DATA/$1/report.md" ] || { printf 'no report\n'; return; }
  printf 'ready\n'
}

cmd_join() {
  [ "$#" -ge 2 ] || die_usage "join needs <parent> <stage>"
  local parent=$1 stage=$2 attempt=1
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --attempt)
        [ "$#" -ge 2 ] || die_usage "--attempt needs a value"
        attempt=$2
        shift 2
        ;;
      *) die_usage "unknown argument: $1" ;;
    esac
  done
  id_ok "$parent" || die_usage "parent '$parent' must be letters, digits, dot, dash and underscore"
  id_ok "$stage" || die_usage "stage '$stage' must be letters, digits, dot, dash and underscore"
  attempt_ok "$attempt" || die_usage "--attempt must be a positive integer"

  local dir rec inputs
  dir=$(stage_dir "$parent" "$stage" "$attempt")
  rec="$dir/stage.json"
  inputs="$dir/inputs.json"
  [ -f "$rec" ] || die 2 "no stage record for $parent/$stage attempt $attempt; run fanout first"
  if [ -f "$inputs" ]; then
    echo "already joined: $parent/$stage attempt $attempt"
    exit 0
  fi

  local role id state waiting=0 ids=()
  while IFS= read -r role; do
    id=$(jq -r --arg r "$role" '.children[] | select(.role == $r) | .id' "$rec")
    if [ -z "$id" ]; then
      printf '%s not spawned\n' "$(lane_id "$parent" "$role" "$attempt")"
      waiting=1
      continue
    fi
    state=$(lane_state "$id")
    if [ "$state" = ready ]; then
      ids+=("$id")
    else
      printf '%s %s\n' "$id" "$state"
      waiting=1
    fi
  done < <(jq -r '.roles[]' "$rec")
  [ "$waiting" -eq 0 ] || exit 3

  local sorted=() reports=() files
  while IFS= read -r id; do
    sorted+=("$id")
    reports+=("$DATA/$id/report.md")
  done < <(printf '%s\n' "${ids[@]}" | LC_ALL=C sort)

  local stage_json
  stage_json=$(policy_stage "$stage") || exit $?
  if [ "$(jq -r '.blind // false' <<<"$stage_json")" = true ]; then
    [ -r "$BLIND_BIN" ] || die 1 "blind.sh not found or not readable at $BLIND_BIN"
    local tmp name
    tmp=$(mktemp -d "$dir/.blind.XXXXXX") || die 1 "cannot create a work directory in $dir"
    bash "$BLIND_BIN" --seed "$parent/$stage/$attempt" --out "$tmp" "${reports[@]}" >/dev/null ||
      { rm -rf "$tmp"; die 1 "blind.sh failed; nothing written"; }
    files=$(cd "$tmp" && for name in report-*.md; do
      [ -f "$name" ] && printf '%s\t%s\n' "$name" "$(hash_stdin < "$name")"
    done)
    if [ "$(printf '%s\n' "$files" | grep -c .)" -ne "${#reports[@]}" ]; then
      rm -rf "$tmp"
      die 1 "blind.sh wrote a different number of reports than the ${#reports[@]} lanes; nothing written"
    fi
    for name in "$tmp"/report-*.md; do
      mv -f "$name" "$dir/" || { rm -rf "$tmp"; die 1 "cannot move blinded reports into $dir"; }
    done
    rm -rf "$tmp"
  else
    local i
    files=$(for i in "${!sorted[@]}"; do
      printf '%s\t%s\n' "${sorted[$i]}" "$(hash_stdin < "${reports[$i]}")"
    done)
  fi

  local json
  json=$(printf '%s' "$files" | jq -Rn --arg parent "$parent" --arg stage "$stage" --argjson attempt "$attempt" '
    [inputs | select(length > 0) | split("\t") | {name: .[0], sha256: .[1]}]
    | {parent: $parent, stage: $stage, attempt: $attempt, files: .}') || die 1 "cannot build inputs.json"
  printf '%s\n' "$json" | write_atomic "$inputs" || die 1 "cannot write $inputs"
  echo "joined $parent/$stage attempt $attempt: ${#reports[@]} reports"
}

case "${1:-}" in
  fanout) shift; cmd_fanout "$@" ;;
  join) shift; cmd_join "$@" ;;
  -h | --help) usage ;;
  *) die_usage "usage: fanout or join" ;;
esac
