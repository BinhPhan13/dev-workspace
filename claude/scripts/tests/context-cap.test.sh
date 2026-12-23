#!/usr/bin/env bash
# Self-test for context-cap.sh: feeds fake hook JSON and fake transcripts.
set -u
hook="$(dirname "$0")/../context-cap.sh"
dir=$(mktemp -d)
fail=0

transcript() {  # $1 = input tokens of the last assistant message, $2 = extra trailing line
  printf '%s\n' \
    '{"type":"assistant","isSidechain":false,"message":{"usage":{"input_tokens":1,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}' \
    "{\"type\":\"assistant\",\"isSidechain\":false,\"message\":{\"usage\":{\"input_tokens\":10,\"cache_read_input_tokens\":$(( $1 - 10 )),\"cache_creation_input_tokens\":0}}}" \
    '{"type":"assistant","isSidechain":true,"message":{"usage":{"input_tokens":190000}}}' \
    '{"type":"user","message":{}}' \
    "${2:-}" > "$dir/t.jsonl"
}
run() {  # $1 = event, $2 = extra JSON fields
  jq -nc --arg t "$dir/t.jsonl" --arg e "$1" "{session_id:\"test-$$\", transcript_path:\$t, hook_event_name:\$e} + ${2:-{\}}" | bash "$hook"
}
check() {  # $1 = name, $2 = expected substring ("" = expect no output), $3 = actual
  if { [ -z "$2" ] && [ -z "$3" ]; } || { [ -n "$2" ] && [[ "$3" == *"$2"* ]]; }; then echo "ok   $1"
  else echo "FAIL $1: got '$3'"; fail=1; fi
}
rm -f "/tmp/claude-$USER/scratch/state/ctxcap-test-$$"

transcript 60000    # 30%, under SOFT=40
check "under soft: prompt silent"   ""                    "$(run UserPromptSubmit '{prompt:"hi"}')"
check "under soft: tool silent"     ""                    "$(run PostToolUse)"
transcript 100000   # 50%, between SOFT and HARD=60
check "soft: prompt warns"          '"systemMessage"'     "$(run UserPromptSubmit '{prompt:"hi"}')"
check "soft: tool silent"           ""                    "$(run PostToolUse)"
transcript 140000   # 70%, over HARD
check "hard: tool stops"            '"continue": false'   "$(run PostToolUse)"
check "hard: prompt blocked"        '"decision": "block"' "$(run UserPromptSubmit '{prompt:"hi"}')"
check "hard: subagent report passes" ""                   "$(run UserPromptSubmit '{prompt:"<agent-message from=\"a1\">\nhi\n</agent-message>"}')"
check "hard: background report passes" ""                 "$(run UserPromptSubmit '{prompt:"<task-notification>\nhi\n</task-notification>"}')"
check "hard: reports set no flag"   '"continue": false'   "$(run PostToolUse)"
check "hard: subagent skipped"      ""                    "$(run PostToolUse '{agent_id:"a1"}')"
check "hard: nocap passes"          ""                    "$(run UserPromptSubmit '{prompt:"nocap: hi"}')"
check "hard: nocap flag set"        ""                    "$(run PostToolUse)"
rm -f "/tmp/claude-$USER/scratch/state/ctxcap-test-$$"
check "hard: bare /handoff passes"   ""                    "$(run UserPromptSubmit '{prompt:"/handoff"}')"
check "hard: bare flag set"         ""                    "$(run PostToolUse)"
rm -f "/tmp/claude-$USER/scratch/state/ctxcap-test-$$"
transcript 170000 '{"type":"system","subtype":"compact_boundary"}'
check "after compact: resets"       ""                    "$(run UserPromptSubmit '{prompt:"hi"}')"
check "missing transcript: silent"  ""                    "$(echo '{"session_id":"x","hook_event_name":"PostToolUse","transcript_path":"/nope"}' | bash "$hook")"

rm -rf "$dir"
exit $fail
