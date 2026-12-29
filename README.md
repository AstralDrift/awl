# awl

[![CI](https://github.com/AstralDrift/awl/actions/workflows/ci.yml/badge.svg)](https://github.com/AstralDrift/awl/actions/workflows/ci.yml)

**A small, sharp coding agent for the Linux terminal.**

Describe a task. A language model reads your files, edits them and runs commands until it is done. You can
watch, steer or stop it at any time.

*An awl is the small pointed tool that leather harnesses are stitched with. This one is a harness for a language
model. Say it "owl".*

- **Use the model you want.** awl works with any OpenAI-compatible server: a model on your own GPU, or a hosted API.
- **Fewer questions.** Commands run in a sandbox, so awl doesn't ask before each one. It asks when a command
  needs the network.
- **Little to install.** One program of under 4 MB, plus bubblewrap for the sandbox. No telemetry.

## 86.4% on Terminal-Bench 2.1, with a 30B model on one graphics card

On this test, awl solves more tasks with Muse Glimmer 1.5 than any entry for that model on the
[Local LLM Leaderboard](https://huggingface.co/spaces/OpenEvals/local-llm-leaderboard), and is level with the best score
there. The leaderboard runs its models with Pi. Some of its entries:

| Model | Harness | Tasks solved | Runs |
|---|---|---:|---:|
| DeepSeek-V4.1-Flash, 8-bit, through an API | Pi | 86.7% | 3 |
| **Muse Glimmer 1.5 30B, 4-bit, on one RTX 4090** | **awl** | **86.4%** | 1 |
| NemoChonk-Nano-95B, 3-bit | Pi | 86.4% | 1 |
| Muse Glimmer 1.5 30B, 8-bit | Pi | 81.4% | 3 |
| GLM-5.4, 8-bit, through an API | Pi | 78.8% | 3 |
| Muse Glimmer 1.5 30B, the same 4-bit file | Pi | 74.6% | 3 |

All 88 tasks, reasoning effort xhigh for Glimmer, the leaderboard as of 2026-12-27.
[How it was measured, and more results](docs/comparison.md).

## Install

awl runs on Linux (x86_64; the aarch64 build is experimental), not on WSL or macOS. Download the latest release, check it,
put it in `~/.local/bin` and let it look at your machine:

    base=https://github.com/AstralDrift/awl/releases/latest/download
    file=awl-linux-$(uname -m)
    curl -fsSLO "$base/$file" &&
    curl -fsSL "$base/SHA256SUMS" | sha256sum -c --ignore-missing &&
    install -D "$file" ~/.local/bin/awl && rm "$file"
    ~/.local/bin/awl setup

`awl setup` says what is ready and gives the command for what is not. It installs nothing and never runs sudo. What it
most often finds missing is [bubblewrap](https://github.com/containers/bubblewrap), which makes the sandbox; Ubuntu 24.04
needs [one more step](docs/ubuntu.md) for it, once. Ubuntu 26.04 is experimental.

Releases are signed too: [verify a download](docs/releasing.md#verifying-a-download).

To build awl yourself, with [mise](https://mise.jdx.dev):

    git clone https://github.com/AstralDrift/awl && cd awl
    mise install && mise exec -- zig build
    install -D zig-out/bin/awl ~/.local/bin/awl

## First session

**1. Tell awl where your model is.** `awl setup` asks for the server's address, its key and the model, and keeps them in
`~/.config/awl/settings`. Skip this if Omarchy Local AI is running: awl finds it by itself. Every
[setting](docs/settings.md) can go in that file or in the environment, which wins.

**2. Start awl in your project:**

    cd my-project
    awl

**3. Type what you want** and press Enter:

    › the tests in tests/test_api.py fail, find out why and fix it

| To | Do this |
|---|---|
| correct the model while it works | type and press Enter; it reads your message before its next step |
| stop it | press Esc |
| see every uncommitted change | `/diff` |
| put back the files the last turn changed | `/undo` |
| continue the conversation later | `awl -c` |
| see all keys and commands | `/help` |

In a script or CI, `awl -p "fix the failing test"` runs one task and exits. For containers, see
[running awl in a benchmark or CI container](docs/safety.md#running-awl-in-a-benchmark-or-ci-container).

## What the model may do

| Without asking | After asking you | Never, from a command |
|---|---|---|
| run commands that write in the project, `/tmp` and build caches | use the network, one command at a time | see the rest of your home folder: keys, documents, other projects |
| use git and your toolchains | edit `AGENTS.md` and other guarded files | write to other folders |
| start a dev server and use it in later commands | | change `.git/hooks` or `.git/config` |

- **To open another folder,** start awl with `AWL_SANDBOX_HOME=path` to let commands read it, or
  `AWL_SANDBOX_WRITE=path` to let them write there too.
- **To be asked more, or less,** press Shift-Tab. It changes the mode: one asks before each edit and command, and
  Plan mode only reads. `/plan TASK` starts there: the model shows you a plan and waits for your yes. `/network on` stops the network questions for this session.
- **Keys and tokens** that awl recognizes in a command's output become `[REDACTED]` before the model sees them.
- **If the sandbox cannot start,** awl refuses the model's commands and says why.

The sandbox has limits:

- Commands run on the same Linux kernel as everything else, so a kernel flaw could let one out.
- Commands can read files outside your home folder, and `~/.cache`. If you start awl in your home folder, they can
  read that as well.
- After the model has changed a repository, a git command you run there yourself can start programs that the
  repository's own configuration names.
- What the model reads is sent to the server you chose.

[docs/safety.md](docs/safety.md) has every rule, its limits and how it is tested.

## How it compares

**The program itself, awl v0.11.1 and Pi 1.12.0 on one machine, without a model:**

| | awl | Pi |
|---|---:|---:|
| Size, with what it needs | **2.0 MB** | 125 MB |
| Start to the first request | **6 ms** | 275 ms |
| Between model calls, after a short command | **3.4 ms** | 5.6 ms |
| Between model calls, after reading a file | **0.6 ms** | 4.5 ms |
| Memory, waiting for you | **1.8 MB** | 89 MB |
| Memory, peak in a run of 100 calls | **13 MB** | 120 MB |
| CPU time of that run | **0.8 s** | 3.9 s |

awl ran with its sandbox on; Pi has none. Each Pi number is the better one of its two builds. Pi's first request is
shorter: 1,143 tokens, awl's 1,439. awl's peak leaves out one sandbox process of about 0.7 MB. 1 MB is 1,048,576 bytes.

The next release checks itself while it runs, which makes it larger ([why](docs/releasing.md#runtime-checks)). A build of it, measured in the
same run: 3.7 MB, 7 ms to the first request, 2.6 MB while it waits for you, 14 MB at its peak, the rest about the same.

[docs/comparison.md](docs/comparison.md) has how each number was measured, and older, smaller tests beside Oppi, goose
and OpenCode.

**On all 113 tasks of DeepSWE v1.0**, with the same 4-bit Muse Glimmer 1.5, awl v0.8.0 solved 63.7% in one run; Pi's three published
runs average 67.8%. One run is too few to say which is better. [Details](docs/comparison.md#all-of-deepswe-beside-pis-published-result).

## More

- **Use it:** [every key and command](docs/using.md), [settings and MCP servers](docs/settings.md),
  [what a session records](docs/log.md)
- **More than one model:** [ask a stronger one](docs/advisor.md), [hand tasks to Antigravity](docs/agy.md),
  [see your quota](docs/quota.md)
- **Build on it:** [use awl in an editor](docs/acp.md), [run awl from a program](docs/embedding.md), [develop awl](docs/development.md),
  [benchmark a change](docs/benchmarks.md), [cut a release](docs/releasing.md)
- **Follow it:** [changelog](CHANGELOG.md)
- **Report a security problem:** [in private](SECURITY.md)

## License

Copyright (c) 2026 AstralDrift. awl is under the [Open Together License 1.0](LICENSE): free for everyone, built for
open models. In short, and the license itself is what counts:

- **Everyone** may use, change, share and sell awl for free, for any purpose, at work too: people, companies, schools.
  You do not have to credit anyone in your product; pass the license on with awl.
- **AI labs whose models are all open** are welcome like everyone else. Open means that anyone can download the
  weights for free, run them and change them.
- **A model trained with awl**, by anyone, has to be open from the day it is offered to others, and its weights carry
  that duty with them, even if the lab is sold, turns for-profit or closes its other models. Using awl's work or its
  scores to teach a model is training. Writing code with awl or measuring a model with it is not.
- **AI labs that keep any model closed** need written permission to use awl, train on it or on what it writes, or
  build it into a product. That ends when they open their models. People who work there may use awl for themselves.
  Hugging Face has that permission, in the license itself. Without it, nobody may use awl on a closed lab's behalf or
  supply it with awl.
- **You can use awl with any lab's models.** That gives the lab no rights to awl, and your own code stays yours.

It is not an open source license as the Open Source Initiative defines one, because it treats closed labs
differently: awl is source-available. An AI lab that wants permission can [open an issue](https://github.com/AstralDrift/awl/issues).
