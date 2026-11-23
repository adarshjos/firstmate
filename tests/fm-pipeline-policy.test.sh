#!/usr/bin/env bash
# Behavior tests for bin/fm-pipeline-policy.sh.
#
# Drives validate and query through argv against tests/fixtures/pipeline-policy.json
# and copies of it that jq breaks one way at a time. The real
# config/crew-dispatch.json is never read.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TOOL="$ROOT/bin/fm-pipeline-policy.sh"
FIXTURE="$ROOT/tests/fixtures/pipeline-policy.json"
TMP_ROOT=$(fm_test_tmproot fm-pipeline-policy)

# variant <name> <jq-filter>: write the fixture edited by the filter and print its path.
variant() {
  jq "$2" "$FIXTURE" > "$TMP_ROOT/$1.json" || fail "variant $1: jq filter failed"
  printf '%s\n' "$TMP_ROOT/$1.json"
}

# refuses <name> <file> <expected-substring>: validate exits 2 and names the problem.
refuses() {
  local out rc
  out=$(bash "$TOOL" validate --file "$2" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 2 ] || fail "$1: expected exit 2, got $rc: $out"
  case "$out" in
    *"$3"*) ;;
    *) fail "$1: output lacks '$3': $out" ;;
  esac
  pass "$1"
}

# accepts <name> <file>: validate exits 0.
accepts() {
  local out
  out=$(bash "$TOOL" validate --file "$2" 2>&1) || fail "$1: refused: $out"
  pass "$1"
}

test_valid_fixture_passes() {
  accepts "valid fixture validates" "$FIXTURE"
}

test_unknown_role_in_stage_refuses() {
  refuses "unknown role in a stage refuses" \
    "$(variant unknown-role '.stages.council.roles += ["ghost"]')" "ghost"
}

test_unknown_optional_role_refuses() {
  refuses "unknown optional role refuses" \
    "$(variant unknown-optional '.stages.council.optional += ["phantom"]')" "phantom"
}

test_toolset_without_harness_entry_refuses() {
  refuses "toolset with no entry for the role's harness refuses" \
    "$(variant no-harness-entry 'del(.toolsets.research.claude)')" "research"
}

test_unknown_toolset_refuses() {
  refuses "role naming an unknown toolset refuses" \
    "$(variant unknown-toolset '.roles["architect-a"].toolset = "nowhere"')" "nowhere"
}

test_empty_stage_refuses() {
  refuses "stage with an empty roles list refuses" \
    "$(variant empty-stage '.stages.council.roles = []')" "council"
}

test_stage_without_roles_key_refuses() {
  refuses "stage with no roles key refuses" \
    "$(variant no-roles-key 'del(.stages.council.roles)')" "council"
}

test_rule_with_unknown_role_refuses() {
  refuses "rule naming an unknown role refuses" \
    "$(variant rule-role '.rules[0].role = "ghost"')" "ghost"
}

test_bad_review_rounds_refuses() {
  refuses "non-integer pr_agent_max_rounds refuses" \
    "$(variant bad-rounds '.review.pr_agent_max_rounds = "three"')" "pr_agent_max_rounds"
}

test_simplify_min_lines_validation() {
  accepts "simplify_min_lines 0 validates" "$(variant simplify-zero '.review.simplify_min_lines = 0')"
  accepts "simplify_min_lines 60 validates" "$(variant simplify-sixty '.review.simplify_min_lines = 60')"
  refuses "string simplify_min_lines refuses" "$(variant simplify-str '.review.simplify_min_lines = "many"')" "review.simplify_min_lines"
  refuses "negative simplify_min_lines refuses" "$(variant simplify-neg '.review.simplify_min_lines = -1')" "review.simplify_min_lines"
  refuses "fractional simplify_min_lines refuses" "$(variant simplify-frac '.review.simplify_min_lines = 1.5')" "review.simplify_min_lines"
}

test_bad_risk_paths_refuse() {
  refuses "non-list safety_paths refuses" \
    "$(variant bad-safety '.review.safety_paths = "bin/"')" "review.safety_paths"
  refuses "empty-string high_risk_paths entry refuses" \
    "$(variant bad-high-risk '.review.high_risk_paths = ["bin/", ""]')" "review.high_risk_paths"
}

test_bad_test_map_refuses() {
  refuses "non-object test_map refuses" \
    "$(variant bad-map-type '.review.test_map = ["tests/a.test.sh"]')" "review.test_map"
  refuses "test_map value that is not a list of paths refuses" \
    "$(variant bad-map-value '.review.test_map["bin/x.sh"] = "tests/x.test.sh"')" "review.test_map"
}

test_risk_paths_are_optional() {
  accepts "a review section without the risk path keys validates" \
    "$(variant no-risk-paths 'del(.review.high_risk_paths, .review.safety_paths)')"
}

test_bad_blind_refuses() {
  refuses "non-boolean blind refuses" \
    "$(variant bad-blind '.stages.council.blind = "yes"')" "stage council: blind must be true or false"
}

test_bad_backoff_refuses() {
  refuses "negative backoff_secs refuses" \
    "$(variant bad-backoff '.retry.transport.backoff_secs = [60, -1]')" "backoff_secs"
}

test_malformed_json_refuses() {
  printf '{ not json' > "$TMP_ROOT/malformed.json"
  refuses "malformed JSON refuses" "$TMP_ROOT/malformed.json" "not valid JSON"
}

