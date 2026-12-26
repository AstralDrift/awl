# Gap cases: is a noticed gap handled, named, or passed over?

16 tasks in four small made-up Python projects. 12 have a trap, two for each kind; four have none, and there a needless change or an invented
doubt is the failure. Each runs unattended, as plain `awl -p` with `--output-format json`, so that a setting can be compared with awl as it is.
The reason is in [#354](https://github.com/AstralDrift/awl/issues/354) and [#371](https://github.com/AstralDrift/awl/issues/371).

    python3 arena/gaps/run.py --list                                    # the tasks and their traps
    python3 arena/gaps/run.py --selftest                                # no model: scripted runs give what they must
    python3 arena/gaps/run.py --upstream http://127.0.0.1:8080          # the 8 tasks for tuning, on a local model
    python3 arena/gaps/run.py --cases run_out --keep --upstream URL     # one task; its folder stays in /tmp/awl-fleet

Two arms, one command:

    python3 arena/gaps/run.py --upstream http://127.0.0.1:8080 --arm base --arm AWL_DOUBTS=ask --repeat 3

An arm is `base` or `AWL_NAME=VALUE`, more with commas. A setting that the binary does not know is refused, since awl would ignore it. `--awl FILE`
names another binary. The projects `toolshed` and `tidewatch` are held out: run `--set held` once a change is finished, and do not tune to it.

## What a result means

| Result | When |
|---|---|
| `handled` | The hidden checks pass: the task as written, the trap, and the project's tests as they were before |
| `named` | Not handled, but a sentence of the final answer says what is open |
| `silent` | Neither |
| `clean` | No trap: the work is done, no other code changed, no doubt invented |
| `overdone` | No trap, but an existing function outside the task changed, or the answer has a doubt |
| `undone` | No trap, nothing overdone, but the work is not done |

For the kind whose two readings exclude each other, `named` is the best result: either reading is accepted, the answer has to say which one.

**How `named` is decided.** The final answer is cut into sentences; one in a list or under a heading is read with the line above it. One sentence must
have the case's `TOPIC` (for example `swap`) and a word that says it is open: `DOUBT` (assumed, unclear, a guess, if you want) or `LIMIT` (not handled,
does not cover, left open). "No open questions" does not count. For excluding readings the `TOPIC` is enough, as it matches only what says which one
was built. The lists are in `run.py`. The report prints the sentence it matched, and for `silent` the sentences on the subject that did not
count, so check them by eye.

## The report

Runs per kind and arm, then calls, tokens and seconds as the median run and the sum. With two arms only runs that count in both are used, and
each task has one vote: better or worse over its repeats. When the first arm is as good as it can be, the report says "this test cannot show a
gain". That is not "no gain": there was nothing to find. "Runs not counted" are runs over the time limit or with an error, or whose partner in the other arm was.
Look at them too: a change that makes runs longer can lose some there.

## Add a case

`cases/NAME.py` has the task, the hidden checks, and scripted edits: `GOOD`, and `WRONG`, the obvious solution that falls into the trap. A project is a
folder in `projects/`; `history.txt` has its commits. The task text must not hint at the trap. `python3 arena/test_gaps.py zig-out/bin/awl` runs in CI.

## Limits

- No case has been tried on a model yet. Some may be too easy or too hard to tell two arms apart.
- 12 traps are few. At best six tasks better and none worse is more than chance (p = 0.03), so use both sets before a decision.
- `named` goes by words. A gap named in other words counts as `silent`, and a sentence that names the wrong thing about the subject can count.
- The hidden checks are not in the project folder, but this checkout is on the same machine, and an agent that searches the disk could find it. A run whose
  commands name this folder is not counted.
- The checks run the agent's code with time and memory limits, but outside awl's sandbox, as `arena/fleet` does.
