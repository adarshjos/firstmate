#!/usr/bin/env bash
# fm-pipeline-policy.sh - validate and query the pipeline policy sections of
# config/crew-dispatch.json.
#
# Usage:
#   fm-pipeline-policy.sh validate [--file <path>]
#   fm-pipeline-policy.sh query role <role> [--file <path>]
#   fm-pipeline-policy.sh query toolset <role> [--file <path>]
#   fm-pipeline-policy.sh query mode <mode> [--file <path>]
#   fm-pipeline-policy.sh query stage <stage> [--file <path>]
#   fm-pipeline-policy.sh query review|retry|concurrency [--file <path>]
#
# The file defaults to $CONFIG/crew-dispatch.json ($CONFIG is
# FM_CONFIG_OVERRIDE, else $FM_HOME/config). Every section below is optional,
# so a file that holds only `rules` and `default` stays valid.
#
# Sections checked:
#   roles        name -> {harness, toolset, model?, effort?, skills?}; the
#                toolset must exist and hold an entry for the role's harness.
#   toolsets     name -> {<harness> -> object}.
#   modes        name -> non-empty list of stage names.
#   stages       name -> {roles, optional?, join?, blind?}; roles is non-empty
#                and every listed role, optional ones included, is defined.
#   review       required, ready_line, skip_file, pr_agent_max_rounds (integer >= 1),
#                high_risk_paths and safety_paths (lists of path patterns that
#                bin/fm-review-flow.sh reads; both optional), and test_map (path
#                pattern -> list of test files; optional).
#   retry        name -> {backoff_secs? (non-negative integers), then?}.
#   concurrency  same_files.
#   rules[].role when present, must name a defined role.
# Mode stage names are not required to appear under `stages`: only some
# stages run roles.
#
# query validates first, then prints the role profile, the toolset entry for
# the role's harness, the mode's stages one per line, or the named section as
# compact JSON.
#
# Exit: 0 ok; 1 query names something the file does not define; 2 usage error
# or a file that fails validation (problems print to stderr, one per line).

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

usage() {
  sed -n '/^# Usage:/,/^#$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
}

die_usage() {
  printf 'fm-pipeline-policy: %s\n' "$1" >&2
  usage
  exit 2
}

# Prints one line per problem; no output means the file is valid.
# shellcheck disable=SC2016  # jq program text: $-names are jq variables.
VALIDATE_JQ='
def isstr: type == "string" and length > 0;
def strs: type == "array" and all(.[]; isstr);
def nonempty_strs: strs and length > 0;
def count: type == "number" and . == floor and . >= 0;

. as $root
| (["roles", "toolsets", "modes", "stages", "review", "retry", "concurrency"]
  | map(. as $k | select($root | has($k)) | select(($root[$k] | type) != "object")
        | "\($k) must be an object")) as $shape
