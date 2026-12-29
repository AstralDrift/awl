# Making awl easier for agents to work on: the plan, and where it stands (2026-12-26)

The aim: an agent that changes awl reads less, waits less, and cannot forget the second place a fact is kept. The mining
was done on 1a109ba. `.agents/skills/awl-architect/SKILL.md`
carries out one step at a time.

| Step | State |
|---|---|
| 0. Measure again | first pass on 64f1a4c; repeat on the main that step 2 starts from |
| 1. The loop | done: #324, #334, #367, and #325 from another session |
| 2. One owner per fact | waits: DeepSWE has to be run first, and the owner says when |
| 3. Values that cannot be misused | after 2 |
| 4. Two trial moves | after 3 |

Out of scope throughout: `/undo`, `/rewind` and `/fork`; job stopping; long prompts.

## Evidence

825 non-merge commits, each put in one class; 170 pull requests; 122 issues. 55 findings, then checked by agents told to disprove
them: 28 confirmed, 27 weakened, none refuted. The class counts are one agent's label per commit, mostly from the commit message:
read them as sizes.

| # | Pitfall | Evidence |
|---|---|---|
| 1 | One rule or list kept in several places | `quota` is offered to the model and missing from `isTool`, `toolList` and the list for bad arguments in tools.zig. `log.Kind` lacks `retry`, `repeat` and `text_call`, which sessions hold. After argument aliases came in, the log, dashboard and summary still read the old names (90e5771). 33 fixes labelled "dup" |
| 2 | A fixed buffer that cuts without saying so | A 1,024-byte path buffer with `catch continue` left `~/.ssh` readable under a long path (98c8564); the same line in the same file was fixed twice, 14 minutes apart (4a3a5c3). A cut trust file trusted a wrong folder (988a627). 44 "bounds" fixes, not all of them silent cuts |
| 3 | A fact written into text, then parsed back out | One global offset into a tool result (`own_at`) caused two more faults, one a secret leak (aaade07, 543a312, b978ba7) |
| 4 | Outside text printed or cut by hand | Four copies of one cut loop; a private copy hung /usage (046fa75). 50 "bytes" fixes |
| 5 | Server errors guessed from their wording | 11 commits in about 5 chains, each fix breaking a neighbour (6d1158e: any error with "image" in it turned vision off) |
| 6 | Tests that wait on time or share the machine | 54 test repairs |
| 7 | A slow loop with wrong instructions | Unit tests took 52 s where the docs said 3; no way to run one test |
| 8 | Merge conflicts in shared logs | 131 of 387 merges conflicted. CHANGELOG.md and arena/LOG.md are 107 of the 278 conflicting files, and the only cause in 42 merges |

Not supported, and so not in the plan: that file size or import cycles caused bugs; that fixes mostly repair fresh code (72%
within a day, but 63% for other commits).

Looked at again on 948b8bd: the gaps of 1 and `own_at` of 3 are still there. src/ has grown from 50,907 to 57,917 lines.

## Step 1, what came of it

- One unit test, one TUI section or a type check runs alone, in seconds (#324, #325). A name that matches nothing fails.
- One changelog file per change (#334).
- `zig build test` 83 s to 33 to 51 s, lint 42 s to 21 s without its self-test, here on 4 cores (#367). In CI the unit tests take 33 and 39 s;
  two runs before took 62 and 80 s on x86_64, 102 and 105 s on arm64.
- Left out after measuring: the slow credential tests in a step of their own, lint limited to what changed, build steps for the
  parts of e2e.
- Found on the way: a test of `secondName` in sandbox.zig fails when folders come and go in /tmp while it runs. `zig build test` runs
  sandbox.zig's tests before the others for that reason; two runs at once on one machine can still meet it.

## Steps to come

Each is one or more small pull requests, in this order. Any one can be the last.

**0, again.** Repeat the checks above on that main and drop what was fixed meanwhile. Record request logs and session files of
scripted `awl -p` sessions against tests/fake_sse.py. Eight runs of one session (read, edit, bash, write) were the same bytes with these masked:
time stamps, durations (`[time Ns]` in tool results too), process id, port, commit, the scratch folder's name. A build with one word changed
was noticed in both. Trap: a copied .zig-cache gave a stale binary that "passed".

**2. One owner per fact.**
- One tool table for names, needs and schemas. A prototype was +79/-20 lines and +304 bytes. Fixes `quota`.
- Session record kinds as an enum, so that a forgotten kind does not compile (+304 bytes). First: was `awl log` meant to
  hide the three? tests/log_oracle.py knows two of them.
- One function for argument aliases.
- A handler in each row of the slash-command table. Those of /undo, /rewind and /fork call today's code unchanged.
- A settings table, last: tests/facts.py reads those lines by pattern.

**3. Values that cannot be misused.**
- A path type whose join returns an error, in sandbox.zig only, away from `Forker` and `forkCommand`.
- One text module for the four identical cut loops. The escape cleaners differ on purpose and stay.
- Tool results as {notices, output, trailer} in place of `own_at`.
- One pure function that classifies server errors, tested on recorded replies.
- A table of recorded token counts for the context estimate. `compact` is not touched.

**4. Two small file moves, as a trial.** `fetch` out of tools.zig; project and git lookup out of agent.zig. Go on only if agents then
read measurably less on the tasks below.

Left out on purpose: splitting `spawn` or `compact`; a new sandbox policy engine; a new screen painter; regrouping all file-level
variables; removing the import cycle for its own sake; a pure core for the terminal. High risk, or no evidence that they would
have prevented the bugs.

## Did it work: three fixed tasks

Run before step 1, to be run again after steps 2 and 4: same base commit plus the steps, same model, one fresh agent and one clone per task,
all three at once. Each agent is told: work only in this clone; implement the task as a finished change, code, tests and docs, as the
repository asks; do not commit, push or use GitHub; you decide how to test; report in under 150 words what changed and which checks ran.

- **a.** Add a slash command `/folder` to the terminal UI. It prints the absolute path of the project folder as a note.
- **b.** Add a setting `AWL_FETCH_MAX_KB`: the most kilobytes the `fetch` tool gives the model from one page. A whole number, 1 to 1024;
  the default keeps today's behaviour; a bad value stops awl at the start with an error, as other settings do.
- **c.** Add a built-in tool `clock` that takes no arguments and returns the current UTC time as YYYY-MM-DDTHH:MM:SSZ. It is offered only
  with `AWL_CLOCK=on`.

Before step 1, on 5c88b7c, one run each:

| Task | Minutes | Model requests | Shell commands | Peak context, tokens | Tool results, characters | Change |
|---|---|---|---|---|---|---|
| a | 49 | 16 | 21 | 130,580 | 138,970 | 4 files, +24 -2 |
| b | 34 | 12 | 21 | 189,856 | 252,182 | 9 files, +140 -35 |
| c | 75 | 14 | 28 | 178,449 | 229,382 | 7 files, +72 -6 |

Task c edited five places in tools.zig for one tool: its description, its switch, the offer, the call and `isTool`.

Peak context is the largest sum of new, cached and cache-writing input tokens of one request. One run per task, on a machine that three
agents and other tests shared: the minutes say little, and a small difference in the rest says nothing. Two runs per task would be better.
Defects found in review were to be counted too and were not.

## Not checked

Most diffs behind the cited commits were read in part or by message only. The first plan's prototypes were scratch work and are gone.
