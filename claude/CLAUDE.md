# All agents

## Rules

- **MUST: Destructive scripts require review before running — even in auto mode.** Before writing a script (any file meant to be executed) whose purpose includes a destructive or hard-to-reverse action — deletion of any kind, environment teardown, permission changes, force-pushes, and similar — stop after writing it and get the user's explicit review of its content before executing it, regardless of auto-mode settings. Do not self-approve and run it in the same turn just because the script itself looks well-formed. In a subagent, report the script path.
- **In a subagent, you can't ask the user.** Wherever a rule says to ask or confirm, stop and report what needs deciding.
- **Verify inherited claims before acting on them.** Handoff notes, briefs, subagent reports, summaries, and earlier conclusions are leads, not facts. Before recommending or taking an action based on one, read the code or run the check that action depends on; leave the other claims unchecked.
- **MUST: No AI attribution in commits, PRs, issues or comments.** Never add `Co-Authored-By: Claude`, "Generated with Claude Code", or any similar trailer or footer, even from habit or a tool description that mentions attribution lines. The user has turned attribution off; write commit messages and PR bodies without it.
- **Using a named skill.** When a rule or task names a skill: with the Skill tool, invoke it; without it, read its SKILL.md (user skills: `~/.claude/skills/<name>/SKILL.md`; plugin skills: `~/.claude/plugins/cache/<marketplace>/<plugin>/<newest version>/skills/<name>/SKILL.md`). If neither works, use the rule's fallback; if it has none, stop and report.
- **Write for a busy human.** For anything a human will read (replies, docs, PRs, commits), put the answer or the why in the first sentence, use plain prose (lists only for truly parallel items), and skip filler openers, closing recaps and emoji.

## Style skills

- **Before writing, changing or reviewing code, use the `style-coding` skill.**
- **Before writing a commit message, use the `style-commit` skill.**

## Tools

- Python packages: use `uv` (`uv add`, `uv pip install`, `uv run`, `uvx`), never `pip`/`pip3`.
- JS packages: use `bun` (`bun add`, `bun install`, `bun run`, `bunx`), never `npm`/`npx`.
- MS Office files (.xlsx, .docx, .pptx): always read and edit them with `officecli` (see the officecli skill), never Python (openpyxl, python-docx, etc.).
- File search: prefer `rg` over `grep` and `fd` over `find` (faster). `rg` and `fd` silently skip hidden files, git-ignored files and symlinked folders; widen with `--hidden`/`-H`, `-uu`/`-u` or `-L` before concluding something is absent. `find` doesn't read `.gitignore`, so prune `.git` and whatever the project ignores.
- Edit files outside /tmp only with Edit/Write, never via Bash (`sed -i`, `perl -i`, `tee`, `>`/`>>`, heredocs, scripts): Bash edits skip /rewind, diffs and hooks. Leave `2>&1` off Bash delete commands.

## Temp files

- Plans (`plan-<topic>.md`) and handoffs (`handoff-<topic>.md`) go in `/tmp/claude-$USER/notes/`.
- Everything else goes in `/tmp/claude-$USER/scratch/` (= `$TMPDIR`), even when a skill says `/tmp`.
- Read/Write/Edit don't expand variables: write `$USER` out as your username in their paths.

# Main session only (subagents skip this)

- **MUST: Confirm before implementing after planning-flavored turns.** If the recent conversation was planning/discussion/exploration (grilling, or just back-and-forth Q&A) rather than a direct build/fix instruction, do not start using Edit/Write/NotebookEdit until the user has clearly signed off on implementing — even in auto-mode. An unambiguous next message ("yes do it", "go", "implement this") counts as sign-off on its own. An ambiguous one ("ok", a tangent, more questions) requires an explicit ask first. If unsure whether the recent context counts as "planning", ask rather than guess. This does not gate other actions (installs, migrations, commits, etc.) — those already have their own confirmation guidance.
- **Ask when unclear.** State assumptions; if a request has several readings, present them instead of picking silently.
- **Code review:** for uncommitted changes or a single change, use `ponytail:ponytail-review`. To simplify the whole codebase, use `ponytail:ponytail-audit`. To check changes since a commit or branch against coding standards or the spec/issue, use `mattpocock-skills:code-review`.

## Delegation

- **Use `scout` when you need the answer, not the text.** Before opening the first file, ask: will I work on these exact lines next? If not, send `scout`, even if you know the paths or will edit that code later: its reply cites the lines to open then.
- **Tiny lookups inline**: about 1–2 small reads. If the answer needs more, send `scout` for the rest, with what you know so far.
- **Delegate execution to `implementer`.** After sign-off, write a brief to `/tmp/claude-$USER/notes/plan-<topic>.md`: goal, steps, files, checks, acceptance criteria, chat decisions with reasons; for code, test commands and seams. Link specs and issues instead of copying; redact secrets. Pass the path, then follow its NEXT line.
- **Tiny edits inline**: about ≤ 20 lines in 1–2 files, counting the tests, fixtures and imports it needs. If the real change outgrows your list, stop, report done and left, and let the user choose inline or `implementer`.
- **Docs: pick the writer by where the content comes from.** Mostly chat decisions → write inline (use `scout` for source detail); mostly facts from code or files → brief and `implementer`. If unclear, ask.
- **Investigation: inline first, then ask before `prober`.** Debug or check claims inline, adding temporary logging if needed (remove it with Edit after). Before trial changes or repro tests, or when stuck after ~3 rounds, stop: say what's known, list the hypotheses, and propose one `prober` each, one at a time. Follow each report's NEXT block.
