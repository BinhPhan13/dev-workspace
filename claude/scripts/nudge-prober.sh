#!/usr/bin/env bash
# Counts main-session Bash runs per user prompt; at the Nth run, reminds Claude to stop and propose prober.
# UserPromptSubmit resets the count, PostToolUse/PostToolUseFailure(Bash) increment it. Subagents (agent_id set) are skipped.
command -v jq &>/dev/null || exit 0
input=$(cat)
[ -n "$(jq -r '.agent_id // empty' <<<"$input" 2>/dev/null)" ] && exit 0
event=$(jq -r '.hook_event_name // empty' <<<"$input" 2>/dev/null)
session=$(jq -r '.session_id // "none"' <<<"$input" 2>/dev/null)
file="/tmp/claude-$USER/scratch/state/probe-count-$session"
limit=${NUDGE_PROBER_LIMIT:-3}

case "$event" in
  UserPromptSubmit) rm -f "$file" ;;
  PostToolUse|PostToolUseFailure)  # failed runs fire only PostToolUseFailure
    n=$(( $(cat "$file" 2>/dev/null || echo 0) + 1 ))
    mkdir -p "${file%/*}"
    echo "$n" > "$file"
    [ "$n" -eq "$limit" ] || exit 0  # fire once per user message
    msg="Investigation check: ${n} Bash runs since the user's last message. If you are investigating (debugging, or checking a claim) rather than carrying out an approved build or fix: stop now. Don't run another probe. Tell the user what's known, list the competing hypotheses, and propose handing one to prober. If this is normal build/test work, continue."
    jq -n --arg m "$msg" --arg e "$event" '{hookSpecificOutput: {hookEventName: $e, additionalContext: $m}}'
    ;;
esac
exit 0
