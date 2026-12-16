#!/bin/bash
# PostToolUse hook: after Claude writes a file in song/ (Edit/Write, or a Bash
# command that names files in song/), waits until the engine has applied it and
# hands the result (its status lines) back to Claude.
root="${CLAUDE_PROJECT_DIR:-$(cd "$(dirname "$0")/../.." && pwd)}"
input=$(cat)
tool=$(jq -r '.tool_name // ""' <<<"$input")
files=()
if [ "$tool" = Bash ]; then
    # The song files the command names. A command that only reads them gets
    # no report: below, only fresh results and errors are passed on.
    command=$(jq -r '.tool_input.command // ""' <<<"$input")
    while IFS= read -r path; do
        files+=("$root/$path")
    done < <(grep -oE 'song/(tempo\.txt|(synths|fx|patterns)/[A-Za-z0-9_]+\.scd)' <<<"$command" | sort -u)
    [ ${#files[@]} -gt 0 ] || exit 0
else
    file=$(jq -r '.tool_input.file_path // ""' <<<"$input")
    case $file in "$root"/song/*) files=("$file") ;; *) exit 0 ;; esac
fi
pgrep -x sclang >/dev/null || exit 0

answer=$("$root/bin/sc" wait "${files[@]}" 2>&1)
code=$?
if [ "$tool" = Bash ]; then
    [ $code -eq 3 ] && exit 0
    # keep timeouts, errors, and lines loaded in the last 3 seconds (column 4 = age)
    answer=$(awk -F'\t' '/^TIMEOUT/ || $2 == "error" || ($4 != "" && $4 < 3)' <<<"$answer")
fi
case $answer in "" | "not loaded by the engine"*) exit 0 ;; esac
case $code in
    0) heading="Engine: applied." ;;
    3) heading="Engine: main.scd is not running; the change applies when it starts." ;;
    *) heading="Engine: NOT applied (error or timeout). The previous version keeps playing; fix the file and save again." ;;
esac
jq -n --arg context "$heading"$'\n'"$answer" \
    '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $context}}'
