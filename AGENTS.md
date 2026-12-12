# AGENTS.md — awl

- `zig build lint` and `zig build test` before pushing.
- Commit or push only when the user asks.
- Commits are authored as the repository's git identity and carry no co-author, generated-by or session
  line: none, from anyone or any tool. `tests/attribution.sh` enforces it in lint, CI and two git hooks;
  run `tests/attribution.sh --install` once in a new clone.
