# Arena

What a benchmark needs from awl, and scripts that measure awl itself without a model. awl does not use this folder when it runs. The
benchmarks themselves are in [harness-lab](https://github.com/AstralDrift/harness-lab); how to run what is here:
[docs/benchmarks.md](../docs/benchmarks.md).

| File | What it does |
|---|---|
| `harbor/` | lets the benchmark runner Harbor start awl in a task's container |
| `proxy.py` | sits between a harness and the model server, and counts requests, tokens, cost and time |
| `atif.py` | turns a session file into an ATIF trajectory, the format benchmarks read |
| `awl-or.sh` | awl on an OpenRouter model through that proxy, so that its cost is logged |
| `measure_http.py`, `measure_spans.py`, `measure_undo.py` | time awl's requests, its own clock, and `/undo` |
| `beside.py`, `beside.json` | awl's size, start, memory and CPU time beside Pi's, and the samples |
| `notes/` | the plan that makes awl easier for agents to work on; `.agents/skills/awl-architect/SKILL.md` works from it |
| `test_atif.py`, `test_proxy.py` | the tests of `atif.py` and `proxy.py` |
