#!/usr/bin/env bash
# Per-role tool sets (orchestration task T10).
#
# The unit cases call the functions in bin/fm-toolset-lib.sh directly, each in
# its own subshell with its own temp dir. Four end-to-end cases run fm-spawn.sh
# against a fake tmux pane and check the final launch command.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=bin/fm-toolset-lib.sh
. "$ROOT/bin/fm-toolset-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-toolset)
unset LAVISH_AXI_HOST

# --- unit helpers -----------------------------------------------------------

# Fresh inputs for one function call: <harness> <toolset-entry-json>; @U@ in
# the entry stands for this case's temp dir.
ts_env() {
  U=$(mktemp -d "$TMP_ROOT/u.XXXXXX")
  mkdir -p "$U/config" "$U/home" "$U/user-claude"
  HARNESS=$1
  TOOLSET_ENTRY=${2//@U@/$U}
  STAGE_TOOLSET=research
  EXCLUDE_TOOLS=
  TS_CLAUDE_SETTINGS=
  TS_MCP_JSON=
  TS_PI_FLAGS=
  CONFIG=$U/config
  FM_HOME=$U/home
  SCRIPT_DIR=$ROOT/bin
  CLAUDE_CONFIG_DIR=$U/user-claude
}

user_plugins() {
  printf '%s\n' '{"enabledPlugins":{"keep@mk":true,"drop@mk":true,"off@mk":false}}' > "$U/user-claude/settings.json"
}

write_unit_policy() {
  printf '%s\n' '{"rules":[],"default":{"harness":"claude"},
    "roles":{"scout-a":{"harness":"claude","toolset":"research"}},
    "toolsets":{"research":{"claude":{"disallowed":["Agent"]}}},
    "modes":{"full":["s"]},"stages":{"s":{"roles":["scout-a"]}}}' > "$CONFIG/crew-dispatch.json"
}

# --- unit cases -------------------------------------------------------------

test_plugins_listed_on_unlisted_off() (
  ts_env claude '{"plugins":["keep@mk","extra@mk"]}'
  user_plugins
  role_toolset_resolve || fail "a valid plugin list must resolve"
  assert_equals ',"enabledPlugins":{"keep@mk":true,"drop@mk":false,"off@mk":false,"extra@mk":true}' "$TS_CLAUDE_SETTINGS" \
    "listed plugins on, every other installed plugin off, a listed one that is not installed on"
  pass "plugins in the set are enabled and every other installed plugin is disabled"
)

test_empty_plugin_list_disables_all_and_absent_key_touches_none() (
  ts_env claude '{"plugins":[]}'
  user_plugins
  role_toolset_resolve || fail "an empty plugin list must resolve"
  assert_equals ',"enabledPlugins":{"keep@mk":false,"drop@mk":false,"off@mk":false}' "$TS_CLAUDE_SETTINGS" "an empty list disables all"
  ts_env claude '{"disallowed":["Agent"]}'
  user_plugins
  role_toolset_resolve || fail "a toolset without plugins must resolve"
  assert_equals '' "$TS_CLAUDE_SETTINGS" "an absent plugins key must not touch plugins"
  assert_equals '' "$TS_MCP_JSON" "an absent mcp key must not restrict MCP servers"
  pass "an empty plugin list disables all; an absent key constrains nothing"
)

test_unreadable_user_settings_refuse() (
  ts_env claude '{"plugins":["keep@mk"]}'
  printf '%s\n' '{"enabledPlugins":{"keep@mk":true,}}' > "$U/user-claude/settings.json"
  err=$(role_toolset_resolve 2>&1) && fail "an unparsable settings.json must refuse"
  assert_contains "$err" 'cannot read the installed plugins' "the refusal must say why"
  pass "an unreadable user settings.json refuses instead of leaving plugins enabled"
)

