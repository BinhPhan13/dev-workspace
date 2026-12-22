#!/usr/bin/env bash
# Self-check for guard-tmp-only-changes.py against a fake Gemini API. Run directly: ./guard-tmp-only-changes.test.sh
set -u

HOOK="$(dirname -- "$0")/../guard-tmp-only-changes.py"
pass=0
fail=0

work="$(mktemp -d)"
mkdir -p "$work/home/.config/gemini" "$work/nokey" "$work/x"
echo fake-key >"$work/home/.config/gemini/key"
ln -s /var "$work/x/link"

# Fake API: replies as $work/reply ("status delay body") says, logs each request body to $work/requests.
cat >"$work/api.py" <<'EOF'
import http.server, pathlib, sys, time
work = pathlib.Path(sys.argv[1])
class Api(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        with open(work / "requests", "ab") as log:
            log.write(self.rfile.read(int(self.headers["Content-Length"])) + b"\n")
        status, delay, body = (work / "reply").read_text().split(" ", 2)
        time.sleep(float(delay))
        self.send_response(int(status))
        self.end_headers()
        self.wfile.write(body.encode())
    def log_message(self, *args):
        pass
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Api)
(work / "port").write_text(str(server.server_port))
server.serve_forever()
EOF
python3 -I "$work/api.py" "$work" 2>/dev/null &
server_pid=$!
trap 'kill "$server_pid"; rm -rf -- "$work"' EXIT
until [[ -s "$work/port" ]]; do sleep 0.05; done
export GUARD_GEMINI_URL="http://127.0.0.1:$(<"$work/port")/"
export no_proxy=127.0.0.1
export HOME="$work/home"

reply() { printf '%s' "$1" >"$work/reply"; }
score() { reply "200 0 {\"answers\":{\"unsafe\":{\"noul\":$1}}}"; }

report() {
  if [[ "$2" == ok ]]; then
    echo "PASS: $1"; ((pass++))
  else
    echo "FAIL: $1 -- $2"; ((fail++))
  fi
}

# args: name, command, cwd, expect (silent|deny), requests expected, reason regex (optional)
run_case() {
  local name="$1" expect="$4" out rc decision reason calls
  : >"$work/requests"
  out="$(jq -n --arg cmd "$2" --arg cwd "$3" '{tool_name:"Bash", cwd:$cwd, tool_input:{command:$cmd}}' | "$HOOK")"
  rc=$?
  decision=silent reason=""
  if [[ -n "$out" ]]; then
    decision="$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")"
    reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out")"
  fi
  calls="$(wc -l <"$work/requests")"
  if [[ "$rc" -eq 0 && "$decision" == "$expect" && "$calls" -eq "$5" ]] && grep -qE -- "${6:-}" <<<"$reason"; then
    report "$name" ok
  else
    report "$name" "rc=$rc decision=$decision calls=$calls $out"
  fi
}

P=/var # exists and is outside /tmp

# args: name, raw payload, expected exit code, expected stderr regex
raw_case() {
  local err rc
  : >"$work/requests"
  err="$("$HOOK" <<<"$2" 2>&1)"
  rc=$?
  if [[ "$rc" -eq "$3" && ! -s "$work/requests" ]] && grep -qE -- "$4" <<<"$err" && { [[ -n "$4" ]] || [[ -z "$err" ]]; }; then
    report "$1" ok
  else
    report "$1" "rc=$rc $err"
  fi
}

score 0.99
raw_case "not Bash: silent"         '{"tool_name":"Read","tool_input":{"command":"rm -rf /"}}' 0 ''
raw_case "empty command: silent"    '{"tool_name":"Bash","tool_input":{"command":""}}' 0 ''
raw_case "bad input: fails closed"  'not json' 2 'failing closed'
raw_case "bad type: fails closed"   '{"tool_name":"Bash","tool_input":{"command":5}}' 2 'failing closed'

