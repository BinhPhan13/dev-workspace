#!/usr/bin/env bash
# Regression test for guard-scout.sh. Usage: bash guard-scout.test.sh   (HOOK=/path/to/script to test another copy)
# Read/Web cases check the hook's exit code. Bash cases check the hook's JSON, then run the rewritten command with bash.
# Fixtures live in a fresh mktemp dir under /tmp/claude-$USER/scratch/tests and are never deleted by this script; clear /tmp yourself.
# The hook runs from "/" while the JSON cwd points at the fixtures, and HOME=$FX so "~/" paths resolve there.
HOOK=${HOOK:-$(dirname -- "$(realpath "$0")")/../guard-scout.sh}
mkdir -p /tmp/claude-$USER/scratch/tests && FX=$(mktemp -d /tmp/claude-$USER/scratch/tests/guard-scout.XXXXXX)
PASS=0 FAIL=0 SLOW=0
export GUARD_STATE_DIR=$FX/state   # keeps the real session totals out of the test

# ---------- fixtures ----------
cd "$FX" || exit 1
seq -f "line %g" 1 5000 > big.txt
printf 'one\ntwo\nthree\nfour\nfive\n' > small.txt
seq -f "medium line %g xxxxxxxxxxxxxxxxxxxx" 1 250 > m1.txt   # ~8.7KB each: fine alone, > 7000 alone (unused)
cp m1.txt m2.txt
mkdir 'sp ace' sub smalldir nbdir repo state
cp big.txt 'sp ace/big.txt'; cp big.txt sub/big.txt; cp small.txt sub/small.txt
cp small.txt smalldir/a.txt
head -c 200000 /dev/urandom > big.zip                          # extension is all that matters
cp big.txt big.ipynb; cp big.txt nbdir/big.ipynb
printf 'import sys\nprint(sys.argv)\n' > script.py
(
  cd repo || exit 1
  git init -q . && git config user.email t@t && git config user.name t
  seq -f "original line %g xxxxxxxxxxxxxxxxxxxx" 1 500 > a.txt; printf 'a\nb\nc\n' > small.txt
  git add . && git commit -qm init
  seq -f "changed line %g xxxxxxxxxxxxxxxxxxxxx" 1 500 > a.txt; printf 'd\n' >> small.txt  # uncommitted: a.txt ~1000 lines, small.txt 1 line
) >/dev/null 2>&1

