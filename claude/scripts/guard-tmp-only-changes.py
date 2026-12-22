#!/usr/bin/env -S python3 -I
"""PreToolUse(Bash) guard: commands may only delete or edit files below /tmp.

Prints nothing to allow, never "allow" or "updatedInput", since only one hook may rewrite Bash.
"""

import json
import os
import re
import shlex
import sys
import urllib.error
import urllib.request

API_URL = "https://generativelanguage.googleapis.com/v1beta/decisions"
PROMPT = (
    "A guard must stop shell commands that change files outside /tmp. The input gives the command, its cwd and the home folder. "
    "Work out every file the command would delete, edit in place, overwrite, append to, or move into /tmp, "
    "including through command substitution, subshells, bash -c, heredocs, and inline Python, Node or Perl code. "
    "Resolve relative paths against cwd, following any cd and variable assignment in the command. "
    "Flags may be combined: sed -ni and perl -pi both edit in place. "
    "Answer yes if any such file is outside /tmp, or if its path cannot be determined from the command. "
    "/tmp itself counts as outside; paths below it are inside. "
    "Answer no if the command only reads, searches or prints, if it writes only below /tmp or to /dev/null, /dev/stdout or /dev/stderr, "
    "if it is a dry run, if it renames files without moving them into /tmp, "
    "or if the dangerous text is only quoted, searched for or commented out."
)

# Only commands matching one of these are worth a Gemini call.
RISKY = re.compile(
    "|".join((
        # shell commands, as a word of their own so that `docker run --rm` does not match
        r"(?:^|[^\w.-])(?:rm|unlink|shred|rmdir|mv|tee)(?=[\s;|&<>)`\\]|$)",
        r"\btruncate[\s(]",
        r"\bdd\s.*of=",
        r"-delete\b",
        r"git\s.*\bclean\b",
        # in-place flag anywhere among sed/perl arguments, not looking inside quotes or past the pipeline segment
        r"""\b(?:sed|perl)(?:(?:[ \t]|\\\n)+(?:[^\s;|&'"]|'[^']*'|"[^"]*")+)*?(?:[ \t]|\\\n)+-[a-zA-Z]*i""",
        r"--in-place",
        # deletes in inline code: subprocess.run(['rm', ...]), fs.rm(), rmSync(), os.rmdir()
        r"['\"](?:rm|unlink|shred|rmdir)['\"]",
        r"\brm\w*\(",
        r"rmtree|\bunlink|os\.remove",
        # writes in inline code; the mode may follow a nested call or sit on a later line
        r"write_text|write_bytes|writeFile|\.write\(",
        r"(?s:open\(.*['\"][wa][bt+]*['\"])",
        # renames in inline code
        r"os\.rename|os\.replace|shutil\.move|\.rename\(|renameSync",
    ))
)
# A backslash that is itself escaped does not continue the line.
LINE_CONTINUATION = re.compile(r"(?<!\\)((?:\\\\)*)\\\n")
PUNCTUATION = "();<>|&\n"
HOW_INSTEAD = "Use Edit/Write to change a file; for anything else, ask the user to run it with `!`."
TMP = os.path.realpath("/tmp")


def command_segments(command):
    """Splits into word lists, one per simple command, without redirections."""
    lexer = shlex.shlex(command, posix=True, punctuation_chars=PUNCTUATION)
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    lexer.commenters = ""  # shlex would start a comment mid-word and hide what follows

    words, redirected, in_comment = [], False, False
    for token in lexer:
        # shortcut: a quoted "#" also counts as a comment and `#note` does not; Gemini still sees the whole command
        in_comment = token == "#" or (in_comment and "\n" not in token)
        if in_comment:
            continue

        if set(token) <= set(PUNCTUATION):
            if "(" not in token and set(token) & set("<>"):
                if words and words[-1].isdigit():
                    words.pop()
                redirected = True
            else:
                yield words
                words, redirected = [], False
        elif redirected:
            redirected = False
        else:
            words.append(token)
    yield words


