# Arena

`arena/` holds the task runner, reports, and the scripts that measure a change to awl.
How to run a tier: [docs/benchmarks.md](../docs/benchmarks.md).

`python3 arena/measure_spans.py [AWL]`: what the times in awl's session file cover, beside a clock outside awl. No model; run it on a quiet machine.

## Mining sessions (`arena/mine.py`)

    python3 arena/mine.py SESSIONS... [--by model,tier,task] [--results FILE]

`SESSIONS` are awl session `.jsonl` files, or directories of them. A results `.jsonl`
from `arena/run.py` can sit in the same list, or be named with `--results`, so a run
that has a verdict can report pass rates. `mine.py` reads session files as they are
on `main`. ATIF is #111 and is not read here.

The detectors, and what each counts: `python3 arena/mine.py --help`, or the top of that file.

The last month of arena sessions is not in this tree. Those tables belong under
`arena/notes/` and are tracked in
[#162](https://github.com/AstralDrift/awl/issues/162). A cloud run does not have
the session files.

## Measuring request writes

`python3 arena/measure_http.py [AWL]`: does awl send its HTTP request in small writes, and would one write be faster (#422). No model.

## Rules for using a detector

- A detector is a review candidate until its precision is checked on 10 samples.
- A fix found on a tier is judged on another tier, or on Terminal-Bench 2.1, which
  the detectors never saw.
- Report recoveries and regressions per paired task, not only the net change.
- Run each A/B x2 at least, and say when a difference is inside rerun noise.

`evolve.py` writes paired recoveries and regressions to `lessons.md`. After a
probe it also checks that a proposal's trigger does not fire on most passing
runs. A trigger that fires on most passing runs is rejected: it does not name
the failure it claims to fix.

Offline check: `python3 arena/test_mine.py`.
## ATIF trajectories

After a Harbor trial, `arena/harbor/awl_agent.py` converts the awl session under the trial logs
to `trajectory.json`. Offline:

    python3 arena/atif.py SESSION.jsonl -o trajectory.json
    python3 arena/test_atif.py

Scan one finished arena job (needs a live model run first; CI does not run this):

    uvx atif-scan@latest arena/results/tb/jobs/JOB

## Measuring `/undo`

`python3 arena/measure_undo.py` measures what the snapshots for `/undo` add to a command in trees of 100, 10k and 100k files (no model; run it on a quiet machine).
