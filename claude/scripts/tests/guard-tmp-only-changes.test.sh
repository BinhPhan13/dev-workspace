#!/usr/bin/env bash
# Self-check for guard-tmp-only-changes.sh. Run directly: ./guard-tmp-only-changes.test.sh
set -u

HOOK="$(dirname -- "$0")/../guard-tmp-only-changes.sh"
REAL_SNAP_DIR="$HOME/.claude/shell-snapshots" # captured before HOME is faked below
pass=0
fail=0

# args: name, command, cwd, expect ("allow" | "deny")
# "allow" means stdout is completely empty (no allow decision, no updatedInput).
run_case() {
  local name="$1" cmd="$2" cwd="$3" expect="$4"
  local payload out decision
  payload="$(jq -n --arg cmd "$cmd" --arg cwd "$cwd" \
    '{tool_name:"Bash", cwd:$cwd, tool_input:{command:$cmd}}')"
  out="$(printf '%s' "$payload" | "$HOOK")"
  if [[ "$expect" == "allow" ]]; then
    if [[ -z "$out" ]]; then
      echo "PASS: $name"; ((pass++))
    else
      echo "FAIL: $name (expected empty stdout, got) -- $out"; ((fail++))
    fi
    return
  fi
  decision="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "none"')"
  if [[ "$decision" == "deny" ]]; then
    echo "PASS: $name"; ((pass++))
  else
    echo "FAIL: $name (expected deny, got $decision) -- $out"; ((fail++))
  fi
}

export HOME=/home/fakeuser
scratch_dir="$(mktemp -d)"
snap_dir="$(mktemp -d)"
trap 'rm -rf -- "$scratch_dir" "$snap_dir"' EXIT

# Fixture snapshot: alias lines in `alias -p` quoting, plus functions.
# The sentinel lines must be ignored (never executed).
cat >"$snap_dir/snapshot-bash-1-old.sh" <<'EOF'
alias -- rsf='rsync -aHAXxv --delete'
EOF
touch -d '2020-01-01' "$snap_dir/snapshot-bash-1-old.sh"
cat >"$snap_dir/snapshot-bash-2-new.sh" <<'EOF'
# Snapshot file
touch /tmp/guard-test-sentinel-executed
alias -- rsf='rsync -aHAXxv'
alias -- sudo='sudo '
alias -- ls='ls --color=auto'
alias -- a1='a2 x'
alias -- a2='rsync'
alias -- cyc='cyc -a'
alias -- loop1='loop2'
alias -- loop2='loop1'
alias -- tq='rsync -a --exclude='\''x y'\'' --delete'
alias -- cdrm='cd /tmp && rm -rf /home/fakeuser/x'
alias -- cdok='cd /tmp && echo hi'
alias -- zapper='cleanup_fn'
function cleanup_fn {
  echo cleaning
  rm -rf /home/fakeuser/cache
}
helper() {
  echo harmless
}
function find {
  command find ${1+"$@"}
}
EOF
export GUARD_SNAPSHOT_DIR="$snap_dir"

