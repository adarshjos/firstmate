#!/usr/bin/env bash
# fm-worker-git-lib.sh - the shell line a worker host types into a task
# terminal to take its worktree (`treehouse get` runs git fetch against the
# project's https origin). Sourced by bin/fm-spawn.sh in host mode.
#
# fm_worker_treehouse_get_line <task-id> <token-file-or-empty> prints the line.
# With a token file, the typed shell reads the file itself and gives git the
# token for that one command: GH_TOKEN, GIT_TERMINAL_PROMPT=0, and
# GIT_CONFIG_COUNT/KEY/VALUE settings that reset credential.helper and set it to
# gh. The token text is never in the line, and the global git config is not
# touched. Without a token file only the prompt is turned off, so git fails
# rather than waits at "Username for 'https://github.com':". A token file that
# is empty, a link, not /*/fm-<id>/gh-token, or made of unsafe characters is
# refused with a message on stderr and no line.

fm_worker_treehouse_get_line() {  # <task-id> <token-file-or-empty>
  local id=${1:-} file=${2:-}
  case "$id" in ''|*[!A-Za-z0-9._-]*|[!A-Za-z0-9]*)
    printf 'error: refusing task id %s for the host terminal\n' "$id" >&2
    return 1 ;;
  esac
  if [ -z "$file" ]; then
    printf 'GIT_TERMINAL_PROMPT=0 treehouse get\n'
    return 0
  fi
  case "$file" in
    *[!A-Za-z0-9/._-]*)
      printf 'error: refusing token file for task %s: the path has unsafe characters\n' "$id" >&2
      return 1 ;;
    /*/fm-"$id"/gh-token) ;;
    *)
      printf 'error: refusing token file for task %s: it is not /<root>/fm-%s/gh-token\n' "$id" "$id" >&2
      return 1 ;;
  esac
  if [ -L "$file" ] || [ ! -s "$file" ]; then
    printf 'error: the GitHub token file for %s is missing, a link, or empty\n' "$id" >&2
    return 1
  fi
  printf 'GH_TOKEN="$(command cat -- %s 2>/dev/null)" GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0= GIT_CONFIG_KEY_1=credential.helper GIT_CONFIG_VALUE_1=%s treehouse get\n' \
    "'$file'" "'!gh auth git-credential'"
}