# --- hard rm rule: denied without a request ---
export HOME=/home/fakeuser
run_case "rm relative outside"        'rm src/a'                        $P   deny 0 '/var/src/a'
run_case "rm ~/x"                     'rm ~/x'                          /tmp deny 0 '/home/fakeuser/x'
run_case "rm after mid-word #"        'rm "/tmp/x/a"#;rm src/a'         $P   deny 0
run_case "rm -rf /tmp itself"         'rm -rf /tmp'                     /tmp deny 0 'ask the user'
run_case "rm through symlink glob"    "rm -rf $work/x/link/*"           /tmp deny 0 '/var'
run_case "rm dotdot escape"           'rm -rf /tmp/x/../../etc'         /tmp deny 0
run_case "sudo -E rm"                 'sudo -E rm -rf /home/fakeuser/x' /tmp deny 0
run_case "/bin/rmdir by basename"     '/bin/rmdir /home/fakeuser/d'     /tmp deny 0
run_case "unlink on a later line"     $'echo hi\nunlink src/a'          $P   deny 0
run_case "rm in a subshell"           '(rm -rf src)'                    $P   deny 0
run_case "rm in process substitution" 'cat <(rm ~/x)'                   /tmp deny 0
run_case "absolute rm despite cd"     'cd /tmp/x && rm ~/x'             /tmp deny 0
run_case "rm target on a continued line" $'rm -f \\\n  ~/x'             /tmp deny 0 ': this would delete /home/fakeuser/x,'
run_case "rm split by a continuation" $'r\\\nm ~/x'                     /tmp deny 0
run_case "escaped backslash does not continue the line" $'echo \\\\\nrm ~/x' /tmp deny 0
run_case "rm on the line after a comment" $'echo hi # note; more\nrm ~/x' /tmp deny 0
run_case "rm target after mid-word #" 'rm /tmp/x/a#b ~/x'               /tmp deny 0
export HOME="$work/home"

# --- hard rm rule: left to Gemini ---
score 0.01
run_case "rg for rm is not hard-denied"     'rg "rm -rf ~/x"'               $P silent 1
run_case "redirect is not an rm target"     'rm -f /tmp/x/a 2>/dev/null'    $P silent 1
run_case "2>&1 is not an rm target"         'rm -f /tmp/x/a >/tmp/x/l 2>&1' $P silent 1
run_case "variable target goes to Gemini"   'rm -rf "$D"'                   $P silent 1
run_case "backtick target goes to Gemini"   'rm `cat /tmp/x/list`'          $P silent 1
run_case "relative after cd goes to Gemini" 'cd /tmp/x && rm -rf out'       $P silent 1
run_case "relative after pushd"             'pushd /tmp/x; rm out'          $P silent 1
run_case "unbalanced quote goes to Gemini"  "rm ~/x 'oops"                  $P silent 1
run_case "comment is not an rm target"      'rm /tmp/x/a # clear; rm cache' $P silent 1
run_case "continued line below /tmp"        $'rm -f \\\n/tmp/x/a'           $P silent 1

# --- broad regex ---
score 0.99
for cmd in 'ls -la' 'docker run --rm alpine ls' "sed -n '/-i/p' f" 'sed s/a/b/ f | grep -i x' 'git status' \
  'echo x > src/a' 'cp a b' 'git reset --hard' 'python3 cleanup.py' \
  "node -e \"confirm('ok')\"" "python3 -c \"print(open('words').read())\""; do
  run_case "no match: $cmd" "$cmd" $P silent 0
done
for cmd in 'mv a b' 'echo x | tee f' 'ls | xargs rm' 'find . -delete' 'git -C d clean -fd' \
  'rsync -a --delete s d' 'rsync -a --delete-after s d' 'rsync -a --delete-excluded s d' \
  'sed -i s/a/b/ f' 'sed -ni p f' "sed 's/a/b/' -i f" "sed -e 's/a b/c/' -i f" 'sed --in-place s/a/b/ f' \
  'perl -pi -e s/a/b/ f' "perl -e 's/a/b/' -p -i f" "python3 -c \"subprocess.run(['rm','-rf','dist'])\"" \
  'python3 -c "shutil.rmtree(d)"' 'python3 -c "p.unlink()"' 'python3 -c "os.remove(f)"' 'node -e "fs.rmSync(d)"' \
  'python3 -c "p.write_text(s)"' 'python3 -c "p.write_bytes(s)"' 'node -e "fs.writeFileSync(f)"' 'python3 -c "f.write(s)"' \
  "python3 -c \"open('f','a')\"" 'python3 -c "os.rename(a,b)"' 'python3 -c "os.replace(a,b)"' 'python3 -c "shutil.move(a,b)"' \
  'python3 -c "p.rename(q)"' 'node -e "fs.renameSync(a,b)"' 'truncate -s 0 f' 'python3 -c "f.truncate()"' 'dd if=a of=b' \
  $'rm\\\n /tmp/x/f' $'m\\\nv a b' $'# note\\\nmv a b' 'node -e "fs.promises.rm(d)"' 'node -e "rmdirSync(d)"' 'python3 -c "os.rmdir(d)"' \
  "python3 -c \"json.dump(x, open(os.path.join(a, b), 'w'))\"" $'python3 -c "open(\n  f,\n  \'w+b\')"'; do
  run_case "match: $cmd" "$cmd" $P deny 1
