# arena

Benchmark and measurement scripts. Task fixtures live under `tasks/`. Terminal-Bench through
Harbor is in [docs/benchmarks.md](../docs/benchmarks.md).

## ATIF trajectories

After a Harbor trial, `arena/harbor/awl_agent.py` converts the awl session under the trial logs
to `trajectory.json`. Offline:

    python3 arena/atif.py SESSION.jsonl -o trajectory.json
    python3 arena/test_atif.py

Scan one finished arena job (needs a live model run first; CI does not run this):

    uvx atif-scan@latest arena/results/tb/jobs/JOB