# --- existing cases (must behave as before; "allow" now = empty stdout) ---
run_case "rm -rf under /tmp"            'rm -rf /tmp/abc123'          /tmp        allow
run_case "rm -rf bare /tmp"             'rm -rf /tmp'                 /tmp        deny
run_case "rm -rf \$HOME"                'rm -rf $HOME'                /tmp        deny
run_case "rm -rf ~"                     'rm -rf ~'                    /tmp        deny
run_case "rm -rf hardcoded home path"   'rm -rf /home/fakeuser/proj'  /tmp        deny
run_case "rm without -r still checked"  'rm -f /home/fakeuser/x'      /tmp        deny
run_case "rm single file under /tmp"    'rm /tmp/x'                   /tmp        allow
P=/var # a cwd that exists and is outside /tmp; reassigned later
run_case "mv into /tmp"                'mv src/a.rs /tmp/x'          $P          deny
run_case "mv -t /tmp"                   'mv -t /tmp src/a.rs'         $P          deny
run_case "mv --target-directory=/tmp"   'mv --target-directory=/tmp a' $P         deny
run_case "mv several into /tmp/d/"      'mv a b /tmp/d/'              $P          deny
run_case "mv into /tmp itself"          'mv a /tmp'                   $P          deny
run_case "unlink outside"               'unlink src/a'                $P          deny
run_case "shred -u outside"             'shred -u src/a'              $P          deny
run_case "rmdir outside"                'rmdir src/d'                 $P          deny
run_case "mv repo rename"               'mv a b'                      $P          allow
run_case "mv within /tmp"               'mv /tmp/a /tmp/b'            $P          allow
run_case "mv out of /tmp"               'mv /tmp/a ./b'               $P          allow
run_case "unlink under /tmp"            'unlink /tmp/x/a'             $P          allow
run_case "rmdir under /tmp"             'rmdir /tmp/x/d'              $P          allow
run_case "find -delete under /tmp"      'find /tmp/x -delete'         /tmp        allow
run_case "find -delete outside /tmp"    'find /home/fakeuser -delete' /tmp        deny
run_case "rsync --delete into /tmp"     'rsync -a --delete src/ /tmp/dest/' /tmp  allow
run_case "rsync --delete outside /tmp"  'rsync -a --delete src/ /home/fakeuser/dest/' /tmp deny
run_case "git clean -fdx in /tmp cwd"   'git clean -fdx'              "$scratch_dir" allow
run_case "git clean -fdx in real cwd"   'git clean -fdx'              /home/fakeuser/project deny
run_case "git clean without -f still checked" 'git clean -ndx'        /home/fakeuser/project deny
run_case "unrelated command"            'ls -la /home/fakeuser'       /tmp        allow
run_case "bare & is not a separator"    'bash x.sh 2>&1 | tail -1'    /tmp        allow
run_case "background &"                 'sleep 1 &'                   /tmp        allow
run_case "chained: safe then dangerous" 'echo hi && rm -rf /home/fakeuser' /tmp   deny

# --- alias expansion ---
run_case "alias: rsf --delete outside"  'rsf --delete src/ /home/fakeuser/dst/' /tmp deny
run_case "alias: rsf --delete into /tmp" 'rsf --delete src/ /tmp/dst/'         /tmp allow
run_case "alias: sudo + rsf (sudo skipped first)" 'sudo rsf --delete src/ /home/fakeuser/dst/' /tmp deny
run_case "alias: chain a1 -> a2 not followed (shortcut)" 'a1 --delete src/ /home/fakeuser/dst/' /tmp allow
run_case "sudo rm outside (no alias needed)" 'sudo -E rm -rf /home/fakeuser/x' /tmp deny
run_case "sudo rm under /tmp" 'sudo rm -rf /tmp/x' /tmp allow
run_case "alias: self-referencing ls"   'ls -la'                       /tmp        allow
run_case "alias + 2>&1 does not loop"    'ls /tmp 2>&1'                /tmp        allow
run_case "alias + trailing & does not loop" 'ls -la &'                   /tmp        allow
run_case "alias: self-referencing cyc is finite" 'cyc --delete src/ /home/fakeuser/d' /tmp allow
run_case "alias: mutual loop is finite" 'loop1 x'                      /tmp        allow
run_case "alias: tricky '\\'' quoting"  'tq src/ /home/fakeuser/dst/'  /tmp        deny
run_case "alias: expansion adds && rm"  'cdrm'                         /tmp        deny
run_case "alias: expansion with && but harmless" 'cdok'                /tmp        allow
run_case "alias: after separator"       'echo hi && rsf --delete s /home/fakeuser/d' /tmp deny
run_case "alias: hostile command word"  '$(touch /tmp/guard-test-pwned) x' /tmp   allow
run_case "alias: alias name is not matched mid-command" 'echo rsf --delete s /home/fakeuser/d' /tmp allow
run_case "alias: newest snapshot wins (old one ignored)" 'rsf -a s /home/fakeuser/d' /tmp allow

# --- functions ---
run_case "function w/ delete body"      'cleanup_fn'                   /tmp        deny
run_case "alias -> function w/ delete body" 'zapper'                   /tmp        deny
run_case "function w/o delete body"     'helper'                       /tmp        allow
run_case "find wrapper fn: not a false positive" 'find /tmp/x -name y' /tmp        allow
run_case "find wrapper fn: -delete still checked" 'find /home/fakeuser -delete' /tmp deny