test_disallowed_merges_after_existing_exclusions_without_duplicates() (
  ts_env claude '{"disallowed":["Agent","WebFetch"]}'
  EXCLUDE_TOOLS='Agent,mcp__tracker__editIssue'
  role_toolset_resolve || fail "a disallowed list must resolve"
  assert_equals 'Agent,mcp__tracker__editIssue,WebFetch' "$EXCLUDE_TOOLS" "existing names first, role names appended once"
  pass "role disallowed tools merge after the home exclusion list without duplicates"
)

test_mcp_servers_resolve_from_the_registry() (
  ts_env claude '{"mcp":["docs"]}'
  printf '%s\n' '{"mcpServers":{"docs":{"command":"docs-mcp"},"other":{"command":"other-mcp"}}}' > "$CONFIG/mcp-servers.json"
  role_toolset_resolve || fail "a registered server must resolve"
  assert_equals '{"mcpServers":{"docs":{"command":"docs-mcp"}}}' "$TS_MCP_JSON" "only the named server may reach the role config"
  ts_env claude '{"mcp":[]}'
  role_toolset_resolve || fail "an empty mcp list must resolve with no registry"
  assert_equals '{"mcpServers":{}}' "$TS_MCP_JSON" "an empty list yields an empty server set"
  pass "named MCP servers resolve from mcp-servers.json and an empty list yields none"
)

test_unknown_or_unregistered_mcp_server_refuses() (
  ts_env claude '{"mcp":["ghost"]}'
  printf '%s\n' '{"mcpServers":{"docs":{"command":"docs-mcp"}}}' > "$CONFIG/mcp-servers.json"
  err=$(role_toolset_resolve 2>&1) && fail "an unregistered server must refuse"
  assert_contains "$err" ghost "the refusal must name the server"
  ts_env claude '{"mcp":["docs"]}'
  err=$(role_toolset_resolve 2>&1) && fail "named servers with no registry file must refuse"
  assert_contains "$err" 'mcp-servers.json' "the refusal must name the registry"
  pass "an unregistered MCP server or a missing registry refuses"
)

test_malformed_entries_refuse() (
  for entry in '{"plugins":["bad'"'"'name"]}' '{"disallowed":["a,b"]}' '{"plugins":"keep@mk"}' '{"tools":["read"]}' '{"skills":[1]}'; do
    ts_env claude "$entry"
    err=$(role_toolset_resolve 2>&1) && fail "entry $entry must refuse"
    assert_contains "$err" 'plain strings' "entry $entry must say what is wrong"
  done
  pass "entries with a quote, a comma or the wrong type refuse"
)

test_has_reports_only_present_keys() (
  ts_env claude '{"plugins":[],"disallowed":["Agent"]}'
  role_toolset_has plugins || fail "an empty list is still present"
  role_toolset_has disallowed || fail "disallowed is present"
  ! role_toolset_has mcp || fail "mcp is absent"
  pass "role_toolset_has tells a present key, even an empty list, from an absent one"
)

test_pi_flags_for_tools_extensions_and_skills() (
  ts_env pi '{"tools":"read,grep","extensions":["exts/perm.ts"],"skills":["skills/tdd","@U@/abs-skill"]}'
  mkdir -p "$FM_HOME/exts" "$FM_HOME/skills/tdd" "$U/abs-skill"
  : > "$FM_HOME/exts/perm.ts"
  role_toolset_resolve || fail "a valid Pi entry must resolve"
  assert_equals "--no-extensions --tools 'read,grep' --no-skills --skill '$FM_HOME/skills/tdd' --skill '$U/abs-skill' -e '$FM_HOME/exts/perm.ts' " \
    "$TS_PI_FLAGS" "Pi flags in launch order, relative paths against FM_HOME, absolute paths as given"
  pass "a Pi entry becomes --no-extensions, --tools, --no-skills --skill and -e flags"
)