def rm_target_outside_tmp(command, cwd):
    """Returns the first literal delete target that is not strictly below /tmp, or None."""
    try:
        segments = list(command_segments(command))
    except ValueError:
        return None
    changes_dir = any(word in ("cd", "pushd") for words in segments for word in words)

    # shortcut: sees plain `rm` and `sudo -E rm` only, and takes flag values (`shred -n 3`) for files; Gemini covers the rest
    for words in segments:
        if words[:1] == ["sudo"]:
            words = words[1:]
            while words and words[0].startswith("-"):
                words = words[1:]
        if not words or os.path.basename(words[0]) not in ("rm", "unlink", "shred", "rmdir"):
            continue
        for word in words[1:]:
            path = os.path.expanduser(word)
            unknown = "$" in word or "`" in word or (changes_dir and not os.path.isabs(path))
            if word.startswith("-") or unknown:
                continue
            real = os.path.realpath(os.path.join(cwd, path))
            if not real.startswith(TMP + "/"):
                return real
    return None


def resolve_links_out_of_tmp(command):
    """Returns the command with literal /tmp paths that lead outside /tmp replaced by their real paths.

    Gemini sees only the text, so it cannot follow symlinks itself.
    """

    def real_path(match):
        real = os.path.realpath(match[0])
        # Paths that stay in /tmp keep their text: realpath drops a trailing slash, which matters to `mv`.
        if real == TMP or real.startswith(TMP + "/"):
            return match[0]
        # Shell syntax in a real path would change how the command reads; Gemini only needs to see that it is outside /tmp.
        return re.sub(r"[\s\"'`;|&()<>]", "_", real)

    return re.sub(r"(?<![\w.~-])/tmp/[^\s\"'`;|&()<>]+", real_path, command)


def gemini_score(command, cwd):
    """Returns the probability that the command changes files outside /tmp."""
    with open(os.path.expanduser("~/.config/gemini/key")) as key_file:
        key = key_file.read().strip()
    body = {
        "model": "gemini-decision-2",
        "input": json.dumps({"home": os.path.expanduser("~"), "cwd": cwd, "command": command}),
        "questions": {"unsafe": {"type": "noul", "instructions": PROMPT}},
    }
    headers = {"x-goog-api-key": key, "Content-Type": "application/json"}
    url = os.environ.get("GUARD_GEMINI_URL", API_URL)
    request = urllib.request.Request(url, json.dumps(body).encode(), headers)

    # shortcut: the timeout is per socket operation and skips DNS lookup; add a total deadline if calls ever hang
    with urllib.request.urlopen(request, timeout=3) as response:
        score = json.load(response)["answers"]["unsafe"]["noul"]
    if not 0 <= score <= 1:
        raise ValueError("score out of range")
    return score


def block_reason(command, cwd):
    """Returns why the command is blocked, or None to stay silent."""
    joined_lines = LINE_CONTINUATION.sub(r"\1", command)
    target = rm_target_outside_tmp(joined_lines, cwd)
    if target:
        return f"this would delete {target}, which is not below /tmp."
    # The original counts too: a comment ending in a backslash does not continue, so joining can hide the next command.
    if not (RISKY.search(command) or RISKY.search(joined_lines)):
        return None

    command = resolve_links_out_of_tmp(command)
    if len(command) > 8000:
        return "the command is over 8,000 characters, too long to check. Split it."

    # Causes stay fixed text: an exception's message can contain the API key.
    try:
        score = gemini_score(command, cwd)
    except FileNotFoundError:
        cause = "no key at ~/.config/gemini/key"
    except urllib.error.HTTPError as error:
        cause = f"HTTP {error.code}" + (", quota exceeded" if error.code == 429 else "")
    except OSError as error:
        timed_out = isinstance(getattr(error, "reason", error), TimeoutError)
        cause = "timeout" if timed_out else "cannot reach the API"
    except Exception:
        cause = "malformed answer or key"
    else:
        return None if score < 0.2 else f"Gemini score {score:.2f} that this changes files outside /tmp."
    return f"could not check with Gemini: {cause}."


def main():
    payload = json.load(sys.stdin)
    if payload.get("tool_name") != "Bash":
        return
    command = payload.get("tool_input", {}).get("command")
    if not command:
        return

    reason = block_reason(command, payload.get("cwd") or os.getcwd())
    if reason:
        output = {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": f"Blocked: {reason} {HOW_INSTEAD}",
        }
        print(json.dumps({"hookSpecificOutput": output}))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        # Exit 2 blocks the call and shows stderr to Claude.
        print("Blocked: guard-tmp-only-changes.py hit an internal error and is failing closed.", file=sys.stderr)
        sys.exit(2)
