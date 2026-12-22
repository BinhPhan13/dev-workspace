#!/usr/bin/env bash
# Main agent only: caps how much Read and Bash put in context before it edits or calls a scout (Haiku) subagent; web always goes to scout.
# Soft limit: blocks one read and advises scout; its total restarts on a user prompt, a file edit, a scout call, and each time it blocks.
# Hard limit: blocks until the user replies; its total restarts only on a user prompt or a file edit, so a long build isn't interrupted.
# Exit 2 + stderr → Claude Code shows reason to model. Subagents (agent_id set) pass through.
set -euo pipefail

command -v jq &>/dev/null || exit 0

SOFT_LIMIT=7000    # bytes, ~2k tokens; a scout call itself costs ~2 KB of prompt and reply, so a much lower limit saves little
HARD_LIMIT=20000   # bytes; enough to review a mid-sized change without asking
ADVICE="Pick what fits: (1) You need an answer, not the exact text: give scout the question and the path. This is the default, even for questions about code. (2) You need specific lines: find them with rg or grep and read only those. (3) You will edit, review, debug or follow this exact text: say which part and why in one line, then read that part yourself in sections under the limit. This notice may come back while you do; finish the part anyway. If it takes more than $((HARD_LIMIT / 1000)) KB in total, ask the user first."
ASK_USER="Reading more is now the user's decision. End your turn with a short message to them: what you know so far, what is left to read and roughly how many KB, and whether you suggest reading it yourself or giving it to scout. The limit lifts when they reply."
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

# count_read <bytes> <totals file>: adds a read to both totals if it fits; otherwise prints why not and returns 1
count_read() {
  load_totals "$2"
  local size=$1
  local new_soft=$((SOFT_TOTAL + size)) new_hard=$((HARD_TOTAL + size))

  # a single read over the soft limit always gets the scout advice, even when it is also over the hard one
  if (( size <= SOFT_LIMIT && new_hard > HARD_LIMIT )); then
    echo "$size bytes would bring you to $new_hard since the user's last message (hard limit $HARD_LIMIT). $ASK_USER"
    return 1
  fi
  if (( new_soft > SOFT_LIMIT )); then
    echo "$size bytes would bring you to $new_soft since your last edit or scout call (limit $SOFT_LIMIT). $ADVICE"
    save_totals "$2" 0 "$HARD_TOTAL"
    return 1
  fi
  save_totals "$2" "$new_soft" "$new_hard"
}

# --show <output file> <totals file>: called by the rewritten Bash command (see the Bash case) once it has run; prints its output if it fits both limits
if [[ "${1:-}" == --show ]]; then
  if REASON=$(count_read "$(wc -c < "$2")" "$3"); then
    cat "$2"
    rm -f "$2"
  else
    echo "[READ LIMIT: the command ran, don't rerun it; its output is saved at $2. $REASON]"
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

# ---------- events ----------

if [[ "$(field .hook_event_name)" == UserPromptSubmit ]]; then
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

    SECTION=$(section_bytes "$FILE" "$(field .tool_input.offset)" "$(field .tool_input.limit)")
    REASON=$(count_read "$SECTION" "$TOTALS_FILE") && exit 0
    echo "READ LIMIT: nothing was read. $REASON" >&2
    exit 2
    ;;
  Bash)
    # Cap the real output instead of guessing from the command text: rewrite the command (PreToolUse updatedInput) so its
    # output goes to a file, printed only when it fits the running total. No permissionDecision is set, so the user's permission prompts are untouched.
    # Background commands are left alone: Claude Code already writes their output to a file, and reading it is capped by Read/Bash.
    # shortcut: in auto mode a reviewed command (curl, git push…) is rejected once because the hook changed it; the model resends it
    # shortcut: permission allow rules like Bash(git status:*) won't match the wrapped text; the user has none, add a bypass if they do
    # The size check also runs from an EXIT trap, so a command that calls `exit` still shows its output.
    # shortcut: a command that sets its own EXIT trap and then calls `exit` prints nothing, its output stays in the file; fix if it shows up
    # shortcut: if /tmp fills up mid-command, output is cut off silently; ignore unless it happens
    # shortcut: the output dir is cleaned only for printed outputs (big ones stay); the user clears it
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
  "QUESTION: <what you need>. SCOPE: <url / query>."
EOF
    exit 2
    ;;
esac
exit 0
