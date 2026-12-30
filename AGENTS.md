# Agent Instructions

Start with **[`CLAUDE.md`](CLAUDE.md)** — it is the governing operating guide for
this repo (orientation, guardrails, working mode) and covers the points below in
context. Per-subsystem detail is in `docs/agents/`; `CLAUDE.md` says when to read each file.

Work is tracked in **bd (beads)**. Run `bd prime` for the full command reference.

```bash
bd ready                # Find available work
bd show <id>            # View issue details
bd update <id> --claim  # Claim work
bd close <id>           # Complete work
```

Peter's global `CLAUDE.md` says when to push a branch and open its pull request
without asking. Sync beads with `bd sync` without asking (see the beads section
of `CLAUDE.md`).
