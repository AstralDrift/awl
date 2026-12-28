# Running the benchmarks

For people working on awl. Nothing here is needed to use it. Whether a change to awl makes it solve more tasks, or the same tasks with
fewer tokens or less time, is measured in a repository of its own, [harness-lab](https://github.com/AstralDrift/harness-lab): paired runs of
two builds on Terminal-Bench and DeepSWE tasks, other harnesses beside awl, and the rules for when a difference counts.
Its [README](https://github.com/AstralDrift/harness-lab#readme) has the commands.

Also there, under [research/](https://github.com/AstralDrift/harness-lab/tree/main/research):

- the log of every experiment on awl up to 2026-12-28: hypothesis, change, result, decision. Read it before you try an idea again.
- small test sets of how awl behaves: gaps that it notices and passes over, situations in which agents failed their person, and commands
  that a model judges in the user's place.

awl's own task runner and prompt tuner, which older changelog entries name, are gone. The last commit with them is
[`e405d31c`](https://github.com/AstralDrift/awl/tree/e405d31c2a71f22c435c35c8620d01e827c4ee41/arena).

## What stays in this repository

harness-lab loads the first three from an awl checkout, so their paths are fixed:

- `arena/harbor/awl_agent.py`: awl's adapter for [Harbor](https://github.com/harbor-framework/harbor). It uploads the static binary into each
  task container and writes `trajectory.json` (ATIF) from the session after the trial.
- `arena/atif.py`: a session file as an ATIF trajectory ([embedding.md](embedding.md)).
- `arena/proxy.py`: the proxy that every measured run goes through. It records requests, tokens, cached tokens, cost and model time.
- `arena/awl-or.sh`: an interactive awl on an OpenRouter model through that proxy, so that its tokens and cost are logged. It needs a key in
  `~/.local/state/awl-arena/openrouter.key`, and it costs money.

Measured without a model, on a quiet machine:

    python3 arena/measure_spans.py     # what the times in a session file cover, beside a clock outside awl
    python3 arena/measure_http.py      # does awl send its request in small writes, and would one write be faster
    python3 arena/measure_undo.py      # what the snapshots for /undo add to a command, in trees of 100 to 100,000 files
    python3 arena/beside.py run DIR --out FILE.json    # size, start, memory and CPU time beside Pi

The last one gives the numbers in [comparison.md](comparison.md#awl-beside-pi-size-start-memory-and-cpu-time); its samples are in
`arena/beside.json`.
