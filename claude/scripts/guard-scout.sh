#!/usr/bin/env bash
# Main agent only: caps how much Read and Bash put in context; web always goes to scout. Subagents (agent_id set) pass through.
# One read over SOFT_LIMIT: blocked. Total over SOFT_LIMIT: allowed, with a reminder to use scout, unless the file is almost finished.
# Total over HARD_LIMIT: blocked until the user replies.
# Both totals restart on a user prompt or file edit; the soft one also on a scout call or a reminder.
# A user prompt starting with "rread:" turns all of this off, except for web, until the user's next prompt.
set -euo pipefail

command -v jq &>/dev/null || exit 0

SCOUT_COST=6000    # bytes per scout call, prompt + reply (measured Dec 2026)
SOFT_LIMIT=13000   # ~2x SCOUT_COST
HARD_LIMIT=40000   # ~3x SOFT_LIMIT
ASK_USER="Reading more is now the user's decision. End your turn with a short message to them: what you know so far, what is left to read and roughly how many KB, and whether you suggest reading it yourself or giving it to scout. Tell them that a reply starting with 'rread:' lets you read all of it without stopping again; any other reply allows the same amount once more. After 'rread:', read only what you listed."
OUT_DIR=${GUARD_OUT_DIR:-/tmp/claude-$USER/scratch/bash-out}     # GUARD_* are for the test only
STATE_DIR=${GUARD_STATE_DIR:-/tmp/claude-$USER/scratch/state}

BINARY_EXTS=(png jpg jpeg gif webp pdf zip gz ico 'woff*' ttf ipynb)   # never counted as text

# save_totals <totals file> <soft total> <hard total>
save_totals() { { echo "$2 $3" > "$1"; } 2>/dev/null || true; }

# load_totals <totals file>: sets SOFT_TOTAL and HARD_TOTAL, 0 when missing
load_totals() {
  SOFT_TOTAL=0 HARD_TOTAL=0
  { read -r SOFT_TOTAL HARD_TOTAL < "$1"; } 2>/dev/null || true
}

# whole KB, rounded up, so a size just over a limit never prints as the limit itself
kb() { echo "$(( ($1 + 999) / 1000 )) KB"; }

# count_read <bytes> <totals file> <bytes of the file left after this read> [saved Bash output]
# Fits: adds the read to both totals and prints the reminder if one is due. Otherwise prints why not and returns 1.
count_read() {
  [[ ! -e "$2.rread" ]] || return 0

  load_totals "$2"
  local size=$1 left=$3 saved=${4:-}
  local new_soft=$((SOFT_TOTAL + size)) new_hard=$((HARD_TOTAL + size))
  local advice="If you only need an answer, ask scout. If you need a few lines, find them with rg. If you need the exact text, use Read in sections of up to $(kb $SOFT_LIMIT)."

  # checked first: a read over both limits gets this text
  if (( size > SOFT_LIMIT )); then
    if [[ -n "$saved" ]]; then
      echo "The command ran, don't rerun it: its $(kb "$size") output is over the $(kb $SOFT_LIMIT) limit for one read, so it was saved to $saved. $advice"
    else
      echo "Nothing was read: this is $(kb "$size"), over the $(kb $SOFT_LIMIT) limit for one read. $advice"
    fi
    return 1
  fi

  if (( new_hard > HARD_LIMIT )); then
    local opening="Nothing was read:"
    [[ -z "$saved" ]] || opening="The command ran, don't rerun it: its output was saved to $saved."
    echo "$opening $(kb "$size") more would bring you to $(kb "$new_hard") since the user's last message, over the $(kb $HARD_LIMIT) limit. $ASK_USER"
    return 1
  fi

  # little of the file left: let Claude finish it, the next read gets the reminder
  if (( new_soft > SOFT_LIMIT && (left == 0 || left > SCOUT_COST) )); then
    local rest=""
    (( left == 0 )) || rest=", and $(kb "$left") of this file is left"
    echo "You have read $(kb "$new_soft") yourself$rest. For what comes next: if you need the exact text or are almost done reading, keep going. If you only need an answer, ask scout."
    new_soft=0
  fi
  save_totals "$2" "$new_soft" "$new_hard"
}

# --show <output file> <totals file>: called by the rewritten Bash command (see the Bash case) once it has run; prints its output if it fits
if [[ "${1:-}" == --show ]]; then
  if REASON=$(count_read "$(wc -c < "$2")" "$3" 0 "$2"); then
    cat "$2"
    if [[ -n "$REASON" ]]; then
      [[ -z "$(tail -c 1 "$2")" ]] || echo   # the reminder starts on its own line
      echo "$REASON"
    fi
    rm -f "$2"
  else
    echo "$REASON"
  fi
  exit 0
fi

INPUT=$(cat)
printf '%s' "$INPUT" | jq -e . >/dev/null 2>&1 || exit 0  # malformed input → fail open

field() { printf '%s' "$INPUT" | jq -r "$1 // \"\""; }

[[ -n "$(field .agent_id)" ]] && exit 0

SESSION=$(field .session_id)
TOTALS_FILE=$STATE_DIR/read-bytes-${SESSION:-none}   # "<soft total> <hard total>"
mkdir -p "$STATE_DIR" 2>/dev/null || true

