#!/bin/bash
# Read the JSON payload piped by Claude Code
PAYLOAD=$(cat)
EVENT_TYPE=$1
ICON="$HOME/.local/share/icons/claude-code.png"
TIMEOUT_MS=10000

# Long text -> first 2 lines, …, last line: keeps both the opening summary and a closing question
short() { awk 'NF { l[++n] = substr($0, 1, 200) } END { if (n <= 3) for (i = 1; i <= n; i++) print l[i]; else print l[1] "\n" l[2] "\n…\n" l[n] }'; }

if [ "$EVENT_TYPE" = "stop" ]; then
    # Stop fires only in the main session; stay quiet while subagents/background tasks still run
    [ "$(echo "$PAYLOAD" | jq '.background_tasks // [] | length')" = 0 ] || exit 0
    MSG=$(echo "$PAYLOAD" | jq -r '.last_assistant_message // "Task completed."' | short)
    notify-send -t "$TIMEOUT_MS" -i "$ICON" -a "Claude Code" "Task Finished" "$MSG"
fi
