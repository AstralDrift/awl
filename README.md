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
- **Little to install.** One program of about 1.4 MB, plus bubblewrap for the sandbox. No telemetry.

## Install

awl runs on Linux (x86_64 or aarch64) and needs [bubblewrap](https://github.com/containers/bubblewrap):

- **Omarchy and Arch:** `sudo pacman -S --needed bubblewrap`
- **Ubuntu 24.04:** follow [the one-time set-up](docs/ubuntu.md).
- **Other distributions:** most have a package named `bubblewrap`.

awl is not maintained for WSL or macOS.

Then download the latest release, check it and put it in `~/.local/bin`:

    base=https://github.com/AstralDrift/awl/releases/latest/download
    file=awl-linux-$(uname -m)
    curl -fsSLO "$base/$file" &&
    curl -fsSL "$base/SHA256SUMS" | sha256sum -c --ignore-missing &&
    install -D "$file" ~/.local/bin/awl && rm "$file"

If your shell cannot find `awl` afterwards, add `~/.local/bin` to your PATH. Releases are signed too:
[verify a download](docs/releasing.md#verifying-a-download).

To build awl yourself, with [mise](https://mise.jdx.dev):

    git clone https://github.com/AstralDrift/awl && cd awl
    mise install && mise exec -- zig build
    install -D zig-out/bin/awl ~/.local/bin/awl

## First session

**1. Tell awl where your model is.** Skip this step if Omarchy Local AI is running: awl finds it by itself.
For any other server, add these lines to your shell's startup file (`~/.bashrc`) and open a new terminal:

    export AWL_URL=https://api.example.com  # or http://127.0.0.1:PORT for a local one
    export AWL_KEY=your-api-key             # if the server wants one
    export AWL_MODEL=your-model-name        # leave out for the server's first model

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
  Plan mode only reads. `/network on` stops the network questions for this session.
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

**Terminal-Bench 2.1, all 88 tasks, with Muse Glimmer 1.5 (4-bit, reasoning effort xhigh) on one GPU:**

| | awl | Pi 1.10.0 |
|---|---:|---:|
| Tasks solved | **76 (86.4%)** | 75.0% (65 of 87, then 66 of 88) |

Pi's result is the average of its two runs on the
[Local LLM Leaderboard](https://huggingface.co/spaces/OpenEvals/local-llm-leaderboard) on 2026-12-25; we ran awl once,
with that board's settings, on another machine. The lead could still be luck: if both were equally good, a gap as large as
the one to Pi's better run would come up by chance about 8 times in 100 (p = 0.085). awl had been run
before on most of the tasks, and developed with some. On the 23 that we find no earlier awl run of, it solved 18.

**The program itself, awl v0.7.0 and Pi 1.11.0 on one machine, without a model:**

| | awl | Pi |
|---|---:|---:|
| Size, with what it needs | **1.5 MB** | 125 MB |
| Start to the first request | **8 ms** | 308 ms |
| Between model calls, after a short command | **4.6 ms** | 8.0 ms |
| Between model calls, after reading a file | **0.9 ms** | 6.8 ms |
| Memory, waiting for you | **1.4 MB** | 89 MB |
| Memory, peak in a run of 100 calls | **12 MB** | 121 MB |
| CPU time of that run | **1.1 s** | 5.0 s |

awl ran with its sandbox on; Pi has none. Each Pi number is the better one of its two builds. The first request is about
equally long for both. awl's peak leaves out one sandbox process of about 0.7 MB. 1 MB is 1,048,576 bytes.

[docs/comparison.md](docs/comparison.md) has how each number was measured, what differed, and where Pi is
equal or better. In two smaller, older tests others solved more tasks than awl: Oppi and goose 10 of 10, awl and Pi 8;
OpenCode 29 of 40, Pi 27, awl 26.

## Checked before release

**A check, not a score.** Before its release, awl v0.8.0 ran once on each of 22 tasks, with Muse Glimmer 1.5 (4-bit,
reasoning effort xhigh) on one RTX 4090. We look for crashes and hangs, and found none: awl ended every run itself, also
the five it did not solve, where it wrongly said it was done. Three replies ran into the length limit, and awl had to
ask again. awl's own sandbox was off; each task ran in a container.

| Tasks from | Run | Solved |
|---|---:|---:|
| SWE-bench Multilingual | 10 | 9 |
| Terminal-Bench 4.1 | 4 | 2 |
| DeepSWE v1.0 | 8 | 6 |

The first two groups were drawn at random by a rule fixed beforehand; the third is the first eight tasks of a full run.
So few tasks say little about how many awl would solve of all. Two of the Terminal-Bench tasks drawn were replaced
before awl ran, because our setup could not grade them. Of these 22 tasks, awl had been run before on one, from DeepSWE.

## More

- **Use it:** [every key and command](docs/using.md), [settings and MCP servers](docs/settings.md),
  [what a session records](docs/log.md)
- **More than one model:** [ask a stronger one](docs/advisor.md), [hand tasks to Antigravity](docs/agy.md),
  [see your quota](docs/quota.md)
- **Build on it:** [run awl from a program](docs/embedding.md), [develop awl](docs/development.md),
  [benchmark a change](docs/benchmarks.md), [cut a release](docs/releasing.md)
- **Follow it:** [changelog](CHANGELOG.md)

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
