# awl on Terminal-Bench 2.1: two runs and how they were made

awl has been run on all 88 scored tasks twice, with a 30B model on one RTX 4090. Both are our own runs, made separately on our own machine. Neither
was submitted to the [Local LLM Leaderboard](https://huggingface.co/spaces/OpenEvals/local-llm-leaderboard) or checked by it.

| | December 24, 2026 | December 30 to 31, 2026 |
|---|---|---|
| awl | commit [868bbf3](https://github.com/AstralDrift/awl/commit/868bbf3695f0084d2c836c58523bae8a741a960a), before the v0.7.0 release | v0.12.0, the released program |
| **Strict:** a task without a verdict counts as not solved | **76 of 88 (86.4%)** | **64 of 88 (72.7%)** |
| **The leaderboard's method:** a task without a verdict is left out | 76 of 86 (88.4%) | 64 of 86 (74.4%) |

- **The two methods differ by two tasks,** qemu-startup and qemu-alpine-ssh, which had no verdict in either run. Compare only numbers counted the same way. Where awl's
  pages give one number, it is the strict one.
- **The difference has no known cause.** Each result is one run, and [several things changed](#what-differed-between-the-runs) between them besides awl.
  Nothing here shows which of them, or chance, made the difference.
- **No later version of awl is measured here.**

The December 24 run is described further, beside published results of other harnesses, in
[comparison.md](comparison.md#all-of-terminal-bench-21-beside-pis-published-result).

## What differed between the runs

| | December 24 | December 30 to 31 |
|---|---|---|
| awl | `868bbf3`, 13 commits before the v0.7.0 tag. It reports 0.7.0 but is not the released v0.7.0 | `48700d55`, tag `v0.12.0` |
| Build mode | `ReleaseSmall` | `ReleaseSafe`, which checks itself while it runs |
| Web filter | none | the leaderboard's list of blocked pages |
| Key-value cache of the model server | 4-bit (`q4_1`) | 16-bit (`f16`) |
| Context of the model server | 524,288 tokens; awl was told 262,144 | 262,144 tokens |
| At a task's time limit | awl was not stopped and went on while the grader ran. This happened on one task, which was not solved | awl and all it started is stopped before grading |
| First start to last end, UTC | 12-24 12:31 to 23:51 | 12-30 16:27 to 12-31 11:38 |
| SHA-256 of the program | `8227975652fdb9aceca84a64c34654830b4e080432a3a7a722704942c9866385` | `bb8166e9341df318944fba569514077afb2ce4ffaebd131a094d604bf805178f` |

The model file, the draft model file and its draft length, sampling, the longest reply and the time limits were the same. In both, awl worked on one task at a
time, its own sandbox was off and no request named a reasoning effort.

**Earlier runs on the same tasks.** Before December 24, awl had been run on 65 of the 88 tasks, mostly in their Terminal-Bench 2.0 versions, and not on the other 23. By the
v0.12.0 run it had been run on all of them.

## The v0.12.0 run in detail

### Result

| | Solved | Rate | 95% interval |
|---|---:|---:|---:|
| Strict | 64 of 88 | 72.7% | 63.2% to 82.2% |
| The leaderboard's method | 64 of 86 | 74.4% | 65.0% to 83.8% |

The intervals are t intervals over the tasks. They do not cover how much one run differs from the next, because there was one run.

| How the 88 attempts ended | Tasks |
|---|---:|
| Solved | 64 |
| Graded, not solved | 19 |
| Time limit reached, not solved | 3 |
| No verdict | 2 |

**The two tasks without a verdict.** The grader never ran its tests. The images are based on Debian 11, whose packages have moved, so the grader's setup could not
download `curl`. Each was run a second time and failed the same way, as did fresh containers in which awl had never run. Task and grader were left
unchanged.

### awl and the attempts

- **The program** is `awl-linux-x86_64` as published with [v0.12.0](https://github.com/AstralDrift/awl/releases/tag/v0.12.0), built with Zig 0.16.0 for a baseline x86_64 CPU. All 88 attempts
  recorded this version and the checksum above.
- **Attempts.** One scored attempt per task, 90 attempts in all: the two without a verdict were repeated. One task and one model server slot at a time.
  There was one planned stop between two tasks, under a minute, which cut off no attempt.
- **The rule for repeats, fixed before the run.** An attempt is repeated once, and the second counts, only if a fault spoiled it: the container or awl did not start, the
  model server gave no answer to the last request, the records were lost, or the grader gave no verdict. A task graded as not solved is not repeated, unless the
  grader's own downloads failed and no test ran.
- **Check before the run.** Three tasks were run once with the same program to check the setup. They are not part of the score.

### Model

| | Model | Draft model |
|---|---|---|
| File | `Muse-Glimmer-1.5-30B-UD-Q4_K_XL.gguf` | `dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf` |
| On Hugging Face | `unsloth/Muse-Glimmer-1.5-30B-GGUF` | `meta-models/Muse-Glimmer-1.5-30B-GGUF` |
| Revision | `3fd47b689ebdc2e160b537717cae869a85e1811a` | `916bf4e6737f6e99751310a7d4c569f21da516aa` |
| Bytes | 15,686,273,120 | 1,883,980,192 |
| SHA-256 | `638bff03d01a73b9a6efb869f8044e629f42664e947d1fc41956cdc192d584fa` | `f60ab6dee1087d830cea161e8b9aa0190fe4e1dd857a78caa892aa2664f461d2` |

- **Draft model:** `--spec-type draft-dflash2 --spec-draft-n-max 15 --spec-draft-sampling probabilistic`, all of it on the GPU (`-ngld 999`).
- **Reasoning effort: xhigh, by the model's default.** awl ran with `AWL_REASONING=off`, so none of its 4,708 requests named one, and the chat template in the model file then
  sets `xhigh`. Without that setting awl v0.12.0 asks this model for `xhigh` by name.

### Model server

| | |
|---|---|
| GPU | one NVIDIA GeForce RTX 4090, 24 GB, power limit 480 W, driver 620.85.02 |
| Engine | llama.cpp `b13496-e922afc6e`, built locally with pull request [35154](https://github.com/ggml-org/llama.cpp/pull/35154) |
| Context | 262,144 tokens, 1 slot |
| Key-value cache | `f16` for keys and values, in the full and the sliding-window layers; the engine's default for the draft model |
| Placement | all layers on the GPU (`-ngl 999 --fit off`), flash attention on |
| Sampling | temperature 1.0, top-p 0.95, top-k 64 set on the server; min-p 0.05 and repeat penalty 1.0 by the engine's default; none sent by awl |

One server process ran from before the first attempt until after the last.

### Limits, sandbox and network

- **Longest reply:** 32,768 tokens (`AWL_MAX_TOKENS=32768`).
- **Time:** 2.5 times each task's own limits, as on the leaderboard. awl was not told the limit.
- **Memory:** at least 8 GB for a task's container, more where the task asks for it.
- **Sandbox:** the task's container. awl's own was off (`AWL_SANDBOX=off`).
- **Web filter:** while awl worked, the container reached the web only over HTTP and HTTPS, through a proxy that refuses the benchmark's own pages. Its 264 rules come from the
  leaderboard runner's list ([harbor-hf-jobs](https://github.com/NielsRogge/harbor-hf-jobs) at `20ac2ffd2d1b90e51ede54630d1c822440e68c1b`). Besides the proxy it reached only the model. Installing awl and
  grading used the open network.
- **Localhost:** awl could reach servers it started in its container. The leaderboard's setup does not allow this.

### Benchmark and grader

- **Tasks:** [Terminal-Bench 2.1](https://github.com/harbor-framework/terminal-bench-2-1) at `d49e28f1e4ddd13d289e85a5f312a66750951932`: the 88 tasks that the leaderboard scores, of 89. Every task file has the same
  checksum as the leaderboard's copy.
- **Grader:** each task's own tests, unchanged, run by Harbor 0.24.0.
- **Runner:** [harness-lab](https://github.com/AstralDrift/harness-lab) at `1642fa57d253dcae4dedddcd623d6c655fe822fc`.

### What could not be verified

- The checksum of the model server's program file was not recorded. It came from a locally built container image, which is not published.
- Which revision of pull request 35154 was built in.