test_pi_empty_lists_close_discovery_and_missing_paths_refuse() (
  ts_env pi '{"extensions":[],"skills":[]}'
  role_toolset_resolve || fail "empty Pi lists must resolve"
  assert_equals '--no-extensions --no-skills ' "$TS_PI_FLAGS" "empty lists stop discovery and add no allowlist"
  ts_env pi '{"extensions":["exts/missing.ts"]}'
  err=$(role_toolset_resolve 2>&1) && fail "a missing extension must refuse"
  assert_contains "$err" 'exts/missing.ts' "the refusal must name the path"
  ts_env pi '{"skills":["skills/missing"]}'
  err=$(role_toolset_resolve 2>&1) && fail "a missing skill must refuse"
  assert_contains "$err" 'skills/missing' "the refusal must name the path"
  pass "empty Pi lists close discovery and a missing extension or skill path refuses"
)

test_load_reads_the_entry_for_the_launch_harness() (
  ts_env claude ''
  write_unit_policy
  role_toolset_load scout-a || fail "a defined role must load"
  assert_equals '{"disallowed":["Agent"]}' "$TOOLSET_ENTRY" "the role's claude entry"
  ts_env pi ''
  write_unit_policy
  role_toolset_load scout-a || fail "a role of another harness must not refuse"
  assert_equals '' "$TOOLSET_ENTRY" "a role for another harness leaves the entry empty"
  err=$(role_toolset_load nobody 2>&1) && fail "an undefined role must refuse"
  assert_contains "$err" nobody "the refusal must name the role"
  pass "role_toolset_load returns the launch harness's entry and refuses an undefined role"
)

# --- end-to-end helpers -----------------------------------------------------

make_probe() {  # <fakebin> <tool>
  cat > "$1/$2" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --help ]; then
  printf '%s\n' 'Pi 0.84.0' 'Options: --help --tui-mode <mode> --approve'
fi
exit 0
SH
  chmod +x "$1/$2"
}

make_case() {  # <name> <harness> <id>; sets CASE_HOME CASE_PROJ CASE_WT CASE_FAKE CASE_LOG
  local name=$1 harness=$2 id=$3 dir
  dir="$TMP_ROOT/$name"
  CASE_HOME="$dir/home"
  CASE_PROJ="$dir/project"
  CASE_WT="$dir/wt"
  CASE_LOG="$dir/launch.log"
  CASE_FAKE=$(fm_test_make_spawn_fakebin "$dir/fake")
  cat > "$CASE_FAKE/timeout" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -k ]; then shift 2; fi
shift
exec "$@"
SH
  chmod +x "$CASE_FAKE/timeout"
  make_probe "$CASE_FAKE" pi
  fm_test_spawn_home "$CASE_HOME" "$harness"
  fm_git_worktree "$CASE_PROJ" "$CASE_WT" "wt-$name"
  fm_test_spawn_brief "$CASE_HOME" "$id"
  mkdir -p "$CASE_HOME/data/$id"
  printf '{"task":"%s","status":"off","profile":null}\n' "$id" > "$CASE_HOME/data/$id/dispatch-resolution.json"
}

write_policy() {  # <toolsets-json> <roles-json>
  jq -n --argjson ts "$1" --argjson roles "$2" \
    '{rules: [], default: {harness: "claude"}, roles: $roles, toolsets: $ts, modes: {full: ["s"]}, stages: {s: {roles: ($roles | keys)}}}' \
    > "$CASE_HOME/config/crew-dispatch.json"
}

spawn() {  # <id> <spawn flags...>; sets OUT STATUS
  local id=$1
  shift
  : > "$CASE_LOG"
  OUT=$(CLAUDE_CONFIG_DIR="${FM_TEST_CLAUDE_CONFIG_DIR:-}" FM_FAKE_LAUNCH_LOG="$CASE_LOG" FM_FAKE_PANE_LOG='' \
    FM_FAKE_PI_VERSION=0.84.0 GROK_HOME="$CASE_HOME/grok-home" \
    fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$CASE_FAKE" "$id" "$CASE_PROJ" --mode no-mistakes --yolo off "$@")
  STATUS=$?
}

# A relaunch is accepted only when a shell alone holds the pane's foreground;
# the fake pane reports tty "firstmate".
relaunch_spawn() {  # <id>; sets OUT STATUS
  : > "$CASE_LOG"
  cat > "$CASE_FAKE/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  '-t firstmate -o pid=,pgid=,tpgid=,comm=') printf '4242 4242 4242 zsh\n' ;;
  *) exec /bin/ps "$@" ;;
esac
SH
  chmod +x "$CASE_FAKE/ps"
  OUT=$(CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$CASE_LOG" FM_FAKE_PANE_LOG='' GROK_HOME="$CASE_HOME/grok-home" \
    fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$CASE_FAKE" "$1" --relaunch)
  STATUS=$?
}

