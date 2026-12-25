# awl beside other harnesses

Two comparisons on one RTX 4090, and one of two awl prompts. awl solved no more tasks than the best
of the others in either comparison. The README has the summary.

## Muse Glimmer 1.5 on one RTX 4090

We ran [10 Terminal-Bench 2.1 tasks](https://github.com/AstralDrift/harness-lab/blob/main/tasks/wide10.txt)
one at a time with Muse Glimmer 1.5 30B INT4 (Q4_K), DFlash-2 and xhigh reasoning.
We ran each reference harness once per task, then reran awl after tuning on this set.

| Harness | Solved | Model calls | Output tokens | Model time |
|---|---:|---:|---:|---:|
| awl [fbc08cb](https://github.com/AstralDrift/awl/commit/fbc08cb) | 8/10 | 237 | 132,943 | 16m 56s |
| Pi | 8/10 | 251 | 149,312 | 18m 09s |
| Oppi | 10/10 | 274 | 200,298 | 25m 00s |
| goose | 10/10 | 297 | 200,517 | 25m 28s |

awl used the fewest calls and generated the fewest tokens. Oppi and goose solved every task.
Totals include failed attempts. Model time sums the time the proxy spent on model requests.
It excludes time spent running tools between calls.

The first awl build (`b0041d3`) also solved eight tasks. The newer build generated 52% fewer
tokens and spent 31% less time on model requests, though calls rose from 140 to 237 and
prompt tokens rose from 2.3 million to 7.8 million. The two builds missed different tasks.

These are development runs. A single attempt can hide a flaky result. In
[11 runs of the same earlier build](https://github.com/AstralDrift/harness-lab/blob/main/scorecard/awl-reliability-w1.md),
awl passed 103 of 110 attempts, but only six tasks passed every time. We’re working on
[checking completed work](https://github.com/AstralDrift/awl/issues/204) and
[handling background commands](https://github.com/AstralDrift/awl/issues/206)
so more tasks pass consistently without adding unnecessary model calls.

## Checking what should stay the same

In v0.4.0, awl asks the model to test a boundary case and compare preserved output
directly with the original in the same command. For example, when optimizing a query,
check that the faster version returns the same rows even when values tie.

We compared this instruction with the original prompt on build `fbc08cb` using the
same local Muse Glimmer 1.5 setup described above. Each row counts attempts per build.

| Development tasks | Original solved | New solved | Original calls | New calls |
|---|---:|---:|---:|---:|
| HTML filtering and SQL optimization, twice each | 3/4 | 3/4 | 130 | 102 |
| [Four additional tasks](https://github.com/AstralDrift/harness-lab/blob/main/tasks/focus4.txt), once each | 3/4 | 4/4 | 111 | 93 |

The new prompt used fewer calls in both samples. The only difference in passes was
a gRPC server task. Both builds passed when we repeated it. These small samples
leave the effect on reliability uncertain.

# awl, pi and opencode on Terminal-Bench 2.0

One night, 2026-12-12 to 2026-12-13: the setup, every task, and what the traces showed.

## Setup

- **Tasks.** 20 of the 89 Terminal-Bench 2.0 tasks (`arena/tb.sh --subset`), each run twice.
  The subset was fixed in October, before any of the runs below.
- **Model.** Inkling 2 Mini (Thinking Machines), served by llama.cpp on one RTX 4090 with a
  131,072-token context and one request at a time.
- **The same model settings for every harness.** Each was told the context window is 131,072
  tokens and the reply cap is 65,536. Each sent medium reasoning, and each was set up to treat
  the model as a reasoning model. The proxy every request passed through set the sampling the
  model card recommends on every request: temperature 1.0, top-p 1.0, top-k 0, min-p 0.0. Its
  log records the reply cap and reasoning level each harness sent.
- **The same API.** All three used `/v1/chat/completions`. opencode was given an
  OpenAI-compatible provider for this. Its default route here went through llama.cpp's Responses
  API, which returned no reasoning text. opencode also caps a reply at 32,000 tokens unless
  `OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX` is set, so it was set to 65,536.
- **Pinned versions.** pi 1.10.0, opencode 1.19.6, awl at commit 5e09397. A second awl arm ran
  commit d3c995e, the facts-only system prompt that main used until v0.4.0 added the boundary-case
  instruction.
- **One task at a time,** each with its own time limit (900 s, except 750 s for
  overfull-hbox), and harnesses in turn: round 1 ran awl,
  awl-lean, pi, opencode; round 2 ran awl-lean, pi, opencode, awl.
- **Time** is the agent's run inside the task container. Installing the harness is not counted.

The harness wrappers are in `arena/harbor/awl_agent.py` and the run script is `arena/tb.sh`.

## Totals

| | Passed | Timed out | Total time | Model time | Outside the model | Requests | Prompt tokens | Output tokens |
|---|---|---|---|---|---|---|---|---|
| awl 5e09397 | 26/40 | 4 | 158 min | 138 min | 20 min | 1,023 | 24.0M | 833K |
| awl d3c995e (facts-only prompt) | 26/40 | 7 | 191 min | 173 min | 18 min | 968 | 25.9M | 1,009K |
| pi 1.10.0 | 27/40 | 4 | 178 min | 155 min | 24 min | 1,085 | 32.5M | 923K |
| opencode 1.19.6 | 29/40 | 4 | 172 min | 121 min | 51 min | 972 | 23.9M | 695K |

- Model time is the time the model spent answering requests. Outside the model is the rest:
  commands, the harness itself, and starting up.
- On the 8 tasks every harness solved in both rounds, total time was 33 min for awl d3c995e,
  39 min for pi, 45 min for awl 5e09397, and 55 min for opencode.
- No reply reached the reply cap, and no request failed.
- opencode ended with an error after finishing in 25 of its 40 trials: a broken pipe while
  writing its last output. The tests still ran in those trials and scored them normally.

## Every task

Passes out of 2, then the median time of the passing runs.

| Task | awl 5e09397 | awl d3c995e | pi | opencode |
|---|---|---|---|---|
| build-cython-ext | 2/2 · 233 s | 2/2 · 220 s | 2/2 · 219 s | 2/2 · 244 s |
| cobol-modernization | 2/2 · 330 s | 2/2 · 311 s | 2/2 · 535 s | 2/2 · 539 s |
| crack-7z-hash | 2/2 · 313 s | 2/2 · 107 s | 2/2 · 115 s | 2/2 · 217 s |
| db-wal-recovery | 0/2 | 0/2 | 0/2 | 1/2 · 322 s |
| extract-elf | 2/2 · 127 s | 2/2 · 125 s | 1/2 · 163 s | 1/2 · 286 s |
| fix-git | 1/2 · 21 s | 2/2 · 27 s | 2/2 · 17 s | 2/2 · 57 s |
| gcode-to-text | 0/2 | 0/2 | 0/2 | 0/2 |
| git-multibranch | 2/2 · 266 s | 2/2 · 151 s | 2/2 · 62 s | 2/2 · 332 s |
| largest-eigenval | 0/2 | 0/2 | 0/2 | 0/2 |
| log-summary-date-ranges | 2/2 · 16 s | 1/2 · 11 s | 2/2 · 33 s | 2/2 · 59 s |
| multi-source-data-merger | 2/2 · 35 s | 2/2 · 36 s | 2/2 · 40 s | 2/2 · 59 s |
| nginx-request-logging | 2/2 · 22 s | 1/2 · 21 s | 2/2 · 43 s | 2/2 · 62 s |
| openssl-selfsigned-cert | 2/2 · 24 s | 2/2 · 25 s | 2/2 · 26 s | 2/2 · 54 s |
| overfull-hbox | 1/2 · 208 s | 2/2 · 410 s | 1/2 · 695 s | 2/2 · 215 s |
| polyglot-c-py | 0/2 | 1/2 · 370 s | 1/2 · 277 s | 0/2 |
| prove-plus-comm | 2/2 · 34 s | 2/2 · 28 s | 2/2 · 35 s | 2/2 · 88 s |
| query-optimize | 0/2 | 0/2 | 0/2 | 0/2 |
| regex-log | 2/2 · 122 s | 2/2 · 112 s | 2/2 · 138 s | 2/2 · 107 s |
| sanitize-git-repo | 2/2 · 110 s | 1/2 · 85 s | 2/2 · 90 s | 1/2 · 112 s |
| sqlite-db-truncate | 0/2 | 0/2 | 0/2 | 2/2 · 516 s |

## What the traces showed

- **sqlite-db-truncate.** opencode's model read the SQLite file-format spec with opencode's
  web tool in both runs, then wrote a correct parser. In all four awl runs the model assumed it
  had no internet, though it did, never fetched the spec, and spent the 900 s working the format
  out from memory. awl
  now states the network state in its system prompt when there is no sandbox (#34). This run
  predates that change.
- **The failures on easy tasks** in both awl arms were model mistakes that any harness can
  make: a script bug, a log field in the wrong order, a git history rewrite, one word changed
  that the task did not allow. No tool error, cut reply or timeout was involved.
- **Timeouts** were mostly the model generating text. Every harness produced 65,000 to 90,000
  output tokens before the limit.
- **Prompt cache.** In these runs awl removed old tool output once a conversation passed 60% of the window (now off by
  default; `AWL_ELIDE=on` turns it on).
  Each removal makes the server reread the whole prompt, 20 to 30 s each time on this card.
  It is the main reason awl reread more uncached prompt tokens than pi: 1.1M against 0.9M
  (awl d3c995e 1.5M, opencode 1.5M).

## Limits

- One model, one GPU, one night. With 40 trials each, a difference of one to three passes is
  noise.
- awl's author ran it, with awl's own harness code in `arena/`. Every trace and request log was
  kept so the numbers can be checked.
- Timing depends on this card's speed, about 100 output tokens a second here.

## Rerunning it

With the model served by Omarchy Local AI, from the repository root, once per task:

    TB_REASONING=medium TB_CTX=131072 TB_N=1 \
      TB_SET=temperature=1.0,top_p=1.0,top_k=0,min_p=0.0 \
      arena/tb.sh awl $(arena/tb.sh --subset)

Replace `awl` with `pi` or `opencode` for the others. `TB_PI_VERSION` and `TB_OC_VERSION` pin
their versions. Defaults are 1.10.0 and 1.19.6. The night ran two rounds with
`arena/overnight.sh` (`ROUNDS=2`). See [benchmarks.md](benchmarks.md) for the rest.
