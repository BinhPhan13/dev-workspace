---
name: style-coding
description: Coding conventions to follow when writing, changing or reviewing code in any language.
---

Follow these when you write, change or review code. Where the repo's own CLAUDE.md or tooling disagrees, the repo wins.

## Comments and docstrings

- A comment says why, never what the next line does.
- Keep each sentence on one line; short sentences may share one. Reword a sentence that is too long rather than wrap it.
- Name other code (`Cache.evict`) instead of copying its details, but never send the reader outside the code: no ADR numbers, spec sections, ticket numbers or decision codes. If a decision matters, state the rule itself.
- Use the docstring style the repo's linter enforces.

## Readability

- Split a hard-to-read expression into named variables: a long condition, a nested call, a value built in steps. Leave a short, clear expression inline.
- Inside a body (a function, a run of constants, a class's fields), a blank line separates its steps or groups. A comment that heads a step goes on its first line, right after the blank line.

## Duplication

Logic that must change together is written once as a helper: if a fix to one copy would have to be made to the others, merge them. Code that only looks alike may stay separate.

## Lint and type-check findings

Fix a finding rather than silence it. Silence only what has no honest fix.

- A rule the repo disagrees with everywhere is turned off once, in the tool's config, with a one-line reason above it.
- A single-line suppression names the rule and says why, never bare: `# noqa: E402 <why>`, `// eslint-disable-next-line no-console -- <why>`, `#[allow(clippy::too_many_arguments)] // <why>`.
- A file or package exclusion says what ends it.
- An agent that adds a suppression says so in its report.

## Naming

After writing code, go through every name you added or changed: any identifier, private helpers and module paths included. Skip short-scope locals (comprehension, lambda and loop variables, a local used within a few lines of where it is set).

Judge a name at its call site, by what the line using it shows, not by its signature or type hints. If any question flags a name, fix it by renaming, so the name reads on its own.

1. **Reading only the import line and the call, can you say what it acts on and what it gives back?** Bad: `dates(ctx)`. Good: `invoice_dates(ctx)`.
2. **Can the module's name say what all of its contents are about?** Bad: `utils.py` holding errors, CLI helpers and a `Pipeline` class. Good: one module per subject, `errors.py`, `cli.py`, `pipeline.py`.
3. **Does this word mean something else elsewhere in the repo?** Bad: `DELETE_BATCH` for the keys per API call, when a Batch is already a delivered set of files. Good: `DELETE_CHUNK`.
4. **If the repo has a glossary (e.g. `CONTEXT.md`), is this its word for the concept?** The glossary wins over any other word. Bad: `data` for something the glossary calls a Frame.
5. **Is an abbreviation in the glossary, a house type name or common developer usage?** Otherwise spell it out. Bad: `has_flag(p, "--mode")`. Good: `has_flag(parser, "--mode")`.
6. **Does the name say how the work is done, list its steps, carry its type, or repeat what the call already shows?** Cut that part, unless it tells the name apart from a sibling or is a unit or format the caller needs. Bad: `lint_via_external_cli` (how), `reject_negative_and_empty` (its steps), `schema_obj` (its type). Good: `lint`, `validate_input`, `schema`.
   - The further a name is read from where it is defined, the more it should say. A one-letter name is fine only where its definition is in view; a name other modules import must stand alone.
   - Soft cap: a name of 4 or more words gets a second look with this question. If it passes, it stays as it is, with no comment.

Fine, don't flag:

- Names whose arguments give the context: inside `Mapping(source=Ctx("mode"), steps=[Trim(), Pad(3, "0")])`, short names like `Ctx` and `Trim` need nothing more.
- Glossary terms used as they are, however short.
- Standard abbreviations any developer knows: `sql`, `id`, `json`, `utc`.
- Long names that pass question 6: one that says what it returns, one that tells itself apart from a sibling (`rerun_control_folder` next to `control_folder`), one that carries a unit (`max_bandwidth_mbps`).
- Names copied from an outside API (`aws_access_key_id`).

When you can't tell whether a name passes (too wordy, unclear abbreviation, a possible clash of meanings), don't decide alone. Ask the user with 2-3 candidate names and the one you'd pick. A subagent can't ask, so it reports the candidates instead. Don't ask about a name the list above already settles.
