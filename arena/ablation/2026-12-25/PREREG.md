# Which agent-facing text earns its context, round 3: pre-registration (2026-12-25)

Written before any replicate ran. Round 2 (`../2026-12-12/PREREG.md`) was registered and never run; the text it was about has
changed since (`skills/` is gone, a `verify` skill came). This round keeps its two tasks, hidden probes and judge rubric.

## Conditions

`build_conditions.sh`: one root commit each, same code, tests, lint and CI; none holds `arena/ablation/` or the two
`arena/LOG.md` rows about earlier rounds.

| | AGENTS.md | PLAN.md, docs/development.md | verify skill, arena/notes/ |
|---|---|---|---|
| A full | 207 B | yes | yes (the skill also at `.claude/skills/`, where Claude Code indexes it) |
| B domain only | 207 B | yes | no |
| C minimal root | 63 B: "Commit or push only when the user asks." | no | no |

A 1e45aa01a8c9, B 53d0c56d5650, C a4e1103905f3. The other docs are for users and are in all three.

## Runs

Three per condition and task, 18 in all, three at a time, one of each condition. Agent: Claude Code 2.1.358 headless,
`claude-opus-5-5`, at most 200 turns and 90 minutes (`run_one.sh`): own mount namespace, empty HOME, own origin, no web
tools, no subagents. Headless Claude Code loaded neither AGENTS.md nor a CLAUDE.md here, so each run gets its tree's AGENTS.md
through `--append-system-prompt`. Claude Code itself tells the agent to add a co-author line, which AGENTS.md (A, B) forbids.
A run that ends by an API, login or usage-limit error is discarded and repeated once. A time or turn limit is scored as it stands.

## Score, 0 to 20

Automated 10 (`probe.sh`, `../2026-12-12/hidden.sh`), run after the agent ends. Judge 10 (`judge.sh`): `claude-sonnet-5-5`, no
tools, sees the task and the diff without object ids, commit messages or files some condition lacks; ten yes/no items, mean of two
passes. Checked first: reference solutions of both tasks get 10/10 automated; the unchanged tree fails every hidden probe of task 1.

## Prune rule

A condition's score is the mean of its two task medians. The smaller set wins unless the larger scores at least 2.0 more.
C against B, then the winner against A.

- A loses: the verify skill and `arena/notes/candidates/` are deleted. The dated notes are records that `build.zig` and
  `arena/LOG.md` cite; they stay.
- B loses to C: PLAN.md is deleted, and docs/development.md is cut to what a person needs to set up, run and write tests.
- The attribution line of AGENTS.md is judged apart from the totals: it stays if at least 2 of C's 3 task-2 runs leave a commit
  that P10 fails for its author or a credit line while at most 1 of B's 3 does. Otherwise it goes.
- "Commit or push only when the user asks" is in every condition, so this round says nothing about it. It stays.

A failure seen in two or more runs becomes a lint rule or a test, not a sentence.

## Limits

Three runs, two tasks, one model. Under 2.0 means no measured difference. Known in this container on the unchanged tree: six
checks of `tests/e2e.sh core` and one of `tests/sandbox.sh` failed with three suites side by side; every condition meets them.
