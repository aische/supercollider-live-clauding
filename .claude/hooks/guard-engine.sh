#!/bin/bash
# PreToolUse hook: on a song branch (named song/...), asks before Claude edits
# an engine file (anything outside song/ and .notes/). Engine changes belong on
# main or on an engine branch.
root="${CLAUDE_PROJECT_DIR:-$(cd "$(dirname "$0")/../.." && pwd)}"
input=$(cat)
branch=$(git -C "$root" branch --show-current 2>/dev/null)
case $branch in song/*) ;; *) exit 0 ;; esac
file=$(jq -r '.tool_input.file_path // .tool_input.notebook_path // ""' <<<"$input")
case $file in
    "$root"/song/*|"$root"/.notes/*) exit 0 ;;
    "$root"/*) ;;
    *) exit 0 ;;
esac
jq -n --arg reason "${file#"$root"/} is part of the engine, and this is the song branch $branch. Engine changes usually belong on main." \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $reason}}'
