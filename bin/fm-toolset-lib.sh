#!/usr/bin/env bash
# fm-toolset-lib.sh - apply a role's toolset entry to a worker launch.
#
# Sourced by bin/fm-spawn.sh, whose header owns the toolset contract and the
# launch placeholders these results feed. Callers set HARNESS, STAGE_TOOLSET,
# TOOLSET_ENTRY, EXCLUDE_TOOLS, CONFIG, FM_HOME and SCRIPT_DIR first.

fm_toolset_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

# role_toolset_resolve: apply the role's toolset entry (TOOLSET_ENTRY, the
# policy's <harness> object) to this launch. Sets TS_CLAUDE_SETTINGS (settings
# JSON keys with a leading comma), TS_MCP_JSON, TS_PI_FLAGS, and appends the
# role's Claude disallowed names to EXCLUDE_TOOLS. A key left out constrains
# nothing; an empty list removes everything of that kind. Refuses (non-zero,
# reason on stderr) before any task record exists.
role_toolset_resolve() {
  local e=$TOOLSET_ENTRY bad p item installed list reg
  bad=$(jq -r --arg q "'" '
    def plain: type == "string" and test("^[^\u0000-\u001f\u007f]+$") and (contains($q) | not);
    def strs: type == "array" and all(.[]; plain and (contains(",") | not));
    [(.plugins, .mcp, .disallowed, .extensions, .skills) | select(. != null) | select(strs | not)]
      + [.tools | select(. != null) | select(plain | not)] | length' <<<"$e") || bad=1
  [ "${bad:-0}" -eq 0 ] || { echo "error: toolset $STAGE_TOOLSET: plugins, mcp, disallowed, extensions and skills must be lists of plain strings (no quote or comma) and tools one such string" >&2; return 1; }
  case "$HARNESS" in
  claude)
    if role_toolset_has plugins; then
      p=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json
      installed='{}'
      [ ! -f "$p" ] || installed=$(jq -c '.enabledPlugins // {} | if type == "object" then . else {} end' "$p") \
        || { echo "error: toolset $STAGE_TOOLSET: cannot read the installed plugins from $p" >&2; return 1; }
      list=$(jq -c --argjson i "$installed" '
        .plugins as $w
        | ([$i | keys_unsorted[] | {(.): (. as $k | any($w[]; . == $k))}] | add // {})
          + ([$w[] | select(. as $k | $i | has($k) | not) | {(.): true}] | add // {})' <<<"$e") || return 1
      case "$list" in *[!A-Za-z0-9._@:{}\",-]*) echo "error: toolset $STAGE_TOOLSET: a plugin name has characters outside letters, digits and . _ @ : -" >&2; return 1 ;; esac
      TS_CLAUDE_SETTINGS=",\"enabledPlugins\":$list"
    fi
    if role_toolset_has mcp; then
      reg='{}'
      if [ "$(jq '.mcp | length' <<<"$e")" -gt 0 ]; then
        [ -f "$CONFIG/mcp-servers.json" ] || { echo "error: toolset $STAGE_TOOLSET names MCP servers but $CONFIG/mcp-servers.json is missing" >&2; return 1; }
        reg=$(jq -c '.mcpServers // {}' "$CONFIG/mcp-servers.json") || return 1
      fi
      TS_MCP_JSON=$(jq -c --argjson r "$reg" '{mcpServers: ([.mcp[] | . as $n | if ($r | has($n)) then {($n): $r[$n]} else error("MCP server \($n) is not in mcp-servers.json") end] | add // {})}' <<<"$e" 2>&1) \
        || { echo "error: toolset $STAGE_TOOLSET: ${TS_MCP_JSON#jq: error*: }" >&2; return 1; }
    fi
    while IFS= read -r item; do
      [ -n "$item" ] || continue
      case ",$EXCLUDE_TOOLS," in *",$item,"*) ;; *) EXCLUDE_TOOLS="${EXCLUDE_TOOLS:+$EXCLUDE_TOOLS,}$item" ;; esac
    done <<<"$(jq -r '(.disallowed // [])[]' <<<"$e")"
    ;;
  pi | pi-signed)
    ! role_toolset_has extensions || TS_PI_FLAGS="--no-extensions "
    ! role_toolset_has tools || TS_PI_FLAGS="$TS_PI_FLAGS--tools $(fm_toolset_quote "$(jq -r .tools <<<"$e")") "
    if role_toolset_has skills; then
      TS_PI_FLAGS="$TS_PI_FLAGS--no-skills "
      role_toolset_pi_paths skills --skill skill || return 1
    fi
    role_toolset_pi_paths extensions -e extension || return 1
    ;;
  esac
}

# role_toolset_load <role>: set TOOLSET_ENTRY to the role's entry for HARNESS
# (left empty when the role belongs to another harness). Refuses when the
# policy cannot give it, so a restricted role never launches unrestricted.
role_toolset_load() {
  local prof
  prof=$("$SCRIPT_DIR/fm-pipeline-policy.sh" query role "$1" --file "$CONFIG/crew-dispatch.json" 2>&1) \
    || { echo "error: role $1: $prof" >&2; return 1; }
  [ "$(jq -r .harness <<<"$prof")" = "$HARNESS" ] || return 0
  TOOLSET_ENTRY=$("$SCRIPT_DIR/fm-pipeline-policy.sh" query toolset "$1" --file "$CONFIG/crew-dispatch.json" 2>&1) \
    || { echo "error: role $1 toolset: $TOOLSET_ENTRY" >&2; TOOLSET_ENTRY=; return 1; }
}

role_toolset_has() { [ "$(jq --arg k "$1" 'has($k)' <<<"$TOOLSET_ENTRY")" = true ]; }

# role_toolset_pi_paths <key> <flag> <noun>: append "<flag> <path>" to
# TS_PI_FLAGS for each path in the entry's <key> list (relative to FM_HOME).
# An extension must be a file; a skill may be a directory.
role_toolset_pi_paths() {
  local item p
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    case "$item" in /*) p=$item ;; *) p=$FM_HOME/$item ;; esac
    case $3 in extension) [ -f "$p" ] ;; *) [ -e "$p" ] ;; esac \
      || { echo "error: toolset $STAGE_TOOLSET: $3 path $item does not exist ($p)" >&2; return 1; }
    TS_PI_FLAGS="$TS_PI_FLAGS$2 $(fm_toolset_quote "$p") "
  done <<<"$(jq -r --arg k "$1" '(.[$k] // [])[]' <<<"$TOOLSET_ENTRY")"
}
