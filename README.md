# awl

[![CI](https://github.com/AstralDrift/awl/actions/workflows/ci.yml/badge.svg)](https://github.com/AstralDrift/awl/actions/workflows/ci.yml)

awl is a small coding agent for the Linux terminal. You describe a task. A language model reads
your files, edits them and runs commands until the task is done. You can watch, steer or stop it
at any time.

It is one static binary. Size stays small on purpose, and the build reports it; a larger binary
does not fail CI. It works with any OpenAI-compatible server: a model on your own GPU, or a
hosted API such as OpenRouter. The commands the model runs are sandboxed.

On one RTX 4090, awl and Pi each solved 8 of 10 coding tasks with Muse Glimmer 1.5.
awl used 11% fewer output tokens and 7% less model time in that run.
[Compare all four harnesses](#local-benchmarks).

## Install

You need Linux (x86_64 or aarch64) and
[bubblewrap](https://github.com/containers/bubblewrap), which most distributions package as
`bubblewrap`. On Ubuntu, see [docs/ubuntu.md](docs/ubuntu.md). WSL and macOS are not maintained.

Build it with [mise](https://mise.jdx.dev), or with Zig 0.16.0 on your PATH:

    git clone https://github.com/AstralDrift/awl && cd awl
    mise install
    mise exec -- zig build
    cp zig-out/bin/awl ~/.local/bin/    # or any folder on your PATH

Or download a binary and `SHA256SUMS` from [Releases](https://github.com/AstralDrift/awl/releases)
and verify them, with the version you downloaded:

    sha256sum -c SHA256SUMS --ignore-missing
    gh attestation verify awl-linux-x86_64 --repo AstralDrift/awl \
      --signer-workflow AstralDrift/awl/.github/workflows/release.yml \
      --source-ref refs/tags/vX.Y.Z

The second command needs the [GitHub CLI](https://cli.github.com) and works on releases after
v0.1.0 ([details](docs/releasing.md#verifying-a-download)). See the [changelog](CHANGELOG.md) for release details.

## First run

Start awl in the project you want to work on:

    cd my-project
    awl

With no settings, awl looks for a model server on this machine at `http://127.0.0.1:12434`, where
Omarchy Local AI serves one. If none answers, awl says so and exits. For any other server, say
where it is first:

    export AWL_URL=https://api.example.com
    export AWL_KEY=your-api-key
    export AWL_MODEL=your-model-name     # if not set: the first model the server lists
    awl

With Google's Antigravity CLI installed and signed in, the model can hand tasks to it, on your
Antigravity or Gemini Enterprise seat: [docs/agy.md](docs/agy.md). `/quota` shows what your accounts have
used and how much is left (a Google Cloud project's tokens, limits and throttling): [docs/quota.md](docs/quota.md).

Then type what you want and press Enter:

    › the tests in tests/test_api.py fail, find out why and fix it

To run one task and exit, for a script or CI:

    awl -p "fix the failing test"

In a container without bubblewrap (a benchmark's task container, a CI job), read
[Running awl in a benchmark or CI container](docs/safety.md#running-awl-in-a-benchmark-or-ci-container) first.

## Every day

- **Enter** sends. While the model works, Enter queues a message that it reads before its next
  step, so you can correct it without stopping it.
- **Esc** stops the turn. What you typed comes back in the prompt.
- **`@path`** attaches a file to your message. **`!command`** runs a shell command yourself and
  shows the model its output.
- **`/undo`** puts back the files the last turn wrote, edited or changed with commands.
  **`/diff`** shows every uncommitted change.
- **`awl -c`** continues the last conversation in this folder. **`/resume`** picks an older one.
- **`/mode`** picks how much awl asks: **Supervised** asks before each edit and command,
  **Auto-accept edits** asks only before commands, **Auto** (the default) runs edits and commands in
  the sandbox and asks before the network, **Full access** (only by `/mode full`) runs the network too,
  `fetch` and localhost included, and asks only about guarded files
  (the sandbox still confines files). **Plan** keeps files read-only, so the model only investigates and
  proposes. Shift-Tab cycles all but Full access ([Safety](docs/safety.md)).
- **`/model`** switches model.
- **`AWL_ADVISOR=MODEL`** lets the model ask a stronger one (another server, Gemini, or any
  headless CLI) before it finishes risky work ([docs/advisor.md](docs/advisor.md)).
- **`/bg TASK`** starts a second agent in the background. **←** at an empty prompt shows all of
  them, and your saved conversations.
- **Ctrl-D** quits.

`/help` lists the keys and commands. The full guide is [docs/using.md](docs/using.md).

## What is sandboxed

The commands the model runs go through bubblewrap. Inside it they:

- can write only to the project, `/tmp` and build caches (and, when the project is a linked git
  worktree, the main repository's `.git`);
- see an empty home folder, with only the project, toolchains and build caches put back: no keys,
  passwords, documents or other projects. To show the model another folder, start awl with
  `AWL_SANDBOX_HOME=path`;
- cannot use the network. When the model needs it, awl shows you the command and asks, for that
  one command;
- cannot change `.git/hooks`, `.git/config` or `AGENTS.md`, which would change what runs later;
- see only a short list of environment variables, and none that look like a secret.

What the sandbox does not do:

- It does not hide files outside your home folder, what is in `~/.cache`, or the home folder itself
  when you start awl in it. Anything the model reads is sent to the server you chose.
- It does not make a repository or submodule inside the project safe for your own git. A command can
  change its config, and git runs programs a config names, sometimes on a plain `git status` at the
  top ([docs/safety.md](docs/safety.md)).
- It does not cover commands you run yourself with `!command`.
- It is not a virtual machine: commands share your kernel. It is built to contain a careless or
  misled model.

Keys and tokens that show up in command output are replaced by `[REDACTED]` before the model or
the session file sees them.

If bubblewrap is missing or cannot start, awl refuses the model's commands instead of running
them unprotected, and `awl -p` stops before it starts (exit 2) and says why. In a benchmark or CI
container, see [Running awl in a benchmark or CI container](docs/safety.md#running-awl-in-a-benchmark-or-ci-container). Ubuntu 24.04 needs one set-up step, and 26.04 none: [docs/ubuntu.md](docs/ubuntu.md).
Every rule and its limits, and where each one is tested are in [docs/safety.md](docs/safety.md).

## What awl saves

- Each conversation is a file in `~/.local/state/awl/sessions/`, readable only by you. Nothing
  deletes them but you (← then Backspace).
- Between the messages, that file records when each prompt, request and tool call happened, how
  long it took, how it ended and who decided. `awl log` lists them; `awl log SESSION` prints one
  as a timeline. Fields, and what is not recorded: [docs/log.md](docs/log.md).
- The prompts you typed are in `~/.local/state/awl/history`.
- Your conversation goes to the server in `AWL_URL` and to no one else. There is no telemetry.

## Settings

awl has no settings file. Every setting is an environment variable, and `awl -h` lists them. The
ones you are most likely to want:

    AWL_URL, AWL_KEY, AWL_MODEL    which server, which key, which model
    AWL_MODE=ask                   start Supervised (or edits, full, plan)
    AWL_FULL=1                     start full-screen

All of them, with defaults: [docs/settings.md](docs/settings.md).

awl also reads `AGENTS.md` files (your project's instructions for agents) and Agent Skills from
`.agents/skills/`. A repository's own ones load only once you trust its folder: awl asks the first
time, and `-p` needs `--trust`. See [docs/using.md](docs/using.md#what-it-loads).

MCP servers (stdio) go in `~/.config/awl/mcp.json`, in the `mcpServers` shape Claude Desktop and
Cursor use, so an existing config can be pasted. Their tools reach the model as `server__tool`; the
servers run as you, outside the sandbox, so every call asks first unless you chose Full access
([docs/settings.md](docs/settings.md#mcp-servers)).

## Local benchmarks

### Checking what should stay the same

In v0.4.0, awl asks the model to test a boundary case and compare preserved output
directly with the original in the same command. For example, when optimizing a query,
check that the faster version returns the same rows even when values tie.

We compared this instruction with the original prompt on build `fbc08cb` using the
same local Muse Glimmer 1.5 setup described below. Each row counts attempts per build.

| Development tasks | Original solved | New solved | Original calls | New calls |
|---|---:|---:|---:|---:|
| HTML filtering and SQL optimization, twice each | 3/4 | 3/4 | 130 | 102 |
| [Four additional tasks](https://github.com/AstralDrift/harness-lab/blob/main/tasks/focus4.txt), once each | 3/4 | 4/4 | 111 | 93 |

The new prompt used fewer calls in both samples. The only difference in passes was
a gRPC server task. Both builds passed when we repeated it. These small samples
leave the effect on reliability uncertain.

### Muse Glimmer 1.5 on one RTX 4090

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

### Earlier comparison with pi and opencode on Inkling 2 Mini

One night of Terminal-Bench 2.0: 20 of its 89 tasks, each run twice, so 40 trials per harness.
The model was Inkling 2 Mini on one RTX 4090. Every harness got the same model settings:
128K context, 65,536-token reply cap, medium reasoning, the model card's sampling. One task ran
at a time, with each task's own time limit (900 s for 19 of them).

| | Passed | Total time | Time outside the model | Prompt tokens |
|---|---|---|---|---|
| awl (5e09397) | 26/40 | 158 min | 20 min | 24.0M |
| pi 1.10.0 | 27/40 | 178 min | 24 min | 32.5M |
| opencode 1.19.6 | 29/40 | 172 min | 51 min | 23.9M |

The facts-only system prompt now on main also passed 26/40, in 191 min with three more
timeouts. The pass counts are within noise of each other. Most of opencode's lead is one task it solved
by reading a file-format spec with its web tool. On tasks both solved, awl was faster than pi on
9 and slower on 5. This is one model and one night, run by awl's author with the harness in
`arena/`. The setup, every task, and how to rerun it: [docs/comparison.md](docs/comparison.md).

## More

- [docs/using.md](docs/using.md): every key and command, background agents, long sessions
- [docs/log.md](docs/log.md): what a session records, and `awl log`
- [docs/safety.md](docs/safety.md): the sandbox in full
- [docs/settings.md](docs/settings.md): every setting
- [docs/embedding.md](docs/embedding.md): running awl from a script or another program
- [docs/agy.md](docs/agy.md): Antigravity's agy as a subagent
- [docs/wsl.md](docs/wsl.md): WSL notes (not maintained)
- [docs/advisor.md](docs/advisor.md): a small model that asks a stronger one
- [docs/quota.md](docs/quota.md): `/quota` and `awl quota`, what your model accounts used and have left
- [docs/development.md](docs/development.md): building, testing, contributing
- [docs/benchmarks.md](docs/benchmarks.md), [docs/releasing.md](docs/releasing.md): measuring a change, cutting a release
- [PLAN.md](PLAN.md), [CHANGELOG.md](CHANGELOG.md): what is next, what changed

## License

MIT (see [LICENSE](LICENSE)). The skills adapted from pstack keep pstack's MIT notice next to them.