launch() { fm_test_launch_unframe "$(cat "$CASE_LOG")"; }

# The single-quoted value after <flag> in the launch command.
flag_value() {  # <launch> <flag>
  printf '%s' "$1" | sed -n "s/.* $2 '\\([^']*\\)'.*/\\1/p" | head -n 1
}

CLAUDE_ROLE='{"scout-a":{"harness":"claude","model":"claude-opus-5-5","effort":"high","toolset":"research"}}'
CLAUDE_FLAGS=(--harness claude --model claude-opus-5-5 --effort high --role scout-a --stage s --parent par --pipeline-mode full)

# --- end-to-end cases -------------------------------------------------------

test_claude_launch_carries_the_tool_set_and_a_relaunch_keeps_it() (
  local id=ts-claude-z1 cmd settings mcp mode
  make_case ts-claude claude "$id"
  write_policy '{"research":{"claude":{"plugins":["keep@mk"],"mcp":["docs"],"disallowed":["Agent","WebFetch"]}}}' "$CLAUDE_ROLE"
  printf '%s\n' '{"mcpServers":{"docs":{"command":"docs-mcp","env":{"TOKEN":"x"}}}}' > "$CASE_HOME/config/mcp-servers.json"
  FM_TEST_CLAUDE_CONFIG_DIR="$TMP_ROOT/ts-claude/user-claude"
  mkdir -p "$FM_TEST_CLAUDE_CONFIG_DIR"
  printf '%s\n' '{"enabledPlugins":{"keep@mk":true,"drop@mk":true}}' > "$FM_TEST_CLAUDE_CONFIG_DIR/settings.json"
  spawn "$id" "${CLAUDE_FLAGS[@]}"
  expect_code 0 "$STATUS" "a claude role launch should succeed: $OUT"
  cmd=$(launch)
  settings=$(flag_value "$cmd" --settings)
  assert_equals '{"keep@mk":true,"drop@mk":false}' "$(printf '%s' "$settings" | jq -c .enabledPlugins)" "enabledPlugins in the launch settings"
  assert_equals off "$(printf '%s' "$settings" | jq -r .feedbackDrafts)" "the existing per-launch settings keys must survive"
  assert_equals false "$(printf '%s' "$settings" | jq -r .attribution.sessionUrl)" "the attribution policy must survive"
  mcp="$CASE_HOME/state/$id.role-mcp.json"
  assert_contains "$cmd" "--strict-mcp-config --mcp-config '$(cd "$CASE_HOME/state" && pwd -P)/$id.role-mcp.json'" "strict MCP flags"
  assert_equals '{"mcpServers":{"docs":{"command":"docs-mcp","env":{"TOKEN":"x"}}}}' "$(jq -c . "$mcp")" "the role MCP file"
  mode=$(stat -f '%Lp' "$mcp" 2>/dev/null || stat -c '%a' "$mcp")
  assert_equals 600 "$mode" "the role MCP file copies server env values and must be owner-only"
  assert_equals 'Agent,WebFetch' "$(flag_value "$cmd" --disallowedTools)" "disallowed tools from the tool set"
  assert_contains "$cmd" "--name '$id'" "the variadic tool flags must not swallow later flags"
  relaunch_spawn "$id"
  expect_code 0 "$STATUS" "relaunch should succeed: $OUT"
  cmd=$(launch)
  assert_contains "$cmd" '--strict-mcp-config --mcp-config' "a relaunch must keep the role MCP restriction"
  assert_equals 'Agent,WebFetch' "$(flag_value "$cmd" --disallowedTools)" "a relaunch must keep the role disallowed tools"
  pass "a claude role launch carries the tool set, owner-only MCP file included, and a relaunch keeps it"
)

