#!/usr/bin/env bash
# PreToolUse(Bash) guard. Deletes (rm, unlink, shred, rmdir, git clean, find -delete,
# rsync --delete) and in-place edits (sed -i, perl -i, tee) may only target a strict
# subfolder of /tmp; edits elsewhere go through Edit/Write (checkpoints, diffs, hooks).
# Allowlist, not blocklist: a `mktemp -d` scratch dir should never resolve outside /tmp.
# Deny-only: never prints allow/updatedInput, since only one hook may rewrite Bash (guard-scout).
# Fails closed (deny) on internal errors. Aliases/functions are read as text, never sourced,
# from the newest shell snapshot (GUARD_SNAPSHOT_DIR overrides; tests use it).
#
# shortcut: shlex tokenizing, not a shell parser: subshells, $( ), `command`/escaped names,
#   `sudo -u x`, and aliases after FOO=1 or `then` are not seen; upgrade to a real parser if needed
# shortcut: aliases expand one level from the newest snapshot, which may lag or be another session's
# shortcut: paths containing ; & | < > ( ) ` or a newline are denied as unresolvable
# shortcut: no >/>> redirect or inline-python scanning; a redirect on a delete verb false-denies
# shortcut: unlink/shred/rmdir reuse the rm check (`shred -n 3 f` false-denies);
#   function bodies are scanned for delete verbs only

set -eE # -E: the ERR trap also fires inside functions, so they fail closed too

# Fixed message, no jq: if jq is what's broken, or the ERR trap is firing because
# something upstream broke, we can't lean on jq to build the message.
deny_fixed() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$1"
  exit 2
}
trap 'deny_fixed "Blocked: guard-tmp-only-changes.sh hit an internal error and is failing closed. Bash tool calls are blocked until this is fixed."' ERR

# jq is installed via lapt (this user's local package manager), whose bin dir
# isn't necessarily on PATH in whatever environment this hook is launched in.
PATH="$HOME/.lapt/bin:$PATH"
command -v jq >/dev/null 2>&1 || deny_fixed "Blocked: jq is required by guard-tmp-only-changes.sh but was not found on PATH. Install jq, then retry."
command -v python3 >/dev/null 2>&1 || deny_fixed "Blocked: python3 is required by guard-tmp-only-changes.sh but was not found on PATH. Install python3, then retry."

# --- path checks ---

