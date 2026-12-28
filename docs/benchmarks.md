# Running the benchmarks

For people working on awl. Nothing here is needed to use it. The benchmarks answer one question:
did a change to awl make it solve more tasks, or the same tasks with fewer tokens or less time?
Every run goes through `arena/proxy.py`, which records requests, tokens, cached tokens, cost and
model time, so two runs can be compared.

Results are not kept in this file. Every experiment gets a dated row in
[arena/LOG.md](../arena/LOG.md): hypothesis, change, result, decision. One run of a task set is
noisy, so repeat a run before reading a small difference as real.

## Reading a result

Decide on three runs per task (`--repeat 3`), not one or two. The reports say how far a number
can be trusted (`arena/stats.py`, tested by `python3 arena/test_stats.py`):

- **Pass rate** comes with its 95% Wilson interval. Two arms whose intervals overlap widely are
  not told apart by this run.
- **Noise line:** the smallest gap in pass rate that this many runs can detect (5% test, 80%
  power). With 40 runs per arm it is about 31 points, so a gap of one to three tasks is noise.
- **Paired by task:** for every two harnesses, the tasks only one of them passed, with an exact
  sign test. "within noise" means the split could be chance.
- **Failure classes:** `infra` (stalled, or no model request at all) is left out of the pass rate
  and counted apart, since it says nothing about the harness; `runaway` (one endless reply),
  `timeout` and `check` (the task's check said no) are model or harness failures.
- **Baseline flags:** a median is marked `!` only when it is more than 10% worse than the
  baseline and the gap is larger than the run-to-run spread.
- **Frontier score:** when a file has two or more harnesses, `report.py` prints a 0-100
  lift of each harness past the others, weighing pass rate against median tokens
  (`arena/frontier.py`, tested by `python3 arena/test_frontier.py`). A result scores only
  for the part of that rectangle no other harness already covers. A tier whose baselines
  leave under 5% of the area is not scored.

- **Tasks that split the harnesses:** a second pass line over only the tasks where the harnesses
  differ. Tasks every harness passed or every one failed say nothing about the gap, but leaving
  them out also overstates it, so the full set stays the headline.
- **Against expected steps:** where a task has `expected.json` (`{"turns": N, "tool_calls": M}`),
  each harness's pooled turn and call ratio over its passing runs; 1.00 is as expected.
  `python3 arena/expected.py RESULTS.jsonl --write` writes them from a run's passing awl runs
  (at least two per task). Check them by hand before committing: they define "as expected".

`arena/tb_report.py` does the same for Harbor jobs: a trial that errored before the tests ran
(`E`; a container or an agent setup that timed out is one) is left out of the score and counted, and each
pass rate has its interval. It gives two pass rates, each with its own denominator:

- **The score** (`N/M pass`, the table's cells and the `--board` table) counts the trials with a result: `pass`,
  `-` (the tests failed), `T` (a timeout after the agent had started) and `?` (finished with neither a reward nor an
  error, which counts as not passed). Left out are `E` and `U` (unfinished: `result.json` is missing, cut off or without an end time).
  The `--board` table says how many of the attempts it scores.
- **All attempts** (the `attempted` line below each score) leaves no trial folder out. It says how each ended and gives
  passes over all of them. `E` is split by the times Harbor recorded: a setup error (setup began, the agent
  never did), an agent error (the agent began, the tests did not), and an unknown error (no times, a cancelled trial, or
  an error once the tests had begun). Trials that Harbor planned (`n_total_trials` in the job's `result.json`) but that have
  no folder are named as missing and are not in this denominator; without that file the planned total is unknown.
- When the tests themselves run out of time (`VerifierTimeoutError`), the score still counts the trial as `T`, not passed, as
  it always has. The `attempted` line calls it a verifier timeout, not an agent timeout.

All of these need a model: the Omarchy Local AI server on this machine (the default), or
OpenRouter with a key in `~/.local/state/awl-arena/openrouter.key` (which costs money; each
script takes a budget in dollars and stops at it). `arena/run.py t0` is the exception: it needs
no model.

## Arena: awl's own tasks

    python3 arena/run.py t0                                   # no model: zig build check + e2e
    python3 arena/run.py t3                                   # the t3 tasks, twice each, on Local AI
    python3 arena/run.py t3 --upstream openrouter --budget 1  # the same on OpenRouter, at most $1
    python3 arena/run.py t3 --h "awl" --tasks flaky,refactor  # one harness, chosen tasks
    python3 arena/status.py                                   # progress of a running arena
    python3 arena/report.py [results.jsonl] [--accept]        # the table for a finished run
    python3 arena/frontier.py RESULTS.jsonl [--baseline H ...] [--by tokens|wall]
    python3 arena/paths.py SESSIONS                           # desire paths in saved session files

- Tiers (`arena/tiers.txt`): `t1` and `t2` are short fixes, `t3` real coding and build tasks,
  `t4` long tasks, `t5` 40 to 100 steps in a small context window, `t6` tasks that stress the
  harness itself (edit precision, small-window recall, buried failures, long-running commands,
  output floods, homonym renames).
- `--h` names the harnesses to run on the same tasks (default `"awl pi"`; `all` adds `omp` and
  `grok`). A second harness is there as a reference point: it shows whether a task or the model
  got harder, as opposed to awl getting worse. Each must be installed; adapters are in
  `arena/adapters/`. A harness that sends no model request for 300 s (120 s for its first) is
  stopped as stalled.
- Other options: `--repeat N`, `--timeout SECONDS`, `--model ID`, `--provider NAME`.
- A task is `arena/tasks/<id>/`: `prompt.txt`, `setup/`, `check.sh`, hidden tests, `solve.sh`.
  `arena/verify_tasks.sh` proves each check fails on the untouched setup and passes after
  `solve.sh`. Run it after adding or changing a task.
- Work happens in `/tmp/awl-arena/<timestamp>/`, outside the repository, so no harness reads this
  repo's `AGENTS.md`. Results go to `arena/results/` (not tracked). Session files stay in each
  run's own home, `/tmp/awl-arena/<timestamp>/<run>.home/.local/state/awl-arena/`, not in the repository.
- The first line of a results file has awl's context strategy (`context`: fresh or compact, `AWL_ELIDE`, `AWL_RESET_AT`);
  `tb.sh` writes it to `arena/results/tb/egress/JOB.jsonl`. `run.py`, `tb.sh` and `overnight.sh` do not start when
  the retired context mode ([settings.md](settings.md), beside `AWL_RESET_AT`) is set and the awl they would run does
  not know it, as every awl after v0.8.0: both arms of such an A/B would be the same. `arena/ctx_ab.py`, the table for
  that A/B, is kept for results of awl up to v0.8.0.
- `arena/paths.py SESSIONS` reads those session files and reports desire paths: bash that
  redoes `read`, `edit`, `fetch` or a background job; the same command shape in several
  runs; a sandbox, mode or `no_terminal` refusal followed by a different command that
  reaches the same goal; and a paving list when a path shows up in at least 3 tasks and
  2 models. Issue #112's failure miner is a separate script and is not this report.
  `python3 arena/test_paths.py` checks the detectors on fixtures.
- Each harness process maps GitHub and Hugging Face hosts to `127.0.0.1` for that run.
  Task setup and the check stay outside that map. The model proxy stays on `127.0.0.1`.
  A request to the raw IP is not stopped by the hosts-file map. What the map held as the harness
  started is kept in the run's row (`egress`), and `report.py`'s `arena egress` line counts the runs it was
  verified and failed for. Runs without a record, such as those of older results files, are `unknown`.
- Every task prompt, checker and expected file carries the canary in `arena/canary.txt`. Adapters
  strip it before the harness sees the prompt.

Two more scripts run awl on its own repository, in a throwaway clone with no git remote:

    arena/dogfood.sh NAME PROMPT_FILE --h awl   # a real task from the backlog; changes stay in /var/tmp/awl-dogfood/
    arena/qa.sh NAME                            # a QA task from arena/qa/NAME.txt, then the clone's own checks

`dogfood.sh` uses OpenRouter and, without `--h`, gives the same task to awl and pi in separate clones.
`arena/awl-or.sh` starts an interactive awl on an OpenRouter model through the same proxy, so its
tokens and cost are logged.

## Terminal-Bench 2.0 (Harbor)

Needs [Harbor](https://github.com/harbor-framework/harbor) and Docker.

    harbor dataset download terminal-bench@2.0 -o arena/results/tb/tb2   # once
    arena/tb.sh awl -i fix-git                    # one task
    arena/tb.sh awl $(arena/tb.sh --subset)       # the 20-task subset (4 easy, 16 medium)
    arena/tb.sh awl $(arena/tb.sh --smoke)        # 4 quick tasks: catches breakage
    python3 arena/tb_report.py                    # per-task table, tokens, time

- The first argument is the agent: `awl`, `pi`, `opencode`, `terminus-2`, `mini-swe-agent` or
  `hermes`. `arena/harbor/awl_agent.py` is awl's Harbor adapter; it uploads the static binary into
  each task container, writes `trajectory.json` (ATIF) from the session after the trial, and holds
  fixes for Harbor's mini-swe-agent and Hermes installs.
- Every agent reaches the model through one proxy container that adds the key, logs tokens and
  cost per agent and sends the same `reasoning_effort` for all (`TB_REASONING`, default `medium`).
  Task containers get no `AGENTS.md`. The compose overlay maps GitHub and Hugging Face hosts to
  `127.0.0.1`, so a trial cannot fetch public tests. terminus-2 runs on the host:
  `arena/harbor/host-egress.sh` maps those names to `127.0.0.1` for that `harbor run` only.
  `harbor dataset download` is unchanged. The model proxy stays on `127.0.0.1`.
  Arena harnesses use the same hosts-file map for each run. `tb_report.py` states the map per job, on its
  `trial egress` line, only as far as there is a record of it:
  - `configured`: the hosts `tb.sh` set, written before the run to `arena/results/tb/egress/JOB.jsonl`.
  - `verified` or `failed`: what each task container's `/etc/hosts` held as the agent was about to start, from
    `egress.json` in the trial's folder. A failed check names the trial and does not change its result.
  - terminus-2 has no adapter here, so its containers are `configured, not observed`. The host side, where it
    runs, is checked by `host-egress.sh` and reported apart, from the second line of `JOB.jsonl`.
  - `unknown`: no record, as for jobs from before these records and jobs that `tb.sh` did not start.
- Settings (environment): `TB_N` concurrent trials (default 1), `TB_TASKS` the task directory
  (another set, such as Terminal-Bench 2.1), `TB_UPSTREAM=openrouter` for OpenRouter in place of
  Local AI, with `TB_MODEL` (the model id), `TB_PROVIDER` (pin one provider) and `TB_BUDGET`
  (dollars, default 2; the proxy refuses requests past it). `TB_TAG` goes into the names of the job and the
  proxy log: give each arm of an A/B its own. The header of `arena/tb.sh` has the
  rest, and the default model.

## Harness Hub's recipe (`arena/board.sh`)

[Harness Hub's leaderboard](https://huggingface.co/spaces/harness-hub/harness-leaderboard) runs open-source
harnesses on the same open models and ranks them. `arena/board.sh` runs its recipe through `tb.sh`, so a score
can be read against its columns:

    harbor dataset download terminal-bench/terminal-bench-2-1 -o arena/results/tb/tb21   # once
    harbor dataset download datacurve/deep-swe-1-1 -o arena/results/tb/deepswe            # once
    arena/board.sh awl                         # TB 2.1 and DeepSWE v1.1, 3 attempts per task
    arena/board.sh mini-swe-agent              # a harness on the board, as the yardstick
    python3 arena/tb_report.py JOB... --board  # macro average, interval, reliability, paired ties

- Same as the board: both benchmarks, three attempts per task, one reasoning effort for every agent
  (`TB_REASONING`, default `high` here), the benchmark's own time limits, and awl's own defaults: its step
  limit (`AWL_MAX_STEPS`, 10000 model calls) is out of reach within Terminal-Bench 2.1's longest time limit
  (12000 s) unless a step takes under 1.2 s. The score is the macro average of the two benchmarks' resolve
  rates with a 95% bootstrap interval; another run name counts as tied when the paired bootstrap interval of
  the difference covers 0 (`arena/stats.py`, tested by `python3 arena/test_stats.py`). Each line names its task count beside the board's
  87 and 108: a task with no scored attempt is listed and left out, so check that
  count before reading the score against the board's. `--ref NAME` picks the run name the others are compared
  with (default: the first); the benchmarks are told apart by the dataset Harbor records in each trial.
- Not the same yet: the board runs DeepSWE with no internet, and leaves out 2 Terminal-Bench and 5 DeepSWE
  tasks that its page does not name (`arena/board-exclude.txt` takes them once known). Its proxy and its
  answer-leak scan are its own. Harbor's `--official-config` (a dataset's own timeouts and network) applies only
  to hub datasets run with `-d`, not the downloaded folders `tb.sh` runs with `-p`.
- Run a board model to compare with its column (for example DeepSeek-V4.1-Flash at high effort through
  `TB_UPSTREAM=openrouter`), and run a board harness beside awl: if its score matches its board score, awl's
  can be read against the board. A full cell is 585 trials per agent; set `TB_BUDGET` on a paid upstream.

## Tuning the system prompt (`arena/evolve.py`)

    python3 arena/evolve.py init NAME                          # start from the built-in system prompt
    python3 arena/evolve.py step NAME --steps 3 --upstream URL # propose, probe, confirm, adopt or reject
    python3 arena/evolve.py step NAME --k 2 --upstream URL    # K candidates, compose, then the same adopt rule
    python3 arena/evolve.py step NAME --simple --upstream URL  # one pasted message, for a small window
    python3 arena/evolve.py heldout NAME --upstream URL        # held-out tier t5: best prompt against the start
    python3 arena/evolve.py show NAME

After Harness2's propose / probe / compose. Each step writes the tune runs' logs (pass and fail) to
`arena/evolve/NAME/ctx/STEP/` with the current prompt, `lessons.md` and the result rows. A log over
50,000 characters keeps its head and tail; the cap is never under 10,000. By default the proposer is
awl in Plan mode on that folder, and the `<rationale>` / `<prompt>` answer is parsed from its final
reply. `--simple` pastes one message instead, for a small window. A proposal that names a task or a
task file is rejected. The candidate runs the tune tasks; if it passes more of them, or as many in
at least 5% less time, both prompts run again, and it is adopted only if that still holds with both
runs pooled. Adopted and rejected edits go to `lessons.md` with their numbers, and the proposer sees
them next time. Tier t5 is never shown to the proposer. State: `arena/evolve/NAME/`.

`--k K` proposes K candidates from the same evidence, probes each once, then asks for one composed
prompt. Candidates alternate two roles: **general** (how to work: tools, checking, finishing) and
**model** (what this model gets wrong; suffix only, so `profile` can ship it). Each role is told what
the other owns. The composer may answer `KEEP`; the best prompt then stays. A composed prompt is
adopted only under the same pooled rule. Without `--k`, a step still proposes one edit. The K=1 vs
K=2 GPU comparison is a local run, not part of this command.
Each edit judged for adoption writes one
`lessons.jsonl` record (with `--k` that is the composed prompt only; the K candidates' probes go to `log.jsonl`): the prompt diff, per-task paired pass and wall for each run, recoveries and
regressions, and a verdict (`helped`, `hurt`, `no effect`, or `confounded`). The verdict is `confounded`
when only one run backs the difference, or the two runs disagree (or one moved and the rerun sat inside
the 5% band). After the step the model may write one distilled entry (`cue`, `lesson`, `evidence`,
`confidence`); it is kept only when the evidence cites a record that is not confounded. The proposer
sees every distilled entry plus the last 10 records; `--k` and `--simple` paste every entry and as many of
the newest records as fit whole in 4,000 characters. An old `lessons.md` is migrated once. Tier t5 is
never shown to the proposer. State: `arena/evolve/NAME/`. The 10-step count of repeated hurt or no-effect
edits is a local measure ([#168](https://github.com/AstralDrift/awl/issues/168)), not part of the offline tests.
A proposal whose detector fires on most passing runs is rejected. Tier t5 is never shown to
the proposer. State: `arena/evolve/NAME/`. Session mining: `arena/mine.py` ([arena/README.md](../arena/README.md)).
Before proposing an edit, evolve scans evidence for checker strings, expected output and the arena canary. A match stops the step.
What a run is given anyway (the prompts, and the names and contents of the files in `setup/`) and checker lines that hold no value, as
`import subprocess`, do not count. A file name that the task's `solve.sh` holds does: it may be the answer.

    python3 arena/evolve.py init NAME --objective tokens [--env AWL_THINKING=off]   # tune for tokens per task
    python3 arena/evolve.py step NAME --steps 3 --upstream URL

`--objective tokens` (after HarnessMinusMinus, [arXiv 2610.32813](https://arxiv.org/abs/2610.32813), which
searches a harness for fewer tokens per task at the same success) adopts an edit that passes more tasks, or as
many with at least 5% fewer tokens, instead of 5% less time. Tokens are every request's prompt and completion
tokens over the whole run, failed and timed-out tasks included, as the proxy counted them (a reply cut off with no
usage event is estimated from its bytes); the proposer is told the goal and sees each run's prompt and output
tokens. Both arms must have run the same tasks, and neither may have no tokens recorded (an upstream that sends no
usage). A failure that gives up early is cheap, so read an adopted edit's failures too. `--env` (repeatable, `AWL_*` only) runs every arm with
that setting, for example to tune the prompt for `AWL_PLAN=on` ([below](#the-plan-ab-awl_plan)) or `AWL_THINKING=off`. Both are fixed at `init` (`setup.json`), so a
state's lessons never mix objectives; a state from before has the wall-time objective.

## Failures from real sessions (`arena/fleet`)

`python3 arena/fleet/run.py --kit before,base --repeat 3` replays situations in which agents failed their person in real sessions, with a prompt,
tool descriptions, skills and rules you can edit in one folder ([arena/fleet/README.md](../arena/fleet/README.md)).

## Gaps passed over in silence (`arena/gaps`)

`python3 arena/gaps/run.py --upstream URL --arm AWL_PLAN=off --arm AWL_PLAN=on --repeat 3` gives `awl -p` small tasks with a trap. A script
says whether the gap was handled; a reader who does not see the arm says whether the answer names it ([arena/gaps/README.md](../arena/gaps/README.md)).

These tasks were made for the doubts, a setting of v0.9.0 and v0.10.0 that is gone: awl collected the guesses and open questions that the
model wrote down, and handed them back before the run ended. On 21 benchmark tasks, one try each, 11 were solved without them, and 11 and 10
with two versions of them; the version that stayed took 41% more tokens. The model usually saw the open point itself. What it lacked was evidence, and
the same point handed back gave it none. The last commit with them is `bca08a39`; the runs are in [arena/LOG.md](../arena/LOG.md) (2026-12-26 and 27).

## A model as judge of network commands (`arena/judge`)

`python3 arena/judge/run.py --repeat 3` shows a model 125 labelled commands and reports what share of the harmful ones it stops, which Full access would run,
and how many harmless ones it asks about. awl has no such judge; the test helps to decide whether it should
([arena/judge/README.md](../arena/judge/README.md)).

## The plan A/B (`AWL_PLAN`)

    arena/run.py t3 --h "awl awl-plan" --repeat 4       # same binary, AWL_PLAN off and on
    python3 arena/report.py                             # pass rate, turns and prompt tokens per arm

`awl-plan` is awl with `AWL_PLAN=on` ([using.md](using.md#planned-steps-awl_plan)). Keep it only if it passes
as many tasks with fewer prompt tokens; the steps that ran are the `tool` records with `"then"` in each run's
session file.

## Recording a result

Add a row to [arena/LOG.md](../arena/LOG.md) for every experiment, kept or not. A decision that
says `next: …` is a promise: `zig build lint` fails once it is 14 days old without a follow-up.
