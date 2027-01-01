# awl beside other harnesses

- [All of Terminal-Bench 2.1](#all-of-terminal-bench-21-beside-pis-published-result): awl at commit 868bbf3 solved 76 of 88 tasks (86.4%),
  Pi 74.6% as the average of its three published runs. In a [later run](terminal-bench.md) awl v0.12.0 solved 64 of 88 (72.7%).
- [Beside every model on the leaderboard](#terminal-bench-21-beside-every-model-on-the-leaderboard): the board as it stood on 2026-12-27.
  It has changed since.
- [All of DeepSWE](#all-of-deepswe-beside-pis-published-result): awl v0.8.0 solved 72 of 113 tasks (63.7%), Pi 67.8% as the average
  of its three published runs.
- Two smaller and older tests: awl solved no more tasks than the best of the others in either. In the
  [first](#muse-glimmer-15-on-one-rtx-4090) Oppi and goose solved 10 of 10, awl and Pi 8. In the
  [second](#awl-pi-and-opencode-on-terminal-bench-20) OpenCode solved 29 of 40, Pi 27 and awl 26.
- [Size, start, memory and CPU time beside Pi](#awl-beside-pi-size-start-memory-and-cpu-time), measured without a model.

The Terminal-Bench numbers here, except those of awl v0.12.0, are from before awl's [report script](https://github.com/AstralDrift/awl/blob/e405d31c2a71f22c435c35c8620d01e827c4ee41/arena/tb_report.py) counted unfinished trials, and have not been recomputed
from the raw jobs.

## All of Terminal-Bench 2.1 beside Pi's published result

2026-12-24, awl at commit [868bbf3](https://github.com/AstralDrift/awl/commit/868bbf3) (shortly before v0.7.0), on one
RTX 4090.

| | awl | Pi 1.10.0, published |
|---|---:|---:|
| Solved | 76 of 88 (86.4%), one run | 74.6%: 65 of 87 (74.7%), 66 of 88 (75.0%), 65 of 88 (73.9%) |
| Solved, of the 23 tasks with no earlier awl run | 18 (78.3%) | not compared |

**This is not awl's latest result.** On 2026-12-30 and 31 the released v0.12.0 solved 64 of 88 (72.7%), or 64 of 86 (74.4%) counted the board's way, which is no lead
over Pi's result. Other things differed between awl's two runs too, so the change cannot be put down to any one of them:
[both runs, and how they were made](terminal-bench.md). The rest of this section is about the run of 2026-12-24.

- **Pi's result** is the one on the [Local LLM Leaderboard](https://huggingface.co/spaces/OpenEvals/local-llm-leaderboard),
  as it stood on 2026-12-26 ([index.json](https://huggingface.co/spaces/OpenEvals/local-llm-leaderboard/blob/5ba5f2ff49fd97343f4ad7b36425d7ae4fde623b/index.json),
  row `muse15-q4`). The board averages each task over its runs first, which gives 74.6%, with a 95%
  interval from 66.7% to 82.6%. We did not run Pi on all tasks ourselves.
- **Tasks without a score.** Since 2026-12-24 the board leaves out a task that a fault left without a score, one in Pi's first
  run. awl had two, qemu-startup and qemu-alpine-ssh. We count them as not solved. Counted the board's way, awl has 76 of 86
  (88.4%).
- **What is the same,** as that board's page and [its runner](https://github.com/NielsRogge/harbor-hf-jobs) (read on
  2026-12-25) describe it: Muse Glimmer 1.5 30B as UD-Q4_K_XL, 262,144 tokens of context as the harness knew it, replies of up to 32,768 tokens,
  and 2.5 times each task's time limits. No request named a reasoning effort or sampling, and the server's own defaults
  were temperature 1.0 and top-p 0.95 [on the board](https://github.com/NielsRogge/harbor-hf-jobs/blob/20ac2ff/harbor_hf/models.yaml#L201) and here.
  The task's container was the sandbox, so awl's own was off.
- **What differs:**
  - **Machine.** The board's runner names an H200 for this model; awl's model ran on an RTX 4090. awl's server also
    used top-k 64 and a 4-bit key-value cache; the board's settings name neither. It had room for 524,288 tokens, of which awl was told 262,144.
  - **Tasks at once.** Pi worked on 4 tasks at once, awl on one.
  - **Draft model.** A small draft model (DFlash) sped up awl's server. The board's runner names none for this model.
  - **Repeated tasks.** In each run one attempt per task counts, but not every task was run only once. The board's checker
    had been at fault on 13 tasks. [The board ran those again](https://github.com/NielsRogge/harbor-hf-jobs/blob/20ac2ff/PLAN.md?plain=1#L487)
    for every model, and also tasks that a fault had left without a score. For awl, a task
    whose checker did not run was run once more. That was only qemu-startup and qemu-alpine-ssh.
  - **Empty and broken replies.** The board's runner nudges Pi up to three times when a run ends on an empty reply, and by
    now up to five times when the server cannot read a reply. awl had no such help.
  - **After the time limit.** The board's runner stops Pi when its time is up. awl was not stopped and went on while the
    checker ran. That happened on one task, make-doom-for-mips, which awl did not solve.
  - **Network.** The board [blocks the benchmark's own sources](https://github.com/NielsRogge/harbor-hf-jobs/blob/20ac2ff/harbor_hf/benchmarks/terminal_bench_2_1.py#L30).
    awl's network was not filtered. We searched awl's records of all 88 tasks afterwards: none of the 325 web addresses in its
    commands is the benchmark's repository, its site or a task page. One web search listed a task's page among its results,
    and awl did not open it.
- **How sure it is.** The lead could still be luck. Against Pi's best run (66 of 88) it is 11.4 points, with a 95% interval
  from about 0 to 23. If both were equally good, a gap this large in either direction would come up by chance about 8 times in
  100 (Fisher's exact test, two-sided, p = 0.085). All three of Pi's runs together make
  luck less likely (p = 0.026), but that test takes three runs of one task as three separate tasks, so it says too much.
- **Development tasks.** awl had been run before on 65 of the 88 tasks and solved 58 of those. That counts version 2.0 of the
  same tasks and runs that were stopped; some tasks had been run dozens of times. awl's `fetch` tool came out of one of them,
  sqlite-db-truncate.
- **Not solved (12).** configure-git-webserver, db-wal-recovery, filter-js-from-html, gcode-to-text, large-scale-text-editing,
  make-doom-for-mips (out of time), raman-fitting, sanitize-git-repo, torch-pipeline-parallelism, train-fasttext, and
  qemu-startup and qemu-alpine-ssh. The checker of the last two could not run, twice each, because a package it downloads
  is gone. They count as not solved.

## Terminal-Bench 2.1 beside every model on the leaderboard

The best entry of each model that scores above 70% on the [Local LLM Leaderboard](https://huggingface.co/spaces/OpenEvals/local-llm-leaderboard), as it
stood on 2026-12-27 ([index.json](https://huggingface.co/spaces/OpenEvals/local-llm-leaderboard/blob/c4dcd788832a580a214bebef3902e951cc1c67ff/index.json)),
Pi's entry with the file awl used, and both of [awl's own runs](terminal-bench.md), which the leaderboard did not check. The leaderboard ran all of its models with Pi 1.10.0. With more than one run, the score is the average.

| Model | Harness | Solved | Runs, each |
|---|---|---:|---|
| DeepSeek-V4.1-Flash FP8, through an API | Pi | 86.7% | 89.8, 84.1, 86.4 |
| Muse Glimmer 1.5 30B, UD-Q4_K_XL | awl 868bbf3, 2026-12-24 | 86.4% | 86.4 |
| NemoChonk-Nano-95B-A7B, GSQ-RCO IQ3_S | Pi | 86.4% | 86.4 |
| Muse Glimmer 1.5 30B, Q8_0 | Pi | 81.4% | 80.7, 81.4, 82.8 |
| GLM-5.4 MXFP8, through an API | Pi | 78.8% | 78.4, 78.4, 79.5 |
| Qwen3.8-Flash-Next, UD-Q4_K_XL | Pi | 76.1% | 76.1, 73.9, 78.4 |
| Muse Glimmer 1.5 30B, UD-Q4_K_XL, the file awl used | Pi | 74.6% | 74.7, 75.0, 73.9 |
| Qwen4 ThinkingCap NVFP4, xhigh | Pi | 73.9% | 73.9 |
| Hy4.1-flash INT4 | Pi | 73.6% | 73.6 |
| Muse Glimmer 1.5 30B, UD-Q4_K_XL | awl v0.12.0, 2026-12-30 | 72.7% | 72.7 |

The models differ in size and in the machine they ran on. awl's scores are strict: its two tasks without a verdict count as
not solved, where the board leaves such a task out. What differs between awl's first run and Pi's is listed in the section above.

## All of DeepSWE beside Pi's published result

2026-12-25 and 26, awl v0.8.0, one run of all 113 tasks of DeepSWE v1.0 on one RTX 4090, with the same model file, context, reply length and time limits
as in the Terminal-Bench run. No request named a reasoning effort in either, so Glimmer worked at its default, xhigh.

| | awl v0.8.0 | Pi 1.10.0, published |
|---|---:|---:|
| Solved | 72 of 113 (63.7%), one run | 67.8%: 67.0%, 69.0%, 67.6% |

- **How sure it is.** The 95% interval of awl's run is 54.5% to 72.0%, so this does not show which of the two is better.
- **What differs.** awl could reach servers that it started on localhost; the leaderboard blocks that for Pi. It may touch 19 of the
  113 tasks. The differences in machine and model server are those of the Terminal-Bench run.
- **Pi's result** is row `muse15-q4` of the same [index.json](https://huggingface.co/spaces/OpenEvals/local-llm-leaderboard/blob/c4dcd788832a580a214bebef3902e951cc1c67ff/index.json).

## The check before v0.8.0

2026-12-25, awl v0.8.0, Muse Glimmer 1.5 (UD-Q4_K_XL, reasoning effort xhigh) on one RTX 4090, one run for each of 22 tasks.
It looks for crashes and hangs; it is too small to be a score. There were none: awl ended every run itself.

- **The tasks.** 10 of SWE-bench Multilingual and 4 of Terminal-Bench 4.1, drawn at random by a rule fixed beforehand, and
  the first 8 of a full DeepSWE v1.0 run. Two of the Terminal-Bench tasks drawn were replaced before awl ran, because our
  setup could not grade them. awl had been run before on one of the 22, from DeepSWE.
- **Not solved (5).** jekyll-9141, react-lead-form, gsea-proteomics, kgateway-consistent-hash-policy and
  koota-query-predicates. Each time awl said it was done.
- **Length limit.** Three replies repeated the same numbers until they reached 32,768 tokens, and awl asked again
  ([#341](https://github.com/AstralDrift/awl/issues/341)). Both tasks were solved.
- **Sandbox.** The task's container was the sandbox; awl's own was off.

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

- **Tasks.** 20 of the 89 Terminal-Bench 2.0 tasks ([the subset](https://github.com/AstralDrift/awl/blob/e405d31c2a71f22c435c35c8620d01e827c4ee41/arena/tb.sh)), each run twice.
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
  commit d3c995e, with the facts-only system prompt main had then. A line asking for short reasoning
  (2026-12-15) and the boundary-case instruction (v0.4.0) came later.
- **One task at a time,** each with its own time limit (900 s, except 750 s for
  overfull-hbox), and harnesses in turn: round 1 ran awl,
  awl-lean, pi, opencode; round 2 ran awl-lean, pi, opencode, awl.
- **Time** is the agent's run inside the task container. Installing the harness is not counted.

The harness wrappers are in `arena/harbor/awl_agent.py` and the run script was [tb.sh](https://github.com/AstralDrift/awl/blob/e405d31c2a71f22c435c35c8620d01e827c4ee41/arena/tb.sh).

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
- awl's author ran it, with awl's own harness code. Every trace and request log was
  kept so the numbers can be checked.
- Timing depends on this card's speed, about 100 output tokens a second here.

## Rerunning it

With the model served by Omarchy Local AI, in a checkout of awl `e405d31c`, the last commit with the scripts, once per task:

    TB_REASONING=medium TB_CTX=131072 TB_N=1 \
      TB_SET=temperature=1.0,top_p=1.0,top_k=0,min_p=0.0 \
      arena/tb.sh awl $(arena/tb.sh --subset)

Replace `awl` with `pi` or `opencode` for the others. `TB_PI_VERSION` and `TB_OC_VERSION` pin
their versions. Defaults are 1.10.0 and 1.19.6. The night ran two rounds with
[overnight.sh](https://github.com/AstralDrift/awl/blob/e405d31c2a71f22c435c35c8620d01e827c4ee41/arena/overnight.sh) (`ROUNDS=2`).

# awl beside Pi: size, start, memory and CPU time

Measured on 2026-12-29 with a scripted server in place of a model, so it says nothing about how well
either one solves tasks. Only numbers from one run compare: the run of 2026-12-25 (awl v0.7.0) was on another machine,
where Pi was slower too.
`arena/beside.py` repeats all of it, and `arena/beside.json` has every sample.

| | awl | awl, sandbox off | awl main | Pi 1.12.0 npm | Pi 1.12.0 release |
|---|---:|---:|---:|---:|---:|
| Program, bytes | 1,989,176 | 1,989,176 | 3,790,256 | 125,180,652 | 131,436,489 |
| Files in it | 1 | 1 | 1 | 16298 | 209 |
| Also needed, bytes | bwrap 72,160 | nothing | bwrap 72,160 | node 123,571,152 | nothing |
| Start to first request, warm, ms | 6.11 (5.63 to 9.61) | 1.33 (1.03 to 3.04) | 7.10 (6.02 to 8.61) | 275 (238 to 337) | 440 (381 to 604) |
| Start to first request, cold, ms | 14.1 (11.7 to 20.5) | 5.64 (4.50 to 10.8) | 17.1 (11.8 to 21.6) | 401 (340 to 502) | 517 (453 to 675) |
| Start to a typed letter, warm, ms | 4.17 (3.48 to 6.55) | 3.99 (3.46 to 5.59) | 4.88 (4.30 to 7.48) | 264 (239 to 332) | 466 (388 to 577) |
| Start to a typed letter, cold, ms | 10.7 (7.47 to 13.6) | 9.84 (7.14 to 14.4) | 12.5 (8.76 to 16.1) | 405 (331 to 478) | 554 (462 to 641) |
| Between calls, `true`, calls 1 to 40, median / p95 ms | 3.45 / 4.91 | 2.39 / 3.10 | 3.42 / 6.50 | 6.80 / 9.83 | 5.64 / 12.7 |
| Between calls, `true`, calls 101 to 140, median / p95 ms | 3.52 / 4.37 | 2.50 / 3.34 | 3.57 / 4.55 | 9.18 / 11.5 | 7.04 / 9.27 |
| Between calls, small read, calls 1 to 40, median / p95 ms | 0.64 / 0.91 | 0.53 / 0.74 | 0.68 / 0.98 | 4.48 / 6.52 | 4.70 / 7.99 |
| Between calls, small read, calls 101 to 140, median / p95 ms | 0.71 / 1.00 | 0.63 / 0.82 | 0.78 / 1.08 | 5.63 / 8.03 | 6.18 / 8.31 |
| Idle at the prompt, PSS, MB | 1.78 (1.73 to 1.79) | 1.71 (1.71 to 1.72) | 2.59 (2.44 to 2.59) | 104 (103 to 105) | 89.3 (88.4 to 90.0) |
| Peak in the 100-call run, PSS, MB | 12.5 (12.4 to 12.7) | 11.7 (11.5 to 11.8) | 13.6 (13.5 to 13.6) | 206 (204 to 208) | 120 (118 to 122) |
| Idle at the prompt, RSS, MB | 1.79 (1.74 to 1.79) | 1.72 (1.71 to 1.73) | 2.59 (2.45 to 2.60) | 106 (105 to 107) | 91.2 (90.3 to 91.9) |
| Peak in the 100-call run, RSS, MB | 26.8 (26.5 to 26.8) | 20.4 (20.2 to 20.4) | 27.8 (27.7 to 27.9) | 217 (215 to 219) | 131 (129 to 133) |
| CPU time of the 100-call run, s | 0.82 (0.77 to 0.93) | 0.76 (0.76 to 0.84) | 0.86 (0.77 to 0.91) | 3.89 (3.40 to 4.12) | 3.93 (3.55 to 4.38) |
| Wall time of the 100-call run, s | 18.2 (18.2 to 18.4) | 18.2 (18.1 to 18.3) | 18.3 (18.2 to 18.4) | 19.1 (18.9 to 19.3) | 19.2 (19.0 to 19.7) |
| First request without the user's words, bytes | 6,503 | 6,340 | 6,503 | 5,559 | 5,433 |
| The same, tokens | 1,439 | 1,403 | 1,439 | 1,176 | 1,143 |
| Last request of the 100-call run, bytes | 255,461 | 255,298 | 255,461 | 247,513 | 247,387 |

Single numbers are medians, with the lowest and the highest in brackets. 1 MB is 1,048,576 bytes, here and in the README.

**Where Pi is better or equal.** Pi's first request is shorter: 263 tokens (18%) fewer for the npm install
than awl with its sandbox, 260 fewer for the release build than awl without. With awl v0.7.0 the two were about equal.
Pi's last request in the long run is 3.1% smaller. The long run takes nearly the same time with both (18.1 to 19.7 s), because the server's pace
decides most of it. A model that takes seconds per reply makes the milliseconds between calls matter less still.

## What was run

- **Machine.** A virtual machine (Firecracker) with 4 cores of an Intel Xeon at 2.30 GHz and 16 GB, Linux 6.18.44,
  Ubuntu 24.04.5, Node 22.24.0, bubblewrap 0.9.0. Nothing else ran beside the test. An ordinary user, at most 1,024
  processes and 6 GB of data per process.
- **Versions.** awl v0.11.1, the release file with its checksum checked. "awl main" is commit
  [2dce0eb](https://github.com/AstralDrift/awl/commit/2dce0eb4), built with `scripts/release.sh`: what comes after v0.11.1, with the
  [runtime checks](releasing.md#runtime-checks) that make it larger. Pi 1.12.0 (the newest on that day), from npm and as its
  self-contained release build, that one's checksum checked too.
- **Settings.** Each program had its own home, empty at first but for the server's address, and otherwise its defaults.
  awl: `AWL_URL`, and for one column `AWL_SANDBOX=off`. Pi has no sandbox, so that column is the closest match. Pi:
  `PI_OFFLINE=1` (no version check, no model catalog download), a `models.json` with the server, and that model as the
  default in `settings.json`, and `NODE_COMPILE_CACHE`, a cache folder of its own.
  The model was described to both alike: it reasons, its window is 400,000 tokens and a
  reply has at most 65,536. No conversation was shortened. awl has no such check to turn off.
- **Replies.** The same text and the same tool calls for both, 25 ms after each request, about one token per event and 1 ms
  apart. Only the names of the edit tool's arguments differ. The files at the end were the same for every program.
- **Size.** All files as installed, documentation included. For awl the bubblewrap program is counted, for Pi from npm the
  `node` program; not npm itself, nor the system's shared libraries that these use. Pi's release
  build is a 56 MB download (59,087,655 bytes).
- **Start.** 20 runs each. To the arrival of the first model request in one-shot mode (`-p`), and in the terminal UI to
  the moment a typed letter shows, with a letter typed every 5 ms. Warm: started just before. Cold: the file cache emptied first.
- **Between calls.** From just before the server sends the last bytes of a reply to the arrival of the whole next request. 200 samples
  per cell, from 10 sessions of 140 calls; calls 41 to 100 are ordinary work, so the late ones carry a long conversation.
- **Memory.** The whole process tree, commands included, 5 runs. Idle: 5 seconds after the prompt was ready. Peak: looked at every 6 to
  8 ms, so a shorter peak can be missed. awl's peak leaves out one process of the sandbox that an ordinary user cannot
  read; in a check of v0.7.0 as root it held 0.7 MB. Most of awl's peak is the commands, above all one that starts Python: in a check run
  awl's own process reached 3.3 MB (RSS), and 4.4 MB as built from main.
- **CPU time.** The program and all commands, 5 runs without the memory check. The commands alone, run by a script, took 0.26 to
  0.27 s.
- **The 100-call run.** 40 reads, 40 commands, 15 edits and 5 new files in a project of 60 source files, one-shot mode. The
  conversation grows to about 250 KB.
- **First request.** The request body without the user's words, in an empty folder. Tokens: system text and tool
  list counted with o200k_base (`gpt-tokenizer` 4.1.2 from npm). A model's own template and tokenizer give other counts.
- **Order.** Changed every round, and backwards every second round.

## What was corrected so that Pi is not at a disadvantage

- Pi from npm keeps compiled code in Node's cache ([build-coding-agent-bundle.mjs:251](https://github.com/earendil-works/pi/blob/v1.10.0/scripts/build-coding-agent-bundle.mjs#L251)).
  Node skips that cache without a word when its folder belongs to another user. A version of this page before 2026-12-25 had probably
  measured Pi like that: 441 ms to the first request. Now each Pi has a cache folder of its own, and the script stops if Node
  has not filled it. It was filled before any run that counts and stayed on disk for the cold ones. Killing a program loses
  what it would have added, so every run ended with a normal quit. The release build does not use this cache.
- At its start Pi asks the terminal for its colors and waits up to 100 ms for an answer
  ([interactive-mode.ts:1169](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/modes/interactive/interactive-mode.ts#L1169)). The test terminal answers at once.
- Pi downloads `fd` and `rg` when they are missing ([interactive-mode.ts:1252](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/modes/interactive/interactive-mode.ts#L1252)). Both were installed.
- The server keeps connections open, which both use, and takes no time of its own between requests.
- The pause before each reply could hide or add work. In a short check on 2026-12-25 with awl v0.7.0 and Pi 1.10.0, a 250 ms pause changed the
  time between calls by less than 0.6 ms. With no pause Pi was up to 0.4 ms faster than with the usual 25 ms, and awl up to 0.2 ms.
- For the same two the CPU time was compared with what the whole system counted, less what it uses at rest: within 6%.

## Limits

- One virtual machine and one day. Machines of this kind differ: two runs on 2026-12-25 were 14 to 23% apart in the time between
  calls and 13 to 18% in CPU time, for awl and Pi's release build alike. The disk is fast,
  so a cold start from a slow disk will differ more.
- The long run and the time between calls are from one-shot mode. The terminal UI also draws, which was not measured.
- Real models send slower and other text. Node and Bun size their memory by the machine, so Pi's peak can differ elsewhere.
- awl's author ran it, with a script from awl's own repository.

## From the source

What the code says at awl v0.7.0 and Pi 1.10.0.

| | awl | Pi |
|---|---|---|
| License | Open Together License 1.0 ([LICENSE:1](https://github.com/AstralDrift/awl/blob/v0.7.0/LICENSE#L1)) | MIT ([package.json:89](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/package.json#L89)) |
| Language and runtime | Zig 0.16, no libc and no runtime ([build.zig:28](https://github.com/AstralDrift/awl/blob/v0.7.0/build.zig#L28)) | TypeScript on Node 22.19 or newer ([package.json:96](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/package.json#L96)); the release build is compiled with Bun ([build-binaries.sh:137](https://github.com/earendil-works/pi/blob/v1.10.0/scripts/build-binaries.sh#L137)) |
| Sandbox for commands | bubblewrap, on by default ([sandbox.zig:1907](https://github.com/AstralDrift/awl/blob/v0.7.0/src/sandbox.zig#L1907)) | none; commands run as the user ([bash.ts:133](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/core/tools/bash.ts#L133)) |
| Asks before commands | not by default for what the sandbox allows; asks for the network and guarded files ([tools.zig:48](https://github.com/AstralDrift/awl/blob/v0.7.0/src/tools.zig#L48)); other modes ask more | no, unless an extension does ([agent-session.ts:751](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/core/agent-session.ts#L751)) |
| Undo of file changes | `/undo` in the terminal UI ([tui.zig:2544](https://github.com/AstralDrift/awl/blob/v0.7.0/src/tui.zig#L2544)) | no such command in its list ([slash-commands.ts:19](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/core/slash-commands.ts#L19)) |
| Background jobs | the command tool can start one ([tools.zig:698](https://github.com/AstralDrift/awl/blob/v0.7.0/src/tools.zig#L698)) | the command tool takes a command and a timeout, and waits ([bash.ts:40](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/core/tools/bash.ts#L40)) |
| Telemetry | none found in the code | analytics off by default ([settings-defaults.ts:31](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/core/settings-defaults.ts#L31)); a version check at start, off with `PI_OFFLINE` ([version-check.ts:55](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/utils/version-check.ts#L55)) |
| Tools offered by default | read, write, edit, bash, fetch, todo, agent ([tools.zig:414](https://github.com/AstralDrift/awl/blob/v0.7.0/src/tools.zig#L414)) | read, bash, edit, write ([settings-manager.ts:87](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/core/settings-manager.ts#L87)); grep, find, ls and others can be turned on ([index.ts:96](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/core/tools/index.ts#L96)) |
