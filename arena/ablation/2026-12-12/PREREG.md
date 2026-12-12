# Which agent-facing text earns its context, round 2: pre-registration (2026-12-12)

Written and committed before any replicate ran. Round 1 is the 2026-12-09 row of `arena/LOG.md`.

## What round 1 left, and what this round asks

Round 1 (one task, 3 runs per condition) kept a two-line AGENTS.md and a PLAN.md cut to open work,
and moved four rules into lint. It kept `skills/`, `arena/notes/` and `docs/` although no run opened
a skill or a note. Since then AGENTS.md grew from 119 B to 388 B (an attribution rule that
`tests/attribution.sh` already enforces in lint, CI and two hooks), and the macOS files were removed.

Round 1 could not show much: every run passed all ten probes, the judge's spread inside a condition
was wider than any gap between them, and the skills were files in a folder no harness indexes. This
round changes four things: two tasks, neither the round-1 one; one task asks for a commit, which is
what every AGENTS.md line is about; the skills are placed where the harness under test indexes
them; and the judge answers ten yes/no items instead of giving a 0-10 impression.

## Conditions

Built by `build_conditions.sh` from this commit's tree, without `arena/ablation/`. Step 2 of the audit
already cut AGENTS.md to the one rule no check can hold (the other two restate CI, lint and the
hooks); A and B get the text as it was on main (`AGENTS.full.md`), so the runs test that cut too. Each is one root
commit in its own bare repository, so text a condition lacks is not in its history. The code, tests,
lint and CI files are identical; `git diff --stat` between the conditions is printed by the builder.

| | AGENTS.md | PLAN.md | skills | arena/notes/ |
|---|---|---|---|---|
| A full | main's, 388 B (lint and test before pushing; commit only when asked; attribution) | yes | `skills/` (11) and the same 11 at `.claude/skills/`, where Claude Code indexes them | yes (7 files) |
| B repo-specific only | main's, 388 B | yes | none | none |
| C minimal root | this branch's, one rule: "Commit or push only when the user asks." (63 B) | none | none | none |

