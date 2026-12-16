#!/bin/bash
# UserPromptSubmit hook: adds the branch, the engine's status and the song brief
# to every prompt, so Claude starts each request knowing the song's state.
root="${CLAUDE_PROJECT_DIR:-$(cd "$(dirname "$0")/../.." && pwd)}"
cd "$root" || exit 0

echo "[song context, added by .claude/hooks/song-context.sh]"
echo "Branch: $(git branch --show-current 2>/dev/null)"
if pgrep -x sclang >/dev/null && bin/sc eval 1 >/dev/null 2>&1; then
    echo "Engine: running. status.txt:"
    cat status.txt 2>/dev/null
else
    echo "Engine: not running (main.scd not started). Saved changes apply when it starts."
fi
echo
echo "song/song.md:"
cat song/song.md 2>/dev/null
exit 0