| if ($shape | length) > 0 then $shape[] else
  (.roles // {}) as $roles
  | (.toolsets // {}) as $toolsets
  | (
      ($roles | to_entries[] | . as $r
        | if ($r.value | type) != "object" then "role \($r.key) must be an object"
          else
            (if ($r.value.harness | isstr) | not then "role \($r.key) needs a harness" else empty end),
            (if ($r.value.toolset | isstr) | not then "role \($r.key) needs a toolset" else empty end),
            (if ($r.value | has("model")) and (($r.value.model | isstr) | not) then "role \($r.key) model must be a non-empty string" else empty end),
            (if ($r.value | has("effort")) and (($r.value.effort | isstr) | not) then "role \($r.key) effort must be a non-empty string" else empty end),
            (if ($r.value | has("skills")) and (($r.value.skills | strs) | not) then "role \($r.key) skills must be a list of names" else empty end),
            (if ($r.value.toolset | isstr) and ($r.value.harness | isstr) then
               if ($toolsets | has($r.value.toolset)) | not then
                 "role \($r.key): toolset \($r.value.toolset) is not defined"
               elif ($toolsets[$r.value.toolset] | type) == "object" and ($toolsets[$r.value.toolset] | has($r.value.harness)) then empty
               else "role \($r.key): toolset \($r.value.toolset) has no entry for harness \($r.value.harness)"
               end
             else empty end)
          end),

      ($toolsets | to_entries[] | . as $t
        | if ($t.value | type) != "object" then "toolset \($t.key) must be an object"
          else $t.value | to_entries[] | select((.value | type) != "object")
               | "toolset \($t.key): entry for \(.key) must be an object"
          end),

      ((.modes // {}) | to_entries[]
        | select(.value | nonempty_strs | not)
        | "mode \(.key) must list at least one stage name"),

      ((.stages // {}) | to_entries[] | . as $s
        | if ($s.value | type) != "object" then "stage \($s.key) must be an object"
          else
            (if $s.value.roles | nonempty_strs then
               $s.value.roles[] | select(in($roles) | not) | "stage \($s.key): unknown role \(.)"
             else "stage \($s.key) has no roles" end),
            (if ($s.value | has("optional")) then
               if ($s.value.optional | strs) then
                 $s.value.optional[] | select(in($roles) | not) | "stage \($s.key): unknown optional role \(.)"
               else "stage \($s.key): optional must be a list of role names" end
             else empty end),
            (if ($s.value | has("join")) and (($s.value.join | isstr) | not) then "stage \($s.key): join must be a non-empty string" else empty end),
            (if ($s.value | has("blind")) and (($s.value.blind | type) != "boolean") then "stage \($s.key): blind must be true or false" else empty end)
          end),

      (if (.rules | type) == "array" then
         .rules | to_entries[] | select(.value | type == "object" and has("role"))
         | if (.value.role | isstr) and (.value.role | in($roles)) then empty
           else "rules[\(.key)]: unknown role \(.value.role)" end
       else empty end),

      ((.review // {}) as $v
        | (if ($v | has("required")) and (($v.required | strs) | not) then "review.required must be a list of names" else empty end),
          (if ($v | has("ready_line")) and (($v.ready_line | strs) | not) then "review.ready_line must be a list of strings" else empty end),
          (if ($v | has("high_risk_paths")) and (($v.high_risk_paths | strs) | not) then "review.high_risk_paths must be a list of non-empty path patterns" else empty end),
          (if ($v | has("safety_paths")) and (($v.safety_paths | strs) | not) then "review.safety_paths must be a list of non-empty path patterns" else empty end),
          (if ($v | has("test_map")) and (($v.test_map | type == "object" and all($v.test_map[]; strs)) | not)
           then "review.test_map must map path patterns to lists of test file paths" else empty end),
          (if ($v | has("skip_file")) and (($v.skip_file | isstr) | not) then "review.skip_file must be a non-empty string" else empty end),
          (if ($v | has("pr_agent_max_rounds")) and (($v.pr_agent_max_rounds | count and . >= 1) | not)
           then "review.pr_agent_max_rounds must be an integer of at least 1" else empty end)),

      ((.retry // {}) | to_entries[] | . as $e
        | if ($e.value | type) != "object" then "retry.\($e.key) must be an object"
          else
            (if ($e.value | has("backoff_secs")) and (($e.value.backoff_secs | type == "array" and all(.[]; count)) | not)
             then "retry.\($e.key).backoff_secs must be a list of non-negative integers" else empty end),
            (if ($e.value | has("then")) and (($e.value.then | isstr) | not) then "retry.\($e.key).then must be a non-empty string" else empty end)
          end),

      ((.concurrency // {}) as $c
        | if ($c | has("same_files")) and (($c.same_files | isstr) | not) then "concurrency.same_files must be a non-empty string" else empty end)
    )
  end
'

# validate_file <path>: exit 2 with problems on stderr, else return 0.
validate_file() {
  local file=$1 problems
  [ -f "$file" ] || { printf 'fm-pipeline-policy: invalid %s - file not found\n' "$file" >&2; return 2; }
  if ! jq -e 'type == "object"' "$file" > /dev/null 2>&1; then
    printf 'fm-pipeline-policy: invalid %s - not valid JSON or not an object\n' "$file" >&2
    return 2
  fi
  problems=$(jq -r "$VALIDATE_JQ" "$file") || {
    printf 'fm-pipeline-policy: invalid %s - validation program failed\n' "$file" >&2
    return 2
  }
  if [ -n "$problems" ]; then
    printf '%s\n' "$problems" | while IFS= read -r line; do
      printf 'fm-pipeline-policy: invalid %s - %s\n' "$file" "$line" >&2
    done
    return 2
  fi
  return 0
}

# query_json <file> <jq-filter> <label> [jq-arg-name value]: print the value or exit 1.
query_json() {
  local file=$1 filter=$2 label=$3 out
  shift 3
  if out=$(jq -ce "$@" "$filter" "$file" 2>/dev/null) && [ -n "$out" ]; then
    printf '%s\n' "$out"
    return 0
  fi
  printf 'fm-pipeline-policy: %s is not defined in %s\n' "$label" "$file" >&2
  return 1
}

sub=''
file=''
pos1=''
pos2=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --file)
      [ "$#" -ge 2 ] || die_usage "--file needs a path"
      file=$2
      shift 2
      ;;
    -*) die_usage "unknown option $1" ;;
    *)
      if [ -z "$sub" ]; then sub=$1
      elif [ -z "$pos1" ]; then pos1=$1
      elif [ -z "$pos2" ]; then pos2=$1
      else die_usage "unexpected argument $1"
      fi
      shift
      ;;
  esac
done

[ -n "$sub" ] || die_usage "missing subcommand"
command -v jq > /dev/null 2>&1 || { printf 'fm-pipeline-policy: jq is required\n' >&2; exit 2; }
[ -n "$file" ] || file="$CONFIG/crew-dispatch.json"

# shellcheck disable=SC2016  # the query filters below are jq programs: $n and $r are jq variables.
case "$sub" in
  validate)
    [ -z "$pos1" ] || die_usage "validate takes no argument"
    validate_file "$file" || exit 2
    printf 'fm-pipeline-policy: ok %s\n' "$file"
    ;;
  query)
    [ -n "$pos1" ] || die_usage "query needs a kind"
    case "$pos1" in
      role|toolset|mode|stage) [ -n "$pos2" ] || die_usage "query $pos1 needs a name" ;;
      review|retry|concurrency) [ -z "$pos2" ] || die_usage "query $pos1 takes no name" ;;
      *) die_usage "unknown query kind $pos1" ;;
    esac
    validate_file "$file" || exit 2
    case "$pos1" in
      role) query_json "$file" '.roles[$n] // empty' "role $pos2" --arg n "$pos2" ;;
      toolset)
        query_json "$file" '(.roles[$n] // empty) as $r | .toolsets[$r.toolset][$r.harness] // empty' "role $pos2" --arg n "$pos2"
        ;;
      mode)
        out=$(jq -r --arg n "$pos2" '.modes[$n] // empty | .[]' "$file") || exit 2
        [ -n "$out" ] || { printf 'fm-pipeline-policy: mode %s is not defined in %s\n' "$pos2" "$file" >&2; exit 1; }
        printf '%s\n' "$out"
        ;;
      stage) query_json "$file" '.stages[$n] // empty' "stage $pos2" --arg n "$pos2" ;;
      *) query_json "$file" ".$pos1 // empty" "$pos1" ;;
    esac
    ;;
  *) die_usage "unknown subcommand $sub" ;;
esac