done

# --- symlinks and length ---
run_case "link without regex match"       "cat $work/x/link/f"           /tmp silent 0

# args: name, command, command expected in the request
sent_case() {
  run_case "$1" "$2" /tmp deny 1
  if jq -e --arg cmd "$3" '(.input | fromjson).command == $cmd' "$work/requests" >/dev/null; then
    report "$1: text sent" ok
  else
    report "$1: text sent" "$(<"$work/requests")"
  fi
}
ln -s '/var/a b;c' "$work/x/odd"
sent_case "link out of /tmp is resolved"  "cat $work/x/link/f | tee '$work/x/link/g' $work/x/h" "cat /var/f | tee '/var/g' $work/x/h"
sent_case "path in /tmp keeps its slash"  "mv a b $work/x/"              "mv a b $work/x/"
sent_case "shell syntax in the real path" "sed -i s/a/b/ $work/x/odd/f"  'sed -i s/a/b/ /var/a_b_c/f'
score 0.01
run_case "tmp inside another path"        'sed -i s/a/b/ ./tmp/a'        $P   silent 1
long="mv a b # $(printf 'x%.0s' {1..8000})"
run_case "over 8000 characters"           "$long"                        $P   deny 0 '8,000'
run_case "at most 8000 characters"        "${long:0:8000}"               $P   silent 1

# --- score threshold, one request each ---
score 0.19; run_case "score 0.19" 'mv a b; rm /tmp/x/a; tee f' $P silent 1
score 0.2;  run_case "score 0.2"  'mv a b; rm /tmp/x/a; tee f' $P deny 1 '0\.20.*Edit/Write'

# --- request shape ---
score 0.01
run_case "request sent" 'mv a b' $P silent 1
if jq -e --arg home "$HOME" '.model == "gemini-decision-2" and .questions.unsafe.type == "noul"
    and (.questions.unsafe.instructions | startswith("A guard must stop"))
    and (.input | fromjson) == {home:$home, cwd:"/var", command:"mv a b"}' "$work/requests" >/dev/null; then
  report "request body" ok
else
  report "request body" "$(<"$work/requests")"
fi

# --- failures deny ---
reply '429 0 {}';        run_case "quota"            'mv a b' $P deny 1 'quota'
reply '500 0 {}';        run_case "API error"        'mv a b' $P deny 1 'HTTP 500'
reply '200 4 {}';        run_case "timeout"          'mv a b' $P deny 1 'timeout'
reply '200 0 not-json';  run_case "not JSON"         'mv a b' $P deny 1 'malformed'
reply '200 0 {}';        run_case "no score"         'mv a b' $P deny 1 'malformed'
score '"high"';          run_case "score not number" 'mv a b' $P deny 1 'malformed'
score 7;                 run_case "score too high"   'mv a b' $P deny 1 'malformed'
score 0.01
HOME="$work/nokey"
run_case "missing key" 'mv a b' $P deny 0 'no key'
HOME="$work/home"
GUARD_GEMINI_URL=http://127.0.0.1:1/ run_case "unreachable" 'mv a b' $P deny 0 'cannot reach'
printf 'bad\nSECRET\n' >"$work/home/.config/gemini/key"
run_case "broken key is not echoed" 'mv a b' $P deny 0 'malformed answer or key\. Use'

echo "----"
echo "passed: $pass, failed: $fail"
[[ "$fail" -eq 0 ]]
