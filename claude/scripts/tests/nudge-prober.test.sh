#!/usr/bin/env bash
# Self-test for nudge-prober.sh: feeds fake hook JSON.
set -u
hook="$(dirname "$0")/../nudge-prober.sh"
fail=0
run() {  # $1 = event, $2 = extra JSON fields
  jq -nc --arg e "$1" "{session_id:\"test-$$\", hook_event_name:\$e, tool_name:\"Bash\"} + ${2:-{\}}" | NUDGE_PROBER_LIMIT=3 bash "$hook"
}
check() {  # $1 = name, $2 = expected substring ("" = expect no output), $3 = actual
  if { [ -z "$2" ] && [ -z "$3" ]; } || { [ -n "$2" ] && [[ "$3" == *"$2"* ]]; }; then echo "ok   $1"
  else echo "FAIL $1: got '$3'"; fail=1; fi
}

run UserPromptSubmit >/dev/null
check "run 1 silent"          ""                   "$(run PostToolUse)"
check "subagent not counted"  ""                   "$(run PostToolUse '{agent_id:"a1"}')"
check "failed run 2 silent"   ""                   "$(run PostToolUseFailure)"
check "run 3 fires"           '"additionalContext"' "$(run PostToolUse)"
check "run 4 silent (once)"   ""                   "$(run PostToolUse)"
run UserPromptSubmit >/dev/null
check "reset: run 1 silent"   ""                   "$(run PostToolUse)"
rm -f "/tmp/claude-$USER/scratch/state/probe-count-test-$$"
exit $fail