# ---------- helpers ----------
# t <expected-exit> <json>: run the hook; exit 2 must also carry the READ LIMIT or SCOUT REQUIRED message
t() {
  local want=$1 json=$2 got err label t0 ms
  label=$(printf '%s' "$json" | jq -c . 2>/dev/null || printf '%s' "$json"); label=${label//$FX/FX}
  t0=$(date +%s%N)
  err=$(cd / && printf '%s' "$json" | HOME=$FX bash "$HOOK" 2>&1 >/dev/null); got=$?
  ms=$(( ($(date +%s%N) - t0) / 1000000 ))
  (( ms > 1000 )) && { SLOW=$((SLOW + 1)); echo "SLOW ${ms}ms $label"; }
  if (( got == want )) && { (( want != 2 )) || [[ "$err" == "SCOUT REQUIRED:"* || "$err" == "READ LIMIT:"* ]]; }; then
    PASS=$((PASS + 1)); echo "PASS exit=$got $label"
  else
    FAIL=$((FAIL + 1)); echo "FAIL want=$want got=$got $label"
  fi
}
# b <exit> <command> [cwd under FX]: a Bash tool call
b() { t "$1" "$(jq -nc --arg c "$2" --arg d "$FX${3:+/$3}" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}')"; }
# x <exit> <Tool> <tool_input json> [cwd under FX]: any other tool call
x() { t "$1" "$(jq -nc --arg n "$2" --argjson i "$3" --arg d "$FX${4:+/$4}" '{tool_name:$n,cwd:$d,tool_input:$i}')"; }

# ---------- Read ----------
x 2 Read "{\"file_path\":\"$FX/big.txt\"}"
x 0 Read "{\"file_path\":\"$FX/small.txt\"}"
x 0 Read "{\"file_path\":\"$FX/big.txt\",\"limit\":100}"
x 0 Read "{\"file_path\":\"$FX/big.txt\",\"limit\":200}"
x 0 Read "{\"file_path\":\"$FX/big.txt\",\"offset\":4900}"          # offset alone: only the tail counts
x 2 Read "{\"file_path\":\"~/big.txt\"}"                      # ~ expands to HOME (= FX)
x 0 Read "{\"file_path\":\"$FX/nope.txt\"}"                   # missing file
x 0 Read "{\"file_path\":\"$FX/big.ipynb\"}"                  # ipynb is never counted
x 2 Read "{\"file_path\":\"big.txt\"}"                        # NEW (1): relative path resolves against cwd (old: against the hook's own dir -> allowed)
# ---------- Web, other tools, pass-through ----------
x 2 WebSearch '{"query":"q"}'
x 2 WebFetch '{"url":"https://example.com","prompt":"p"}'
x 0 Edit '{"file_path":"/x"}'
t 0 "$(jq -nc --arg d "$FX" '{tool_name:"Bash",agent_id:"sub1",cwd:$d,tool_input:{command:"cat big.txt"}}')"
t 0 "$(jq -nc '{tool_name:"WebFetch",agent_id:"sub1",tool_input:{url:"u"}}')"
t 0 '{not json'
t 0 ''
t 0 '{}'
# ---------- Bash: the rewritten command ----------
# w <command> [extra tool_input json] [text appended to the rewritten command]: run the hook, then run its rewritten command with bash in FX.
# Sets W_JSON (hook stdout), W_OUT (what the model would see), W_RC (its exit code), W_DIR (fresh output dir).
w() {
  local json extra=${2:-'{}'} t0 ms
  W_DIR=$(mktemp -d "$FX/out.XXXXXX")
  json=$(jq -nc --arg c "$1" --arg d "$FX" --argjson e "$extra" '{tool_name:"Bash",cwd:$d,tool_input:({command:$c} + $e)}')
  t0=$(date +%s%N)
  W_JSON=$(cd / && printf '%s' "$json" | HOME=$FX GUARD_OUT_DIR=$W_DIR bash "$HOOK" 2>/dev/null)
  ms=$(( ($(date +%s%N) - t0) / 1000000 ))
  (( ms > 1000 )) && { SLOW=$((SLOW + 1)); echo "SLOW ${ms}ms Bash $1"; }
  W_CMD=$(printf '%s' "$W_JSON" | jq -r '.hookSpecificOutput.updatedInput.command')
  W_OUT=$(cd "$FX" && bash -c "$W_CMD${3:-}" 2>&1); W_RC=$?
}
ck() { if [[ "$2" == "$3" ]]; then PASS=$((PASS + 1)); echo "PASS $1"; else FAIL=$((FAIL + 1)); echo "FAIL $1: got [$2] want [$3]"; fi; }
nfiles() { ls -A "$W_DIR" | wc -l | tr -d ' '; }
eval "$(grep -E '^(HARD_LIMIT|ADVICE|ASK_USER)=' "$HOOK")"
note() { printf "[READ LIMIT: the command ran, don't rerun it; its output is saved at %s. %s bytes would bring you to %s since your last edit or scout call (limit 7000). %s]" "$2" "$1" "$3" "$ADVICE"; }
hard_note() { printf "[READ LIMIT: the command ran, don't rerun it; its output is saved at %s. %s bytes would bring you to %s since the user's last message (hard limit 20000). %s]" "$2" "$1" "$3" "$ASK_USER"; }
set_total() { echo "$1 ${2:-0}" > "$GUARD_STATE_DIR/read-bytes-none"; }   # <soft total> [hard total]
total() { cut -d' ' -f1 "$GUARD_STATE_DIR/read-bytes-none"; }
totals() { cat "$GUARD_STATE_DIR/read-bytes-none"; }                       # "<soft total> <hard total>"
direct_rc() { (cd "$FX" && bash -c "$1" >/dev/null 2>&1; echo $?); }   # the exit code the command has without the hook

set_total 0
w 'echo hi'
ck "small: printed in full" "$W_OUT" hi
ck "small: file deleted" "$(nfiles)" 0
ck "small: exit 0" "$W_RC" 0
ck "no permissionDecision" "$(jq -r '.hookSpecificOutput | has("permissionDecision")' <<< "$W_JSON")" false
ck "hookEventName" "$(jq -r '.hookSpecificOutput.hookEventName' <<< "$W_JSON")" PreToolUse

set_total 0
w 'seq 1 5000'
f=$(ls "$W_DIR"/*)
ck "big: only the note, with the byte count" "$W_OUT" "$(note 23893 "$f" 23893)"
ck "big: file kept, full output" "$(cat "$f")" "$(seq 1 5000)"

set_total 6000
w "head -c 1000 /dev/zero | tr '\\0' x"
ck "exactly at the limit: printed" "${#W_OUT}" 1000
ck "exactly at the limit: total" "$(total)" 7000
set_total 6000
w "head -c 1001 /dev/zero | tr '\\0' x"
f=$(ls "$W_DIR"/*)
ck "over the limit: note" "$W_OUT" "$(note 1001 "$f" 7001)"
ck "over the limit: file kept" "$(wc -c < "$f" | tr -d ' ')" 1001
ck "over the limit: total restarts" "$(total)" 0

# ---------- running total across Read, Bash, edits, scout and prompts ----------
SMALL="{\"file_path\":\"$FX/small.txt\"}"   # 24 bytes
set_total 6976; x 0 Read "$SMALL"; ck "Read adds its bytes" "$(total)" 7000
x 2 Read "$SMALL"; ck "blocked Read restarts the total" "$(total)" 0
x 0 Read "$SMALL"; ck "the same Read then passes" "$(total)" 24
w 'cat small.txt'; ck "Bash adds to the same total" "$(total)" 48
for tool in Edit Write NotebookEdit; do set_total 500; x 0 "$tool" '{}'; ck "$tool restarts the total" "$(total)" 0; done
set_total 500; x 0 Agent '{"subagent_type":"scout"}'; ck "scout restarts the total" "$(total)" 0
set_total 500; x 0 Agent '{"subagent_type":"prober"}'; ck "another agent does not" "$(total)" 500
t 0 '{"hook_event_name":"UserPromptSubmit","prompt":"hi"}'; ck "a new prompt restarts the total" "$(total)" 0
set_total 500; t 0 "$(jq -nc --arg f "$FX/small.txt" '{tool_name:"Read",agent_id:"sub1",tool_input:{file_path:$f}}')"; ck "subagent reads are not counted" "$(total)" 500
t 0 "$(jq -nc --arg f "$FX/small.txt" '{tool_name:"Read",session_id:"other",tool_input:{file_path:$f}}')"; ck "each session has its own total" "$(total)" 500

# ---------- hard limit ----------
set_total 0 19976; x 0 Read "$SMALL"; ck "hard: exactly at the limit passes" "$(totals)" "24 20000"
x 2 Read "$SMALL"; x 2 Read "$SMALL"; ck "hard: retrying stays blocked, totals unchanged" "$(totals)" "24 20000"
err=$(jq -nc --argjson i "$SMALL" '{tool_name:"Read",tool_input:$i}' | bash "$HOOK" 2>&1)
ck "hard: message asks the user" "$err" "READ LIMIT: nothing was read. 24 bytes would bring you to 20024 since the user's last message (hard limit 20000). $ASK_USER"
w 'cat small.txt'; ck "hard: Bash output withheld" "$W_OUT" "$(hard_note 24 "$(ls "$W_DIR"/*)" 20024)"
w 'true'; ck "hard: a command without output is unaffected" "$W_OUT" ""
x 0 Agent '{"subagent_type":"scout"}'; ck "hard: scout restarts only the soft total" "$(totals)" "0 20000"
x 0 Edit '{}'; ck "hard: an edit restarts it" "$(totals)" "0 0"
set_total 24 20000; t 0 '{"hook_event_name":"UserPromptSubmit","prompt":"ok"}'; ck "hard: a user message restarts it" "$(totals)" "0 0"
set_total 6990 15000; x 2 Read "$SMALL"; ck "a soft block keeps the hard total" "$(totals)" "0 15000"
w 'seq 1 5000'; ck "one read over both limits gets the scout advice" "$W_OUT" "$(note 23893 "$(ls "$W_DIR"/*)" 23893)"

for c in 'false' 'ls /nope' 'seq 1 5000; false' 'seq 1 5000; ls /nope'; do
  w "$c"; ck "exit code kept: $c" "$W_RC" "$(direct_rc "$c")"
done

set_total 0
w 'echo hi; exit 3'; ck "exit in the command: output shown once" "$W_OUT" hi; ck "exit in the command: exit code kept" "$W_RC" 3
w 'seq 1 5000; exit 3'; ck "exit in the command, big: only the note" "$W_OUT" "$(note 23893 "$(ls "$W_DIR"/*)" 23896)"
w 'trap "echo bye" EXIT; echo hi'; ck "the command's own EXIT trap still runs" "$W_OUT" $'hi\nbye'

w 'cd sub' '{}' $'\npwd'
ck "cd carries over (small)" "$W_OUT" "$FX/sub"
w 'cd sub; seq 1 5000' '{}' $'\npwd'
ck "cd carries over (big)" "$(tail -n 1 <<< "$W_OUT")" "$FX/sub"

w 'echo hi # comment'
ck "trailing comment" "$W_OUT" hi
w $'cat <<EOF\nhello\nEOF'
ck "heredoc" "$W_OUT" hello
w 'echo err >&2'
ck "stderr captured" "$W_OUT" err
w 'ls /nope'
ck "stderr captured (command error)" "$([[ "$W_OUT" == *nope* ]] && echo yes)" yes

extra='{"run_in_background":true,"description":"d","timeout":1234}'
w 'seq 1 5000' "$extra"   # Claude Code already writes background output to its own file; reading it is capped by Read/Bash
ck "background: not rewritten" "$W_JSON" ""
ck "background: no output file" "$(nfiles)" 0
w 'echo hi' '{"description":"d","timeout":1234}'
ck "foreground: other tool_input fields kept" "$(jq -c '.hookSpecificOutput.updatedInput | del(.command)' <<< "$W_JSON")" '{"description":"d","timeout":1234}'

# /tmp not writable: the output dir cannot be created (a file is in the way), or exists but is read-only (skipped as root)
nw() {
  local dir=$1 json out err rc
  json=$(jq -nc --arg d "$FX" '{tool_name:"Bash",cwd:$d,tool_input:{command:"echo hi"}}')
  out=$(cd / && printf '%s' "$json" | HOME=$FX GUARD_OUT_DIR=$dir bash "$HOOK" 2>"$FX/nw.err"); rc=$?; err=$(cat "$FX/nw.err")
  ck "not writable ($2): exit 2, message, no rewrite" "$rc|$err|$out" "2|/tmp is not writable, ask the user to fix it.|"
}
nw "$FX/small.txt/out" "cannot create"
mkdir "$FX/ro" && chmod 555 "$FX/ro"
(( $(id -u) == 0 )) || nw "$FX/ro" "read-only"

out=$(jq -nc --arg d "$FX" '{tool_name:"Bash",agent_id:"sub1",cwd:$d,tool_input:{command:"echo hi"}}' | HOME=$FX GUARD_OUT_DIR=$FX/out bash "$HOOK" 2>&1); rc=$?
ck "subagent: not rewritten" "$rc|$out" "0|"


# ---------- fail open without jq ----------
got=$(cd / && printf '%s' '{"tool_name":"WebFetch"}' | env PATH=/nonexistent /usr/bin/bash "$HOOK" 2>&1 >/dev/null; echo $?)
if [[ "$got" == 0 ]]; then PASS=$((PASS + 1)); echo "PASS exit=0 no jq on PATH"; else FAIL=$((FAIL + 1)); echo "FAIL want=0 got=$got no jq on PATH"; fi

echo "---- $PASS passed, $FAIL failed, $SLOW slow (>1s); fixtures: $FX"
(( FAIL == 0 ))