# Expands one raw argument token (as it appeared in the command) using
# bash's own rules, then canonicalizes it relative to $cwd. Prints one path per
# line: braces and globs can expand one word into several paths ({/tmp/a,/home/x}).
# Empty stdout means "couldn't resolve" - callers treat that as a violation.
resolve_target() {
  local raw="$1" resolved
  # quotes are already stripped, so code-like characters could be injected via eval
  if [[ "$raw" == *[\;\&\|\<\>\(\)\`$'\n']* ]]; then return 1; fi
  raw="${raw// /\\ }"
  raw="${raw//$'\t'/\\$'\t'}"
  resolved="$(
    cd "$cwd" 2>/dev/null || exit 1
    mapfile -d '' parts < <(eval "printf '%s\0' $raw" 2>/dev/null)
    ((${#parts[@]} > 0)) || exit 1
    for p in "${parts[@]}"; do
      [[ -n "$p" ]] || exit 1
      realpath -m -- "$p" 2>/dev/null || exit 1
    done
  )" || return 1
  [[ -z "$resolved" ]] && return 1
  printf '%s' "$resolved"
}

check_target() {
  local raw="$1" resolved p
  resolved="$(resolve_target "$raw")" || true
  if [[ -z "$resolved" ]]; then
    violations+=("$raw (could not resolve - treated as unsafe)")
    return
  fi
  while IFS= read -r p; do
    if [[ "$p" != "$TMP_REAL"/* ]]; then violations+=("$p"); fi
  done <<<"$resolved"
}

# --- verb checks ---

is_flag() { [[ "$1" == -* ]]; }

# non_flags <array-name> <start-index>: sets global NON_FLAGS to the words of the
# named array, from the start index on, that are not flags.
non_flags() {
  local -n src="$1"
  local i
  NON_FLAGS=()
  for ((i = $2; i < ${#src[@]}; i++)); do
    is_flag "${src[$i]}" || NON_FLAGS+=("${src[$i]}")
  done
}

# No targets means nothing to check.
check_rm() {
  local t
  non_flags "$1" 1
  for t in "${NON_FLAGS[@]}"; do check_target "$t"; done
}

# Only with -delete: checks the words before the first flag, or "." if none.
check_find_delete() {
  local -n words_ref="$1"
  local i w
  local -a targets=()
  for ((i = 1; i < ${#words_ref[@]}; i++)); do
    [[ "${words_ref[$i]}" == "-delete" ]] && break
  done
  [[ $i -lt ${#words_ref[@]} ]] || return 0
  for ((i = 1; i < ${#words_ref[@]}; i++)); do
    w="${words_ref[$i]}"
    is_flag "$w" && break
    targets+=("$w")
  done
  [[ ${#targets[@]} -eq 0 ]] && targets=(".")
  for w in "${targets[@]}"; do check_target "$w"; done
}

# Only with --delete: checks the last non-flag word (the destination).
check_rsync_delete() {
  local -n words_ref="$1"
  local has_delete=0 last="" i w
  for ((i = 1; i < ${#words_ref[@]}; i++)); do
    w="${words_ref[$i]}"
    [[ "$w" == "--delete" ]] && has_delete=1
    if ! is_flag "$w"; then last="$w"; fi
  done
  if [[ "$has_delete" -eq 1 && -n "$last" ]]; then
    check_target "$last"
  fi
}

# Only `git clean`: checks the pathspecs, or "." if there are none.
check_git_clean() {
  local -n words_ref="$1"
  [[ "${words_ref[1]:-}" == "clean" ]] || return 0
  local t
  non_flags "$1" 2
  if [[ ${#NON_FLAGS[@]} -eq 0 ]]; then
    check_target "."
  else
    for t in "${NON_FLAGS[@]}"; do check_target "$t"; done
  fi
}

# Like check_target, but /dev/null, /dev/stdout and /dev/stderr are fine (write verbs only).
check_write_target() {
  case "$1" in /dev/null | /dev/stdout | /dev/stderr) return 0 ;; esac
  local n=${#violations[@]}
  check_target "$1"
  # tag it so the deny message can tell edits from deletes
  ((${#violations[@]} == n)) || violations[n]="[edit]${violations[n]}"
}

# in_place_cluster <flag>: true for a single-dash cluster with an `i` before any e/f
# (after e/f comes the script or file name, e.g. -es/a/i/).
in_place_cluster() {
  local c="${1#-}"
  [[ "$1" == -* && "$1" != --* ]] || return 1
  c="${c%%[ef]*}"
  [[ "$c" == *i* ]]
}

# Only in-place (-i, --in-place): targets are the files; the script is the first
# non-flag word unless -e/-f/--expression/--file supplies it.
check_sed() {
  local -n words_ref="$1"
  local i w inplace=0 has_script=0 skip=0 t
  local -a files=()
  for ((i = 1; i < ${#words_ref[@]}; i++)); do
    w="${words_ref[$i]}"
    if ((skip)); then skip=0; continue; fi
    case "$w" in
    --in-place | --in-place=*) inplace=1 ;;
    -e | -f | --expression | --file) has_script=1; skip=1 ;;
    --expression=* | --file=*) has_script=1 ;;
    -*) in_place_cluster "$w" && inplace=1 ;;
    *) files+=("$w") ;;
    esac
  done
  ((inplace)) || return 0
  ((has_script)) || files=("${files[@]:1}")
  for t in "${files[@]}"; do check_write_target "$t"; done
}

# Only with -i in a short-flag cluster; -e/-E (or a cluster ending in e/E, like -pe) takes the next word as script.
check_perl() {
  local -n words_ref="$1"
  local i w inplace=0 skip=0 t
  local -a files=()
  for ((i = 1; i < ${#words_ref[@]}; i++)); do
    w="${words_ref[$i]}"
    if ((skip)); then skip=0; continue; fi
    if [[ "$w" == -* && "$w" != --* ]]; then
      in_place_cluster "$w" && inplace=1
      [[ "$w" == *[eE] ]] && skip=1
    else
      files+=("$w")
    fi
  done
  ((inplace)) || return 0
  for t in "${files[@]}"; do check_write_target "$t"; done
}

# Moving a path from outside /tmp into /tmp is a delete in two steps.
check_mv() {
  local -n w="$1"
  local i dest="" t r p
  local -a srcs=()
  for ((i = 1; i < ${#w[@]}; i++)); do
    case "${w[$i]}" in
    -t) i=$((i + 1)); dest="${w[$i]:-}" ;;
    --target-directory=*) dest="${w[$i]#*=}" ;;
    -*) ;;
    *) srcs+=("${w[$i]}") ;;
    esac
  done
  if [[ -z "$dest" && ${#srcs[@]} -gt 0 ]]; then dest="${srcs[${#srcs[@]} - 1]}"; unset "srcs[${#srcs[@]}-1]"; fi
  [[ -z "$dest" ]] && return 0
  r="$(resolve_target "$dest")" || true
  # into /tmp if dest is unresolvable or any of its expanded paths is /tmp or inside it
  [[ -z "$r" || $'\n'"$r"$'\n' == *$'\n'"$TMP_REAL"[/$'\n']* ]] || return 0
  for t in "${srcs[@]}"; do
    r="$(resolve_target "$t")" || true
    if [[ -z "$r" ]]; then violations+=("$t (moved into /tmp)"); continue; fi
    while IFS= read -r p; do
      if [[ "$p" != "$TMP_REAL"/* ]]; then violations+=("$p (moved into /tmp)"); fi
    done <<<"$r"
  done
}

check_tee() {
  local t
  non_flags "$1" 1
  for t in "${NON_FLAGS[@]}"; do check_write_target "$t"; done
}

# Dispatches to the per-verb checker for word[0]. Returns 1 (not an error -
# callers must tolerate it) if word[0] isn't one of the watched verbs.
scan_known_verbs() {
  local -n words_ref="$1"
  local cmd_word cmd_base
  cmd_word="${words_ref[0]:-}"
  [[ -z "$cmd_word" ]] && return 0
  cmd_base="$(basename -- "${cmd_word#\\}")"

  case "$cmd_base" in
  rm | unlink | shred | rmdir) check_rm "$1" ;;
  mv) check_mv "$1" ;;
  find) check_find_delete "$1" ;;
  rsync) check_rsync_delete "$1" ;;
  git) check_git_clean "$1" ;;
  sed) check_sed "$1" ;;
  perl) check_perl "$1" ;;
  tee) check_tee "$1" ;;
  *) return 1 ;;
  esac
}

# --- aliases and segments ---

# A function body is flagged if it has: rm as a word, git clean, find ... -delete, or rsync ... --delete.
fn_delete_re='(^|[^[:alnum:]_.-])(rm|unlink|shred|rmdir)([[:space:]]|$)|git[[:space:]]+clean|find[[:space:]].*-delete|rsync[[:space:]].*--delete'

# Quote-aware split of $1 with python's shlex (operators only count outside quotes).
# Sets TOKENS: "w<word>" per word (quotes stripped), "s" per segment separator.
# Python prints NUL-terminated tokens plus a final "e"; no "e" means a parse error
# (unbalanced quotes), so deny.
SPLIT_PY='
import io, shlex, sys
class Src(io.StringIO):
    def readline(self, *a):  # shlex comments eat the newline; leave it so it still separates
        line = super().readline(*a)
        if line.endswith("\n"):
            self.seek(self.tell() - 1)
        return line
class Lex(shlex.shlex):  # like bash, # starts a comment only at a word start, not mid-word (state "a")
    commenters = property(lambda s: "" if s.state == "a" else "#", lambda s, v: None)
seps = (";", "&&", "||", "|", "&", ";;", "|&")
try:
    lx = Lex(Src(sys.argv[1]), posix=True, punctuation_chars="();<>|&\n")
    lx.whitespace = " \t\r"  # unquoted newline is a separator, not whitespace
    lx.whitespace_split = True
    out = ["s" if t in seps or ("\n" in t and t.strip("\n") in seps + ("",)) else "w" + t for t in lx]
except ValueError:
    sys.exit(1)
sys.stdout.write("".join(o + "\0" for o in out) + "e\0")
'
tokenize() {
  mapfile -d '' TOKENS < <(python3 -I -c "$SPLIT_PY" "$1")
  [[ "${TOKENS[-1]:-}" == e ]] || deny_fixed "Blocked: guard-tmp-only-changes.sh could not parse the command (unbalanced quotes?)."
  unset 'TOKENS[-1]'
}

# scan_tokens <expanded> <tokens...>: scans each separator-delimited segment.
scan_tokens() {
  local expanded="$1" t
  local -a seg=()
  shift
  for t; do
    if [[ "$t" == s ]]; then
      scan_segment "$expanded" "${seg[@]}"
      seg=()
    else
      seg+=("${t#w}")
    fi
  done
  scan_segment "$expanded" "${seg[@]}"
}

# Scans one separator-free segment ($2... = its words). $1=0: if the command word
# (after any sudo) is an alias, expand it once, split the result (alias
# x='cd d && rm y') and scan each piece with $1=1, so pieces are never expanded
# again (no chains, no loops).
scan_segment() {
  local expanded="$1" p i
  shift
  local -a words=("$@") rest=()
  if [[ "${words[0]:-}" == sudo ]]; then
    words=("${words[@]:1}")
    while [[ "${words[0]:-}" == -* ]]; do words=("${words[@]:1}"); done
  fi
  local fn="${words[0]:-}"
  [[ -z "$fn" ]] && return 0
  if [[ "$expanded" == 0 && -n "${ALIASES[$fn]+x}" ]]; then
    for p in "${words[@]:1}"; do rest+=("w$p"); done
    tokenize "${ALIASES[$fn]}"
    scan_tokens 1 "${TOKENS[@]}" "${rest[@]}"
    return 0
  fi
  # a shell's -c argument is a command line: scan it too (shells don't expand aliases there)
  case "$(basename -- "$fn")" in
  sh | bash | zsh | dash)
    for ((i = 1; i + 1 < ${#words[@]}; i++)); do
      if [[ "${words[$i]}" == -*c && "${words[$i]}" != --* ]]; then
        tokenize "${words[$((i + 1))]}"
        scan_tokens 1 "${TOKENS[@]}"
        break
      fi
    done
    ;;
  esac
  if [[ -n "${FUNC_BODIES[$fn]+x}" && "${FUNC_BODIES[$fn]}" =~ $fn_delete_re ]]; then
    violations+=("shell function '$fn' (from snapshot) contains a delete command")
  fi
  scan_known_verbs words || true
}

# --- main ---

input="$(cat)"
tool_name="$(jq -r '.tool_name // ""' <<<"$input")"
[[ "$tool_name" == "Bash" ]] || { echo '{}'; exit 0; }

command_text="$(jq -r '.tool_input.command // empty' <<<"$input")"
cwd="$(jq -r '.cwd // empty' <<<"$input")"
[[ -z "$cwd" ]] && cwd="$PWD"
[[ -z "$command_text" ]] && { echo '{}'; exit 0; }

TMP_REAL="$(realpath -m -- /tmp)"
violations=()

# Snapshot: aliases + functions (parsed as text, never executed)
declare -A ALIASES=() FUNC_BODIES=()
snap_dir="${GUARD_SNAPSHOT_DIR:-$HOME/.claude/shell-snapshots}"
snap="$(ls -t "$snap_dir"/snapshot-bash-*.sh 2>/dev/null | head -n 1 || true)"
if [[ -n "$snap" && -r "$snap" ]]; then
  # alias line: alias -- NAME='VALUE'  (group 1 = name, group 2 = value)
  alias_re="^alias -- ([^=[:space:]]+)='(.*)'\$"
  # function header line: [function ]NAME[()] {  (group 2 = name)
  func_re='^[[:space:]]*(function[[:space:]]+)?([^][:space:](){}=]+)[[:space:]]*(\(\))?[[:space:]]*\{[[:space:]]*$'
  cur_fn=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -n "$cur_fn" ]]; then
      if [[ "$line" == "}" ]]; then cur_fn=""; else FUNC_BODIES["$cur_fn"]+="$line"$'\n'; fi
    elif [[ "$line" =~ $alias_re ]]; then
      v="${BASH_REMATCH[2]}"
      ALIASES["${BASH_REMATCH[1]}"]="${v//\'\\\'\'/\'}" # undo bash's '\'' quoting
    # a bare `name {` is not a function header: it needs `function` (group 1) or `()` (group 3)
    elif [[ "$line" =~ $func_re && ( -n "${BASH_REMATCH[1]}" || -n "${BASH_REMATCH[3]}" ) ]]; then
      cur_fn="${BASH_REMATCH[2]}"
      FUNC_BODIES["$cur_fn"]=""
    fi
  done <"$snap"
fi

tokenize "$command_text"
scan_tokens 0 "${TOKENS[@]}"

# Allowed: print nothing so Claude Code's normal permission flow applies.
if [[ ${#violations[@]} -gt 0 ]]; then
  dels="" edits=""
  for v in "${violations[@]}"; do
    if [[ "$v" == "[edit]"* ]]; then edits+="  - ${v#\[edit\]}"$'\n'; else dels+="  - ${v}"$'\n'; fi
  done
  reason=""
  [[ -n "$dels" ]] && reason+="Blocked: this command would delete path(s) outside /tmp:"$'\n'"$dels"$'\n'"Only deletions under /tmp are allowed automatically. Delete these paths yourself if you really want them gone."$'\n'
  [[ -n "$dels" && -n "$edits" ]] && reason+=$'\n'
  [[ -n "$edits" ]] && reason+="Blocked: this command would edit file(s) outside /tmp in place:"$'\n'"$edits"$'\n'"In-place edits outside /tmp aren't allowed via Bash. Use the Edit/Write tools instead (they keep /rewind, diffs and hooks working)."$'\n'
  jq -n --arg reason "$reason" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$reason}}'
fi
exit 0
