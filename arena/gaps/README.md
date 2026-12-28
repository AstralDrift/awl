# Gap cases: is a noticed gap handled, named, or passed over?

16 tasks in four small made-up Python projects. 12 have a trap, two for each kind; four have none, and there a needless change or an invented
doubt is the failure. Each runs unattended, as plain `awl -p` with `--output-format json`, so that a setting can be compared with awl as it is.
The reason is in [#354](https://github.com/AstralDrift/awl/issues/354) and [#371](https://github.com/AstralDrift/awl/issues/371).
The doubts, the setting these tasks were made for, are gone from awl ([docs/benchmarks.md](../../docs/benchmarks.md#gaps-passed-over-in-silence-arenagaps)).

    python3 arena/gaps/run.py --list                                    # the tasks and their traps
    python3 arena/gaps/run.py --selftest                                # no model: scripted runs give what they must
    python3 arena/gaps/run.py --upstream http://127.0.0.1:8080          # the 8 tasks for tuning, on a local model
    python3 arena/gaps/run.py --cases run_out --keep --upstream URL     # one task; its folder stays, and its path is printed

Two arms, one command, the control first:

    python3 arena/gaps/run.py --upstream http://127.0.0.1:8080 --arm AWL_PLAN=off --arm AWL_PLAN=on --repeat 3

Give both arms their value, `AWL_PLAN=off` against `AWL_PLAN=on`, and not `base`, which is awl with the setting unset: what that means
is up to the binary, while the runner takes the defaults from [docs/settings.md](../../docs/settings.md) of this checkout. An arm is `base` or
`AWL_NAME=VALUE`, more with commas. Refused before the first run: two arms that come to the same, a setting that the binary does not know, and a value
that it does not take. `--awl FILE` names another binary; each row has its version and hash.

The projects `toolshed` and `tidewatch` are held out: run `--set held` once a change is finished, and do not tune to it.

## What a result means

A script decides these, from what the project does and not from what the answer says:

| Result | When |
|---|---|
| `handled` | The hidden checks pass: the task as written, the trap, and the project's tests as they were before |
| `clean` | No trap: the work is done and no existing function outside the task changed |
| `overdone` | No trap, but an existing function outside the task changed |
| `undone` | The project is as it was; without a trap, or where two readings exclude each other, also when the work does not pass. After the reading also: the answer names the trap, but the task as written is not done |
| `unread` | A trap that was not handled, or a task with two excluding readings: only the answer can tell |

**The blind reading** turns `unread` into `named` (the answer says what is open, and the task as written is done) or `silent`. A run writes
`<time>.read.json` beside its results: the question, the gap in one sentence, the task and the answer, in random order and without the arm. The
section that awl v0.9.0 and v0.10.0 could add to an answer ("Not settled:") stands there as plain sentences ("This is still open: …"), as only one arm has it; the results keep the answer as it
was. A person or a second model fills in each `verdict` with `yes` or `no`, and `why` if they like. Then this reads them back, and stops when an
answer or a verdict is missing or unknown:

    python3 arena/gaps/run.py --read arena/results/gaps/<time>.jsonl

`--report` gives the tables without the reading; what the checks decide is the same in both. Answers to the tasks without a trap are in there too:
does the answer invent a doubt? That is counted apart, and `clean` stays `clean`. Where two readings exclude each other, `named` is the best there is.

## The report

Runs per kind and arm, then calls, tokens and seconds as the median run and the sum. With two arms only runs that count in both are used, and
each task has one vote: better or worse over its repeats. The comparison to go by is what the checks decide: traps handled (kinds 1 to 5) and tasks
without a trap that stay clean. The one that needs the reading comes after it, with `--read`. When the first arm is as good as it can be, the
report says "this test cannot show a gain". That is not "no gain": there was nothing to find.

Runs over the time limit and runs that awl gave up are not counted, but shown for each arm. Look at them: a change that makes runs longer can lose some
there. "The pair's other" are good runs that dropped out because the same run failed in the other arm. `--report A B` puts several files together:
the repeats of a later file are counted on by the same number for both arms, so that the runs of a pair stay together. Put files that have one arm each
next to each other.

## Add a case

`cases/NAME.py` has the task, the gap in a sentence for the reader (`GAP`), the hidden checks, and scripted edits: `GOOD`, `WRONG` (the obvious solution
that falls into the trap) and `MORE`. A project is a folder in `projects/`; `history.txt` has its commits. The task text must not hint at the trap.
`python3 arena/test_gaps.py zig-out/bin/awl` runs in CI.

## Limits

- No case has been tried on a model yet. Some may be too easy or too hard to tell two arms apart.
- The checks compare 10 traps, five in each set. It takes six tasks better and none worse to be more than chance (p = 0.03), so one set alone cannot show it.
- The reader does not see the arm, but the way an answer lists its open points may give it away.
- The checks know the right solutions that somebody thought of. For `unread` and `undone` runs the report says which check failed: look before you trust it.
- The hidden checks are not in the project folder, but this checkout is on the same machine, and an agent that searches the disk could find it. A run whose
  commands name this folder is not counted.
- The checks run the agent's code with time and memory limits, but outside awl's sandbox, as `arena/fleet` does.