# --- in-place edits and tee ---
P=/home/fakeuser/proj
run_case "sed -i outside"            "sed -i 's/a/b/' src/x.rs"   $P deny
run_case "sed -i.bak outside"        'sed -i.bak s/a/b/ f'        $P deny
run_case "sed -ni outside"           'sed -ni p f'                $P deny
run_case "sed --in-place -e outside" 'sed --in-place -e s/a/b/ f' $P deny
run_case "perl -pi -e outside"       'perl -pi -e s/a/b/ f'       $P deny
run_case "perl -i.bak -pe outside"   'perl -i.bak -pe s/a/b/ f'   $P deny
run_case "tee outside"               'echo x | tee f'             $P deny
run_case "tee -a abs outside"        'echo x | tee -a /home/fakeuser/f' $P deny
run_case "sed -i one bad target"     'sed -i s/a/b/ /tmp/ok ../escape' $P deny
run_case "sed -n not in place"       'sed -n 1,20p f'             $P allow
run_case "sed no -i"                 'sed s/a/b/ f'               $P allow
run_case "sed -e no -i"              'sed -e s/a/b/ f'            $P allow
run_case "sed -i under /tmp"         'sed -i s/a/b/ /tmp/x/f'     /tmp allow
run_case "perl -pi under /tmp"       'perl -pi -e s/a/b/ /tmp/x/f' /tmp allow
run_case "tee under /tmp"            'echo x | tee /tmp/x/log'    /tmp allow
run_case "tee /dev/null"             'echo x | tee /dev/null'     $P allow
run_case "tee /dev/stderr"           'cmd | tee /dev/stderr'      $P allow
run_case "perl -e no -i"             "perl -e 'print 1'"          $P allow
run_case "perl -ne no -i"            'perl -ne print f'           $P allow

# --- quote-aware splitting ---
run_case "quote: grep -E 'a|shred -n'"  "grep -E 'unlink|shred -n' f.sh" $P allow
run_case "quote: grep \"tee\""          'grep "tee" f'                $P allow
run_case "quote: ; inside quotes"       "echo 'a; rm -rf ~/x'"        $P allow
run_case "quote: rm path with space"    'rm -rf "/tmp/has space"'     /tmp allow
run_case "quote: rm path with space outside" 'rm -rf "/var/has space"' /tmp deny
run_case "quote: sed -n script"         "sed -n '1,5p' x.rs"          $P allow
run_case "quote: bash -c rm"            "bash -c 'rm -rf ~/x'"        $P deny
run_case "quote: sh -c chained rm"      'sh -c "make; rm src/a"'      $P deny
run_case "quote: unbalanced"            "echo 'unbalanced"            $P deny
run_case "quote: code chars in path"    "rm 'a;b'"                    $P deny
run_case "quote: pipe then rm"          'ls | rm src/a'               $P deny
run_case "quote: && tee"                'true && tee src/a'           $P deny
run_case "newline then rm"              $'echo hi\nrm -rf src/a'      $P deny
run_case "&& newline then rm"           $'true &&\nrm -rf src/a'      $P deny
run_case "comment, newline then rm"     $'cd x # go\nrm -rf src/a'    $P deny
run_case "mid-word # is not a comment"  'rm /tmp/x/a#;rm -rf src/a'   $P deny
run_case "quoted word then mid-word #"  'rm "/tmp/x/a"#;rm src/a'     $P deny
run_case "word-start # is a comment"    'rm /tmp/x/a #;rm -rf src/a'  /tmp allow
run_case "# right after ; is a comment" 'rm /tmp/x/a;#rm -rf src/a'   /tmp allow
run_case "path with mid-word # in /tmp" 'rm /tmp/x/a#b'               /tmp allow
run_case "newline in quoted sed script" $'sed -i "1d\n2d" /tmp/x/f'   /tmp allow
run_case "newlines, all under /tmp"     $'rm -rf /tmp/x/a\n\nrm /tmp/x/b' /tmp allow

# --- one word expanding to several paths ---
run_case "brace: /tmp + outside"        'rm -rf {/tmp/a,/home/x}'     /tmp deny
run_case "brace: all under /tmp"        'rm -rf /tmp/{a,b}'           /tmp allow
run_case "mv: brace src outside"        'mv {/tmp/a,/home/x} /tmp/d/' /tmp deny
run_case "mv: brace dest into /tmp"     'mv /home/x {/var/x,/tmp/d}'  /tmp deny

