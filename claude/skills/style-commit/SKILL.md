---
name: style-commit
description: Commit conventions to follow when writing a commit message or splitting work into commits, in any repo.
---

Follow these when you write a commit message or decide how to split work into commits. Where the repo's own CLAUDE.md or tooling disagrees, the repo wins.

Use Conventional Commits 1.0.0.

- Format: `type(scope): description`, then an optional body and optional footers, each after one blank line.
- Types: `feat` and `fix` as the spec defines them; `docs`, `refactor`, `test`, `build`, `ci`, `chore`, `perf`, `style`, `revert` are also fine. Write types in lowercase.
- Scope is the package or area touched.
- A breaking change gets `!` before the colon or a `BREAKING CHANGE:` footer (uppercase).
- One PR/MR per task. Each commit holds one intention its subject line can state; small or related intentions may share a commit if one subject still covers them. A mechanical bulk change (formatting, a mass rename) gets its own commit.
- Each commit carries the tests, callers and examples it needs, so the suite passes after every commit.
- The message explains itself in words, like a docstring: no ticket, ADR, spec or decision codes. Issue-closing refs (`Closes #N`) go in the PR/MR description, not in commits.