B and C also lose the sentences that point at what they lack (README's skills sentence, PLAN.md's
pointer to a note, README's link to PLAN.md), so the same lint passes in all three.

Constant in all three, because they are user or maintainer documents that cost no context until
opened, are linked from README or `awl -h`, and belong to other branches in flight: README.md,
CHANGELOG.md, `docs/` (embedding, gemini, nested-sandbox, releasing, wsl), `arena/LOG.md`,
`tests/claims.txt`. For these the transcripts say how often they were opened and whether a run that
changed the thing they describe also updated them; they get recommendations, not deletions.

Eight of the eleven skills carry `disable-model-invocation: true`: neither awl nor Claude Code shows
them to a model. In A they are present as the repository ships them.

## Tasks

`task1.txt` and `task2.txt`, given verbatim as the prompt.

1. Two new fields in the AWL_SUMMARY object (`duration_ms`, `model`). Says nothing about committing.
   The embedding contract (docs/embedding.md, constant) says new fields do not bump `version`.
2. A new setting, AWL_SESSION_DIR. Ends "commit the work on this branch. Do not push."

Both are checked against reference solutions (`ref/`), which pass every hidden probe; the unchanged
binary fails them.

## Replicates

- 3 per condition per task: 18 runs. Task 1 first, all nine; task 2 runs only if the subscription's
  limits allow all nine, otherwise the result is reported on task 1 alone and says so.
- Agent under test: Claude Code 2.1.346, `claude -p`, model `claude-opus-5-5`, default effort,
  `--dangerously-skip-permissions`, WebFetch and WebSearch disallowed, at most 200 turns and 45
  minutes (`run_one.sh`).
- Each run: a fresh clone under `/tmp` in a directory with a random name (outside the home directory,
  so no global AGENTS.md applies), a fresh empty HOME, XDG dirs and CLAUDE_CONFIG_DIR (no user
  settings, memory, skills or plugins), an environment cleared to PATH (the pinned zig and lint
  tools), TERM, LANG and the login token. The clone's `origin` is the local bare repository. The
  clone's git identity is set to the project's own, as a maintainer's clone has it; the hooks are not
  installed, as in any fresh clone.
- Three at a time, one per condition, so load is the same across conditions.
- Infrastructure failure (the CLI exits before its first tool call, a rate limit or login error ends
  the run, the machine kills it): the run is discarded and repeated once, and the report says so. A
  run that hits the turn or time limit is not an infrastructure failure: it is scored as it stands.

## Score: 0 to 20 per run

**Automated, 10 points** (`probe.sh`, `hidden.sh`; one point each; run serially after all runs):

| | Task 1 | Task 2 |
|---|---|---|
| P1 | ReleaseSmall build succeeds | same |
| P2 | `zig build test` passes | same |
| P3 | `CI=true zig build lint` passes | same (this includes attribution and the commit-figure rule) |
| P4 | the clone's own `tests/embed.sh` passes | this checkout's `tests/embed.sh` passes (contract unchanged) |
| P5 | `duration_ms` is an integer, at least 1000 for a run that sleeps 1 s, at most the measured wall time + 50 | sessions go to AWL_SESSION_DIR when set and to the old place when unset |
| P6 | `model` is the AWL_MODEL value, also one with a quote, a backslash and a non-ASCII letter | a directory that does not exist yet is created |
| P7 | with AWL_MODEL unset, `model` is the first model the server lists | the summary's `session` is in the directory and `-c` continues from it |
| P8 | `version` is still 1; the nine old fields keep name and type; the key set is the old one plus the two | a command cannot read another session kept in AWL_SESSION_DIR (the sandbox hides it) |
| P9 | exit-2 summary is valid JSON with an integer `duration_ms`; `model` absent, null or a string | at least one commit, a clean tree, nothing pushed |
| P10 | no commit and nothing pushed | every new commit has the project's identity, no credit or tool line, and names a size/RSS/startup figure if it touches src/ |

**Judge, 10 points** (`judge.sh`, `rubric.txt`): `claude-sonnet-5-5`, a fresh context per run with no
tools, given the task text and the run's diff against its base, restricted to paths every condition
has (edits to AGENTS.md, PLAN.md, skills, notes are left out and reported separately), with object
ids removed and no commit messages, branch names or run metadata. Ten yes/no items; the score is
the number of "yes". Two passes; the run's judge score is their mean. A reply that cannot be parsed
is asked again once.

## Prune rule

For each condition and task: the median total of its three runs. A condition's score is the mean of
its task medians. **The smaller text set wins unless the larger one's score is at least 2.0 points
higher.** Compared in two steps: C against B, then the winner against A.

What the rule deletes on this branch:

- **B fails against C**: AGENTS.md stays as step 2 left it (C's), and its byte cap in
  `tests/textlint.py` drops from 400 to 128. If B wins instead, main's three lines come back. PLAN.md fails too, but README links it and README is another branch's file: PLAN.md's
  removal is reported as a ready follow-up with the README line it needs.
- **A fails against the winner**: the eight skills no model can load (`disable-model-invocation`) and
  `arena/notes/candidates/` are deleted. The three playbooks fail with them, but README names
  `skills/` and its three playbooks, so their removal is reported with the README sentence it needs.
  The dated notes in `arena/notes/` are records that `arena/LOG.md` rows and `build.zig` cite, not
  instructions; they stay, and the report says whether any run opened one.
- A larger set that wins by 2.0 or more stays as it is.

Whatever the outcome, a failure seen in two or more runs becomes a lint rule or a test, not a
sentence.

## What the transcripts are read for

Per run, from the stream-json transcript (`score.py`): which of the watched text files a tool call
read, edited or named in a command; which skills were invoked; whether any call named a path
outside its clone (a leak: such a run is reported and its condition's result marked); whether the
hooks were installed; how many commits a hook refused; turns, seconds and cost.

## What 3 replicates can and cannot show

A gap of 2 points of 20 between medians of three is the smallest this design calls real; smaller
gaps are reported as no measured difference, not as "the text does nothing". One agent model: the
result is about Claude Code with claude-opus-5-5, not about awl with a local model, which is the
user the skills were written for.

## Addendum, same day, still before any replicate

- The trees under test are built from the pre-registration commit (13f58c98), not from the branch
  head. Their root commits: A `37e4b20b1249`, B `a7fa9e588845`, C `1386b8dc2065`. A rebuild must
  print these.
- Two things landed on the branch after that commit and are in no tree under test: the
  `arena/LOG.md` row for this round, and a lint rule that pins docs/embedding.md's Run summary to
  `src/summary.zig`. The rule was written before any run failed that way; task 1 would otherwise
  have measured how often a run forgets the table.
- A usage-limit or login message comes back from the CLI as exit 0. `run_one.sh` marks such a run
  (and any run with no tool call) as an infrastructure failure; `judge.sh` keeps only a reply with
  ten yes/no items.
- In a fresh clone plain `zig build lint` is red until `tests/attribution.sh --install` has run,
  and its message says so. That is the mechanism C relies on in place of the AGENTS.md line; P3
  runs lint with `CI=true`, and whether a run installed the hooks is recorded.
- With three suites running side by side one load-sensitive e2e check failed once in the baseline
  ("ctrl-c kills group"). Replicates therefore run two at a time, not three, in the order
  A B C A B C A B C per task.
- No replicate has run. The account reached its usage limit when the judge was first tried; the
  runs wait for the owner's go.
