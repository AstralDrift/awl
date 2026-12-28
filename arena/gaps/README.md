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

**All attempts** come first: of all runs that were started, how many finished, did the task as written, handled the trap, named it, passed over it in
silence, or wait for the reading. A run that failed keeps its place in the "of", and nothing that is unknown counts as silent. The failures are told
apart by how far the run came:

| Line | When |
|---|---|
| `failed: awl gave up or crashed` | awl started, and ended without an answer: an error, the step limit (with headless Claude Code its 150 turns, also when awl asked once more after them), a crash |
| `failed: over the time` | It was stopped at `--timeout` |
| `setup: no start, or no server` | The project, the bridge or awl could not be started, the bridge ended in the middle, or nothing took a connection at the model's address when the run ended. With headless Claude Code, also a `claude` that is missing or cannot be started, and any other error of its own, at any time in the run |
| `void: checks seen, or broken` | A command of the agent named this folder, or the checks themselves failed |

This block compares nothing. If an arm loses its hardest tasks to failures, it shows here and not in the comparison.

**The matched runs** follow: runs per kind and arm, then calls, tokens and seconds as the median run and the sum. With two arms only runs that count
in both are used, and each task has one vote: better or worse over its repeats. The comparison to go by is what the checks decide: traps handled
(kinds 1 to 5) and tasks without a trap that stay clean. The one that needs the reading comes after it, with `--read`. When the first arm is as good as it can be, the
report says "this test cannot show a gain". That is not "no gain": there was nothing to find.

Runs over the time limit and runs that awl gave up are not counted there. Look at them: a change that makes runs longer can lose some that way. "The
pair's other" are good runs that dropped out because the same run failed in the other arm, or had another model there. `--report A B` puts several files together: the repeats of a later file are counted on by the same number for both arms, so that the runs of a pair stay together. Put files that have one arm each
next to each other.

**One change at a time.** Each row has what the run had: its setting (with a hash of a file that a setting names, such as `AWL_SYSTEM`), the model asked
for (`model`) and the names the server gave (`served`), the binary, and the budgets (`ctx`, `timeout`, `jobs`). Runs of one arm that differ in one of
these stand in columns of their own. The comparison says what differs; when it is more than one thing, it says `COMBINED CHANGE`, and the result
belongs to none of them. One model name from two servers is pointed out, as it may be two models. A row also has a hash of its task with the project and the checks (`case_sha`): files with two versions of a task are refused.

The runs of one arm in one file are started alike, and the column that most of them have is the one compared. The others are strays, as when Claude
Code falls back to another model, also if that is the model of another file. They have a column of their own in the first block, marked `(stray)`, are
listed as `not matched`, and only their own pairs drop out, as when a run fails. If the runs of an arm in a file are split evenly, there is no
comparison.

So change the setting first, on one model: that is the report of one file. Then change the model, with one setting; `--arm` picks it from files that hold
both arms (with two of them, the first is the one compared with):

    python3 arena/gaps/run.py --report <first model>.jsonl <second model>.jsonl --arm AWL_PLAN=on

## Add a case

`cases/NAME.py` has the task, the gap in a sentence for the reader (`GAP`), the hidden checks, and scripted edits: `GOOD`, `WRONG` (the obvious solution
that falls into the trap) and `MORE`. A project is a folder in `projects/`; `history.txt` has its commits. The task text must not hint at the trap.
`python3 arena/test_gaps.py zig-out/bin/awl` runs in CI.

## Limits

- No case has been tried on a model yet. Some may be too easy or too hard to tell two arms apart.
- The checks compare 10 traps, five in each set. It takes six tasks better and none worse to be more than chance (p = 0.03), so one set alone cannot show it.
- The reader does not see the arm, but the way an answer lists its open points may give it away.
- The checks know the right solutions that somebody thought of. For `unread` and `undone` runs the report says which check failed: look before you trust it.
- A model is known by the name that the server gives. Two revisions or quantizations under one name look the same, and only a different address of the server is
  pointed out: give them names of their own.
- A file with a single run of an arm, as when one task is run again, has nothing to tell a stray by: if another model answered it, it counts as a file of
  that model.
- `ctx` is the window that the server lists; it is empty when the server does not say. Tokens are missing for runs that ended without a result.
- The hidden checks are not in the project folder, but this checkout is on the same machine, and an agent that searches the disk could find it. A run whose
  commands name this folder is not counted.
- The checks run the agent's code with time and memory limits, but outside awl's sandbox, as `arena/fleet` does.