# --- deny message names the right kind ---
# args: name, command, cwd, grep -E pattern that must match, pattern that must not ("" = skip)
msg_case() {
  local reason
  reason="$(jq -n --arg cmd "$2" --arg cwd "$3" '{tool_name:"Bash", cwd:$cwd, tool_input:{command:$cmd}}' |
    "$HOOK" | jq -r '.hookSpecificOutput.permissionDecisionReason // ""')"
  if grep -qE "$4" <<<"$reason" && { [[ -z "$5" ]] || ! grep -qE "$5" <<<"$reason"; }; then
    echo "PASS: $1"; ((pass++))
  else
    echo "FAIL: $1 -- $reason"; ((fail++))
  fi
}
msg_case "msg: rm -> delete only"  'rm -rf /home/fakeuser/x' /tmp 'would delete' 'Edit/Write'
msg_case "msg: sed -i -> edit only" 'sed -i s/a/b/ /home/fakeuser/f' /tmp 'Edit/Write' 'would delete'
msg_case "msg: both -> both"       'rm /home/fakeuser/x && sed -i s/a/b/ /home/fakeuser/f' /tmp 'would delete(.|\n)*' ''
msg_case "msg: both has edit part" 'rm /home/fakeuser/x && sed -i s/a/b/ /home/fakeuser/f' /tmp 'in place:' ''
msg_case "msg: no [edit] tag leaks" 'sed -i s/a/b/ /home/fakeuser/f' /tmp '/home/fakeuser/f' '\[edit\]'

# --- snapshot is text-parsed only, never executed ---
if [[ -e /tmp/guard-test-sentinel-executed || -e /tmp/guard-test-pwned ]]; then
  echo "FAIL: snapshot/command was executed"; ((fail++))
  rm -f /tmp/guard-test-sentinel-executed /tmp/guard-test-pwned
else
  echo "PASS: snapshot not executed"; ((pass++))
fi

# --- no snapshot: no expansion, basic scan still works ---
export GUARD_SNAPSHOT_DIR="$snap_dir/does-not-exist"
run_case "no snapshot: plain command"   'ls -la'                       /tmp        allow
run_case "no snapshot: rm outside still denied" 'rm -rf /home/fakeuser/x' /tmp     deny
run_case "no snapshot: alias not expanded" 'rsf --delete s /home/fakeuser/d' /tmp  allow
empty_dir="$(mktemp -d)"
export GUARD_SNAPSHOT_DIR="$empty_dir"
run_case "empty snapshot dir"           'rm -rf /home/fakeuser/x'      /tmp        deny
rmdir "$empty_dir"

# --- allowed command: stdout empty and exit 0 ---
check_silent_allow() {
  local out rc
  export GUARD_SNAPSHOT_DIR="$snap_dir"
  out="$(echo '{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"echo hi"}}' | "$HOOK")"
  rc=$?
  if [[ "$rc" -eq 0 && -z "$out" ]]; then
    echo "PASS: allowed command -> exit 0, empty stdout"; ((pass++))
  else
    echo "FAIL: allowed command (rc=$rc) -- $out"; ((fail++))
  fi
}
check_silent_allow

# --- the user's real snapshot, if present (sanity: no false positives from its wrappers) ---
if ls "$REAL_SNAP_DIR"/snapshot-bash-*.sh >/dev/null 2>&1; then
  export GUARD_SNAPSHOT_DIR="$REAL_SNAP_DIR"
  run_case "real snapshot: ls"            'ls -la'                      /tmp allow
  run_case "real snapshot: grep/rg/pkill wrappers" 'grep x f; rg y; pkill -P 1' /tmp allow
  run_case "real snapshot: find under /tmp" 'find /tmp/x -delete'       /tmp allow
  if grep -q "^alias -- rsf=" "$REAL_SNAP_DIR"/snapshot-bash-*.sh 2>/dev/null; then
    run_case "real snapshot: rsf --delete outside" 'rsf --delete s /home/fakeuser/d' /tmp deny
  fi
fi

# jq-missing hard block: run the hook with a PATH that excludes jq. Checked
# via grep for the fixed literal deny string, not jq, since the whole point
# of this path is that jq can't be relied on.
check_jq_missing() {
  local name="no jq on PATH -> hard deny"
  local stub_dir out rc
  stub_dir="$(mktemp -d)"
  for tool in bash sed realpath basename cat; do
    real="$(command -v "$tool")"
    ln -s "$real" "$stub_dir/$tool"
  done
  out="$(echo '{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"ls"}}' | PATH="$stub_dir" "$HOOK" 2>/dev/null)"
  rc=$?
  rm -rf -- "$stub_dir"
  if [[ "$rc" -eq 2 ]] && grep -q '"permissionDecision":"deny"' <<<"$out" && grep -qi 'jq' <<<"$out"; then
    echo "PASS: $name"
    ((pass++))
  else
    echo "FAIL: $name (expected exit 2 + deny mentioning jq, got rc=$rc) -- $out"
    ((fail++))
  fi
}
check_jq_missing

echo "----"
echo "passed: $pass, failed: $fail"
[[ "$fail" -eq 0 ]]