# ---------- helpers ----------

# expands ~, relative → under the call's cwd
resolve_path() {
  case "$1" in
    "~/"*) printf '%s\n' "$HOME/${1#"~/"}" ;;
    /*)    printf '%s\n' "$1" ;;
    *)     printf '%s\n' "$(field .cwd)/$1" ;;
  esac
}

is_binary() {
  local ext
  for ext in "${BINARY_EXTS[@]}"; do [[ "$1" == *.$ext ]] && return 0; done
  return 1
}

# bytes of the lines a Read call asks for: $1 = file, $2 = offset, $3 = limit (both may be empty)
section_bytes() {
  if [[ -n "$3" ]]; then
    tail -n "+${2:-1}" "$1" | head -n "$3" | wc -c || true  # head closes the pipe early → SIGPIPE under pipefail
  else
    tail -n "+${2:-1}" "$1" | wc -c
  fi
}

# bytes after the last line a Read call asks for: $1 = file, $2 = offset, $3 = limit (both may be empty)
bytes_after_section() {
  local first=${2:-1}
  [[ -n "$3" ]] || { echo 0; return; }
  (( first > 0 )) || first=1
  tail -n "+$((first + $3))" "$1" | wc -c
}

# ---------- events ----------

if [[ "$(field .hook_event_name)" == UserPromptSubmit ]]; then
  case "$(field .prompt)" in
    "<agent-message"* | "<task-notification"*) exit 0 ;;   # sent by Claude Code: only the user's own prompts change the limits
    rread:*) touch "$TOTALS_FILE.rread" 2>/dev/null || true ;;
    *) rm -f "$TOTALS_FILE.rread" ;;
  esac
  save_totals "$TOTALS_FILE" 0 0
  exit 0
fi

case "$(field .tool_name)" in
  Edit|Write|NotebookEdit)
    save_totals "$TOTALS_FILE" 0 0
    ;;
  Agent)
    [[ "$(field .tool_input.subagent_type)" == scout ]] || exit 0
    load_totals "$TOTALS_FILE"
    save_totals "$TOTALS_FILE" 0 "$HARD_TOTAL"
    ;;
  Read)
    FILE=$(resolve_path "$(field .tool_input.file_path)")
    [[ -f "$FILE" ]] || exit 0
    is_binary "$FILE" && exit 0

    OFFSET=$(field .tool_input.offset)
    LIMIT=$(field .tool_input.limit)
    SECTION=$(section_bytes "$FILE" "$OFFSET" "$LIMIT")
    LEFT=$(bytes_after_section "$FILE" "$OFFSET" "$LIMIT")
    if ! REASON=$(count_read "$SECTION" "$TOTALS_FILE" "$LEFT"); then
      echo "$REASON" >&2
      exit 2
    fi
    # no permissionDecision: that would bypass the user's permission prompts
    [[ -z "$REASON" ]] || jq -nc --arg m "$REASON" '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $m}}'
    ;;
  Bash)
    # The output size is only known after running, so the command is rewritten to save its output to a file, printed only if it fits.
    # No permissionDecision is set, so the user's permission prompts still apply. Background commands already write to a file.
    # shortcut: auto mode rejects a changed command (curl, git push…) once, then the model resends it; allow rules like Bash(git status:*) won't match, add a bypass if the user gets any
    # The EXIT trap shows output even when the command calls `exit`. shortcut: a command with its own EXIT trap that calls `exit` prints nothing; its output stays in the file
    CMD=$(field .tool_input.command)
    [[ -n "$CMD" ]] || exit 0
    [[ "$(field .tool_input.run_in_background)" == true ]] && exit 0
    if ! { mkdir -p "$OUT_DIR" && F=$(mktemp "$OUT_DIR/XXXXXX.out"); } 2>/dev/null; then
      echo "/tmp is not writable, ask the user to fix it." >&2
      exit 2
    fi

    # shell-quoted: the paths are pasted into the wrapper text
    F=$(printf '%q' "$F")
    T=$(printf '%q' "$TOTALS_FILE")
    HOOK=$(printf '%q' "$(realpath "${BASH_SOURCE[0]}")")
    # _gs keeps the command's exit code; _gdone stops the trap from printing a second time
    WRAPPED="_guard_show() { _gs=\$?; [ -n \"\${_gdone:-}\" ] || { _gdone=1; bash $HOOK --show $F $T; }; return \$_gs; }
trap _guard_show EXIT
{
$CMD
} > $F 2>&1
_guard_show"
    # updatedInput replaces the whole tool_input, so every other field is copied through
    printf '%s' "$INPUT" | jq -c --arg c "$WRAPPED" '{hookSpecificOutput: {hookEventName: "PreToolUse", updatedInput: (.tool_input | .command = $c)}}'
    ;;
  WebSearch|WebFetch)
    cat >&2 <<'EOF'
SCOUT REQUIRED: web content size is unknown before fetching.
Spawn Agent(subagent_type="scout"), one per question, independent ones in ONE message so they run in parallel. Prompt each with:
  "QUESTION: <what you need>. FOR: <what the answer is for>. SCOPE: <url / query>. LENGTH: <e.g. under 200 words>."
EOF
    exit 2
    ;;
esac
exit 0
