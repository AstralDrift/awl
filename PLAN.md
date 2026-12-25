# awl: plan

v1 (the first build order, 2026-10) is done and lives in the code, its tests and `git log -- PLAN.md`.
What the code does is in README.md and docs/; what it promises is in `tests/claims.txt` and `zig build check`.
This file holds only what is not built yet and why.

## North star (2026-10-27)

"Arch Linux for agents": a minimal base that gets real work done and is easy to build on. The
best, most performant open-source harness: more tasks solved, faster, on more models, and the best
to use. Terminal-Bench 2.0 through Harbor (`arena/tb.sh`) and our arena are the scoreboard.

**Loop:** hypothesis → change → `arena/run.py t0` (seconds) → T1 → T2 when promising → one row in
`arena/LOG.md` → keep or revert.

**Backlog:** whatever the T1/T2 and Terminal-Bench failure logs point at, ordered by expected
impact. Open A/Bs: `arena/notes/2026-11-01-less-but-better.md`.

## Lockdown (2026-10-26)

Why: a model tried to upload to a cloud bucket during an unrelated task and used `unshare -Urm`
to get around a refused mount; only the test sandbox's missing route stopped the upload. A
guardrail prompt is not a boundary: the sandbox is. Anything the model can write must not decide
what it may do. A human approves each use of the network, or has turned the question off.

Open:
- Approve per host (only if per-call approval proves too coarse in use): an in-awl proxy that asks
  per host, with a session allowlist.
- Resource limits in the bubblewrap sandbox (the Docker one has them). RLIMIT_NPROC counts every thread of the user even inside a user namespace, so a
  cap either breaks commands or stops nothing; per-sandbox limits need cgroups.

## Later

An Omarchy Local AI agent entry (`local-ai/agents/awl`). MCP over Streamable HTTP (stdio is in), a
per-server choice to let a trusted server's calls run in Auto mode without asking, and project MCP
configs (`.agents/mcp.json`, kept guarded for it): their servers run the project's code, so they need
servers held in the sandbox, or a question at every start.
