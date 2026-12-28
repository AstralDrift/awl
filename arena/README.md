# Arena

What benchmarks need from awl, and the scripts that measure awl itself without a model. What each file is for:
[docs/benchmarks.md](../docs/benchmarks.md). The benchmarks, the log of experiments and the behaviour cases are in
[harness-lab](https://github.com/AstralDrift/harness-lab).

## ATIF trajectories

After a Harbor trial, `arena/harbor/awl_agent.py` converts the awl session under the trial logs
to `trajectory.json`. Offline:

    python3 arena/atif.py SESSION.jsonl -o trajectory.json
    python3 arena/test_atif.py

## The restructuring plan

[notes/2026-12-26-restructuring-plan.md](notes/2026-12-26-restructuring-plan.md): the steps that make awl easier for agents to work on.
It stays here because `.claude/agents/awl-architect.md` works from it.