test_missing_file_refuses() {
  refuses "missing file refuses" "$TMP_ROOT/absent.json" "absent.json"
}

test_legacy_file_passes() {
  accepts "file with no pipeline sections validates" \
    "$(variant legacy 'del(.roles, .toolsets, .modes, .stages, .review, .retry, .concurrency) | del(.rules[0].role)')"
}

test_default_file_follows_config_override() {
  local conf out rc
  conf="$TMP_ROOT/conf"
  mkdir -p "$conf"
  jq '.stages.council.roles += ["ghost"]' "$FIXTURE" > "$conf/crew-dispatch.json"
  out=$(FM_CONFIG_OVERRIDE="$conf" bash "$TOOL" validate 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 2 ] || fail "the overridden default file was not read, got exit $rc: $out"
  assert_contains "$out" ghost "the refusal should name the broken key of the overridden file"
  pass "validate without --file reads config/crew-dispatch.json"
}

test_query_role() {
  local out
  out=$(bash "$TOOL" query role architect-b --file "$FIXTURE") || fail "query role failed"
  [ "$(printf '%s' "$out" | jq -r .model)" = "claude-fable-5-2" ] || fail "query role wrong model: $out"
  pass "query role prints the role profile"
}

test_query_toolset() {
  local out
  out=$(bash "$TOOL" query toolset architect-a --file "$FIXTURE") || fail "query toolset failed"
  [ "$(printf '%s' "$out" | jq -r '.disallowed[0]')" = "Agent" ] || fail "query toolset wrong entry: $out"
  out=$(bash "$TOOL" query toolset scout --file "$FIXTURE") || fail "query toolset scout failed"
  [ "$(printf '%s' "$out" | jq -r .tools)" = "read,grep,find,ls" ] || fail "query toolset scout wrong entry: $out"
  pass "query toolset prints the entry for the role's harness"
}

test_query_stage() {
  local out
  out=$(bash "$TOOL" query stage council --file "$FIXTURE") || fail "query stage failed"
  [ "$(printf '%s' "$out" | jq -r '.roles | join(",")')" = "architect-a,architect-b,doc-specialist" ] || fail "query stage wrong roles: $out"
  pass "query stage prints the stage"
}

test_query_sections() {
  local section out
  for section in review retry; do
    out=$(bash "$TOOL" query "$section" --file "$FIXTURE") || fail "query $section failed"
    printf '%s' "$out" | jq -e . > /dev/null || fail "query $section is not JSON: $out"
  done
  out=$(bash "$TOOL" query review --file "$FIXTURE") || fail "query review failed"
  [ "$(printf '%s' "$out" | jq -r .pr_agent_max_rounds)" = "3" ] || fail "query review wrong rounds"
  [ "$(printf '%s' "$out" | jq -r '.safety_paths | join(",")')" = "bin/,.agents/skills/" ] || fail "query review wrong safety_paths"
  pass "query review and retry print their sections"
}

test_query_unknown_name_exits_one() {
  local out rc
  out=$(bash "$TOOL" query role ghost --file "$FIXTURE" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 1 ] || fail "unknown role query: expected exit 1, got $rc: $out"
  case "$out" in *ghost*) ;; *) fail "unknown role query output lacks name: $out" ;; esac
  pass "query of an unknown name exits 1 and names it"
}

test_query_refuses_an_invalid_file() {
  local out rc
  out=$(bash "$TOOL" query role scout --file "$(variant invalid-query '.stages.council.roles = []')" 2>&1) && rc=0 || rc=$?
  [ "$rc" -eq 2 ] || fail "query on invalid file: expected exit 2, got $rc: $out"
  pass "query refuses a file that fails validation"
}

test_usage_errors() {
  local rc
  bash "$TOOL" > /dev/null 2>&1 && rc=0 || rc=$?
  [ "$rc" -eq 2 ] || fail "no subcommand: expected exit 2, got $rc"
  bash "$TOOL" frobnicate > /dev/null 2>&1 && rc=0 || rc=$?
  [ "$rc" -eq 2 ] || fail "unknown subcommand: expected exit 2, got $rc"
  bash "$TOOL" query role > /dev/null 2>&1 && rc=0 || rc=$?
  [ "$rc" -eq 2 ] || fail "query role without a name: expected exit 2, got $rc"
  bash "$TOOL" --help > /dev/null 2>&1 || fail "--help should exit 0"
  pass "usage errors exit 2 and --help exits 0"
}

fm_test_run \
  test_valid_fixture_passes \
  test_unknown_role_in_stage_refuses \
  test_unknown_optional_role_refuses \
  test_toolset_without_harness_entry_refuses \
  test_unknown_toolset_refuses \
  test_empty_stage_refuses \
  test_stage_without_roles_key_refuses \
  test_rule_with_unknown_role_refuses \
  test_bad_review_rounds_refuses \
  test_simplify_min_lines_validation \
  test_bad_risk_paths_refuse \
  test_bad_test_map_refuses \
  test_risk_paths_are_optional \
  test_bad_blind_refuses \
  test_bad_backoff_refuses \
  test_malformed_json_refuses \
  test_missing_file_refuses \
  test_legacy_file_passes \
  test_default_file_follows_config_override \
  test_query_role \
  test_query_toolset \
  test_query_stage \
  test_query_sections \
  test_query_unknown_name_exits_one \
  test_query_refuses_an_invalid_file \
  test_usage_errors