test_pi_launch_carries_the_tool_set() (
  local id=ts-pi-z2 cmd root
  make_case ts-pi pi "$id"
  write_policy '{"research":{"pi":{"tools":"read,grep","extensions":["exts/perm.ts"],"skills":["skills/tdd"]}}}' \
    '{"scout-p":{"harness":"pi","toolset":"research"}}'
  root="$TMP_ROOT/ts-pi/home"
  mkdir -p "$root/exts" "$root/skills/tdd"
  : > "$root/exts/perm.ts"
  spawn "$id" --harness pi --role scout-p --stage s --parent par --pipeline-mode full
  expect_code 0 "$STATUS" "a pi role launch should succeed: $OUT"
  cmd=$(launch)
  assert_contains "$cmd" " --no-extensions --tools 'read,grep' --no-skills --skill '$root/skills/tdd' -e '$root/exts/perm.ts' -e '$(cd "$root/state" && pwd -P)/$id.pi-ext.ts'" \
    "Pi flags, role extension, then the busy-state extension"
  assert_absent "$CASE_HOME/state/home-summary.json" "FM_SPAWN_SKIP_HOME_SUMMARY=1 must skip the home summary refresh"
  pass "a pi role launch carries explicit extensions, tools and skills and keeps the busy-state extension"
)

test_malformed_entry_refuses_before_any_task_record() (
  local id=ts-bad-z3
  make_case ts-bad claude "$id"
  write_policy '{"research":{"claude":{"plugins":["bad'"'"'name@mk"]}}}' "$CLAUDE_ROLE"
  spawn "$id" "${CLAUDE_FLAGS[@]}"
  expect_code 1 "$STATUS" "a malformed entry must refuse: $OUT"
  assert_absent "$CASE_HOME/state/$id.meta" "a refused tool set must not publish the task"
  assert_equals '' "$(cat "$CASE_LOG")" "a refused tool set must not launch a worker"
  pass "a malformed tool set entry refuses before any task record or launch"
)

test_unknown_mcp_server_refuses_before_any_task_record() (
  local id=ts-ghost-z4
  make_case ts-ghost claude "$id"
  write_policy '{"research":{"claude":{"mcp":["ghost"]}}}' "$CLAUDE_ROLE"
  printf '%s\n' '{"mcpServers":{"docs":{"command":"docs-mcp"}}}' > "$CASE_HOME/config/mcp-servers.json"
  spawn "$id" "${CLAUDE_FLAGS[@]}"
  expect_code 1 "$STATUS" "an unregistered MCP server must refuse: $OUT"
  assert_contains "$OUT" ghost "the refusal must name the server"
  assert_absent "$CASE_HOME/state/$id.meta" "a refused tool set must not publish the task"
  assert_equals '' "$(cat "$CASE_LOG")" "a refused tool set must not launch a worker"
  pass "a tool set naming an unregistered MCP server refuses before any task record or launch"
)

test_plugins_listed_on_unlisted_off || exit 1
test_empty_plugin_list_disables_all_and_absent_key_touches_none || exit 1
test_unreadable_user_settings_refuse || exit 1
test_disallowed_merges_after_existing_exclusions_without_duplicates || exit 1
test_mcp_servers_resolve_from_the_registry || exit 1
test_unknown_or_unregistered_mcp_server_refuses || exit 1
test_malformed_entries_refuse || exit 1
test_has_reports_only_present_keys || exit 1
test_pi_flags_for_tools_extensions_and_skills || exit 1
test_pi_empty_lists_close_discovery_and_missing_paths_refuse || exit 1
test_load_reads_the_entry_for_the_launch_harness || exit 1
test_claude_launch_carries_the_tool_set_and_a_relaunch_keeps_it || exit 1
test_pi_launch_carries_the_tool_set || exit 1
test_malformed_entry_refuses_before_any_task_record || exit 1
test_unknown_mcp_server_refuses_before_any_task_record || exit 1

echo "# all fm-spawn-toolset tests passed"
