#!/usr/bin/env bash
# Claude Code hook for PostToolUse + UserPromptSubmit: context-usage cap.
#
# Context % = input + cache tokens of the last main-session assistant message
# in the transcript, over a 200k window (1M context is disabled in settings).
#
#   UserPromptSubmit, >=SOFT: show the user a warning (Claude doesn't see it).
#   UserPromptSubmit, >=HARD: block the prompt unless it is /handoff or starts
#     with "nocap:"; both set a per-session flag. Reports from subagents and
#     background commands also arrive as prompts: they pass, flag unchanged.
#   PostToolUse, >=HARD: stop Claude, unless the flag is set
#     (reply "nocap: finish the current edit" to let it continue).
#
# Subagents are skipped: they have their own context, and their final report
# is what lands in the main session anyway.
# Keep HARD <= 70: past that there's too little room left to write a good handoff.
SOFT=40 HARD=60 WINDOW=200000

input=$(cat)
[ -n "$(jq -r '.agent_id // empty' <<<"$input")" ] && exit 0
event=$(jq -r '.hook_event_name' <<<"$input")
session=$(jq -r '.session_id' <<<"$input")
transcript=$(jq -r '.transcript_path // empty' <<<"$input")
flag="/tmp/claude-$USER/scratch/state/ctxcap-$session"

# Newest-first; a compact boundary newer than any usage means context was just reset.
tokens=$(tac "$transcript" 2>/dev/null | jq -nR 'first(inputs | fromjson?
  | select(.subtype == "compact_boundary"
      or (.type == "assistant" and .isSidechain != true and .message.usage != null)))
  | if .subtype == "compact_boundary" then 0
    else .message.usage | (.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0) end')
pct=$(( ${tokens:-0} * 100 / WINDOW ))
msg="Context at ${pct}%. Run /handoff (or prefix a prompt with nocap: to override)"

case "$event" in
  PostToolUse)
    if (( pct >= HARD )) && [ ! -e "$flag" ]; then
      jq -n --arg r "$msg" '{continue: false, stopReason: $r}'
    fi ;;
  UserPromptSubmit)
    prompt=$(jq -r '.prompt' <<<"$input")
    if (( pct >= HARD )); then
      case "$prompt" in
        /handoff* | nocap:*) mkdir -p "${flag%/*}" && touch "$flag" ;;
        "<agent-message"* | "<task-notification"*) ;;   # sent by Claude Code, not the user: a block would lose the report
        *) jq -n --arg r "$msg" '{decision: "block", reason: $r}' ;;
      esac
    elif (( pct >= SOFT )); then
      jq -n --arg m "⚠ Context at ${pct}%, consider wrapping up" '{systemMessage: $m}'
    fi ;;
esac
exit 0
