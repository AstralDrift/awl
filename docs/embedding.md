# Running awl from another program

This page is for programs that run awl as a child process: a sandbox runner, CI, a
benchmark harness. Hearth is one. It runs `awl -p` inside
bubblewrap with a cleared environment, then reads awl's session file to fill in its receipts.
Its core is checked by `tests/embed.sh`, other parts by `tests/e2e.sh` (both in `zig build e2e`) and by the suites of
`zig build sandbox`. A change to any of it is
a breaking change. It ships behind a new setting, with the old form kept working, and the
release notes say so.

## Pin a release

Releases attach `awl-linux-x86_64`, `awl-linux-aarch64` (experimental) and `SHA256SUMS` (`sha256sum` format).
These names and that format are stable. See [Rebuilding a release](releasing.md#rebuilding-a-release)
to rebuild one and compare. `awl --version` prints one line on stdout and exits 0:

    awl 0.1.0 (8d7c9ae)

That is the `build.zig.zon` version and the first 7 digits of the commit, or `(unknown)` for a build
made without git.

## One run: `awl -p TASK`

`awl -p TASK` runs one task without a TUI and exits. It never asks anyone anything, at a terminal
or not, and it does not read stdin. A step that would need a person is refused, and the result
the model gets says why (see [Tool results](#tool-results)).

- **stdout**: the model's text. Each reply that has text goes on its own line, and the final reply
  comes last. A pipe or a file gets each reply once it is whole, not piece by piece: one that is cut off is asked for again
  and nothing of it is there. When every try fails, the text of the last one is printed and the run fails. A program that
  ends awl with SIGTERM or SIGKILL does not get the reply under way. An answer that awl asked the model to go over again ([names in new Go tests](using.md#names-in-new-go-tests)) is not there but on
  stderr; when no other comes, also when the run then fails, it is printed after all. With `--output-format json`
  `response` has the answer that stands, and one that was put off is not printed at all: it is in the session file only. awl asks the model to give its
  answer again in full. A program that kills awl by a time
  limit of its own may do so while awl waits for that: `AWL_DEADLINE` ends the wait in time.
- **stderr**: progress for people (tool lines, notes, errors). Not a stable format.
- **Read both pipes**, or send stderr to a file. While nobody reads a full pipe, awl waits. SIGINT or `AWL_DEADLINE` ends
  that wait, and what awl still had to write there is lost: for stdout the run fails, for stderr every later message is
  dropped, the error at the end too.
- **A closed stdin, stdout or stderr** is `/dev/null` to awl, open for reading only. With stdout closed nobody gets the
  answer, so the run ends with exit 1.
- **Exit status**:

| Status | Meaning |
|---|---|
| 0 | The model finished: a reply with no tool calls, and stdout took all of it. When only text from before that reply is missing (a disk that was full for a while), a line on stderr says so. |
| 1 | The run stopped early: it hit the step limit (`AWL_MAX_STEPS`), the model could not be reached or kept failing after retries, or it wrote its tool calls as text three times in a row (the server's tool-call parser did not read them), or three replies in a row were stopped for repeating themselves (`AWL_REPEAT`). At the step limit awl first asks for one last report with tools off. |
| 2 | Nothing ran: bad arguments (`-h` prints usage and exits 0 on stdout; an unknown flag, `-c` with `-r`, or an empty `-p` prints it on stderr), a bad setting (`AWL_URL`, `AWL_MODE`, a numeric setting that is not a whole number, `AWL_MAX_STEPS=0`), no `AWL_MODE` in a project that is or holds the home folder ([safety.md](safety.md)), no model at `AWL_URL` and no `AWL_MODEL` (also while the server answers HTTP 503 because it still loads one), a TLS failure, `-c` with no session started in this directory, `-r` of a file awl cannot read, or a session another awl holds. |
| 130 | SIGINT: the running command was stopped and the run ended. |
| 134 | awl itself failed (a panic); the message is on stderr. The command that ran and the background jobs were stopped. Outside the sandbox (`AWL_SANDBOX=off`) two things can go on: what the command in front had started in a session of its own (`setsid`), and any of them if awl fails again on the way. Please report it. |

awl handles SIGINT only. SIGTERM and SIGKILL end it at once, and the session file then ends wherever
the run had reached. Background jobs the model started are stopped when awl exits, unless it is
killed. One exception: with `AWL_SANDBOX=off`, a job that still runs when `awl -p` ends normally (exit 0) goes on, since a
server may be what the task asked for. Stopping it is then up to you: stderr has a line for each, `background job N (CMD)
goes on without awl: pid P, output in LOG. Stop it with: kill -- -G`, with a `-G` for
each process group of the job. A job holds neither awl's stdout nor any other
descriptor you gave awl, so a read of awl's output ends with awl; a small process of awl's, called `joblog`, may go on copying a job's output to
its log until the job ends (stop it and the job gets a closed pipe). A run that ends any other way (an error, SIGINT, `AWL_MAX_STEPS`,
`AWL_DEADLINE`, `AWL_BUDGET_TOKENS`) stops its jobs, and so do a sandboxed run, `--bg` and the TUI. Without a
sandbox, `-p` and `--bg` then also stop what a command left in a session of its own (`setsid`) with its stdout or stderr
still open. awl sends each process SIGTERM once (`timeout` passes it on, so what it runs can get it more than once), and
SIGKILL if it is still there after half a second.

A log takes 64 MB at most. Of a longer output it keeps the first and the last 32 MB, with the line `[awl: the middle of
this output is left out here; its last 32 MB follow]` between them. While such an output goes on, its last 32 MB are written
round and round and put in order at the end; until then the last line of the file says before which byte the newest output
is. What a full disk does not take is dropped: the job goes on, and the file (once it has room for a line) and the notice of
the job's end say so.

Without a sandbox awl knows such a process only by the output it was given, so these it neither stops nor names:

- what a command detached with all its output redirected;
- what holds that output as another descriptor alone (`setsid server 3>&1 >/dev/null 2>&1 &`). A program awl did not start
  can hold it that way too: ssh passes a command's descriptors to a shared connection that was open before. When `awl -p`
  ends normally it says that the job goes on, with its log and no pid;
- what runs as another user (`sudo`), whose descriptors awl cannot read.

awl keeps a descriptor above 2 that you give it, such as a lock, but no program it starts gets it, with or without a sandbox: in
`awl -p 9<file` a command cannot read 9. Give the file's path instead, also in a setting: a subagent reads `AWL_CA_FILE` too, and
cannot open `/dev/fd/9`.

## Environment

awl reads its environment, and the user's [settings file](settings.md#the-settings-file) for what the environment leaves
out. An embedder sets:

| Variable | Use |
|---|---|
| `AWL_URL` | OpenAI-compatible base URL, e.g. `http://127.0.0.1:8080`. awl sends `/v1/models` and `/v1/chat/completions` under it. |
| `AWL_KEY` | Sent as `Authorization: Bearer <key>`. **When it is set, even to the empty string, awl uses it as is and never sends a key file's.** Unset, awl sends the key in `$HOME/.local/state/omarchy/local-ai/gateway.key`, only when `AWL_URL` is `localhost` or `127.*`. An embedder should always set it. |
| `AWL_MODEL` | Model name. Unset, awl uses the first model `/v1/models` lists, and a server that is down or still loading at the start is exit 2 at once. Set, the first request is retried for about 31 s. awl reads the size of the context window only at the start, from the same list, so set `AWL_CTX` too, or start awl once the server is ready (`/health` of llama.cpp). |
| `AWL_RETRIES` | Leave it unset for a server that may start again during a run: once the run has had a reply, awl then waits for a server that is away as long as `AWL_TIMEOUT` says (600 s by default). Set, it is the exact number of retries. [settings.md](settings.md) has the details. |
| `AWL_MODE` | `auto` (the default, except where the project is or holds your home folder or is awl's state folder, or `AWL_SANDBOX_WRITE` opens your home: there, unset, `-p` is exit 2 before any request and `awl --bg` waits for an answer. **So set it**), `ask`, `edits`, `full`, or `plan` (files read-only); the table in [safety.md](safety.md) has what each allows. Under `-p` nobody can approve, so what a mode would ask about is refused: `ask` refuses every command and file change (`not run: ask mode needs…`, `not written: ask mode needs…`), `edits` every command (`not run: edits mode needs…`), every mode but `full` a command with `network: true` and `fetch`, and `plan` runs bash in a sandbox of its own with the project mounted read-only (no background jobs). Use `auto` for unattended runs. |
| `AWL_MAX_STEPS` | Model replies per run (default 10000, a guard against a run that never ends rather than a budget; set it to cap a run). |
| `AWL_DEADLINE` | Seconds the run may take, counted from awl's start (also `--deadline S`). Set it a little under your own timeout for awl, so the run ends with its final report instead of being killed: the model sees the time left, is told to wrap up at 80% (`AWL_DEADLINE_WRAP`), and with a tenth of the time left (at most 60 s) no more tools run and awl asks for the report. The run then ends as `deadline` (exit 1). A model request under way at that point is not cut (it is given up `AWL_TIMEOUT` seconds after the deadline when no reply has begun), so leave a margin. Unset: no deadline. |
| `AWL_BUDGET_TOKENS` | Tokens the run may use, prompts and replies, subagents included (also `--budget-tokens N`). The model sees what is used, is told to wrap up, and awl lowers each request's `max_tokens` so the run ends with its final report inside the limit, as `budget` (exit 1). When not even the first request fits, nothing is sent. `--output-format json` then also has `"budget":{"limit_tokens":N,"used_tokens":M}`, where `used_tokens` counts every request, those of a background subagent that the run's end stops too; `usage` leaves out the final report and failed tries. A `max_tokens` is then sent even with `AWL_MAX_TOKENS=0`. [settings.md](settings.md) says what is estimated. Unset: no limit. |
| `AWL_APPROVE` | `safe`: a `network: true` command or `fetch` that awl knows to destroy nothing runs, as does such a command under `AWL_MODE=ask` and `edits`; any other is refused as without it, every git command with the network among them (`git fetch`, `pull`, `push`, `clone`: fetch before, or see [safety.md](safety.md#safe-commands-without-a-question)), and the refusal ends with `AWL_APPROVE=safe, … does not cover it: REASON.` `off` or unset: the default. Any other value: exit 2. [safety.md](safety.md#safe-commands-without-a-question) has what it covers. |
| `AWL_NETWORK` | `off`: a command that asks for the network (`network: true`) is refused at once, with `not run: AWL_NETWORK=off: …` as its result, and `AWL_SANDBOX_NET=on` is ignored. The model is told in its system prompt. Any other value, or unset: the default (no network for commands; under `-p` a `network: true` command is refused because nobody can approve it). |
| `AWL_SUMMARY` | A file path. When the `-p` run ends, awl writes one JSON object there saying how it went (see [Run summary](#run-summary)). |
| `HOME` | Where awl looks for the user's files (below). |
| `XDG_STATE_HOME` | Session files go to `$XDG_STATE_HOME/awl/sessions/`, else `$HOME/.local/state/awl/sessions/`. |
| `AWL_SETTINGS` | `off`: awl does not read the user's [settings file](settings.md#the-settings-file). Set it for runs that must not depend on the machine they are on. |
| `XDG_CONFIG_HOME` | User config, else `$HOME/.config`. Must be absolute: a relative one is ignored. In the project, awl makes its `awl` folder there, read-only to commands ([safety.md](safety.md)). |

The model's commands get only the variables on a short allowlist (`envOk` in `src/sandbox.zig`:
`PATH`, `HOME`, `LANG`, `TERM` and the like, `LC_*`, and the `MISE_*`/`ASDF_*` tool settings), and
never one whose name contains TOKEN, KEY, SECRET, PASS, AUTH, CRED, COOKIE or SESSION. So `AWL_KEY`
never reaches them, and neither does a variable of your own: pass what a command needs in a file,
or through `AGENTS.md`. This holds with `AWL_SANDBOX=off` too (tested in `tests/nosandbox.sh`).

`awl -h` lists the other settings. Leave `AWL_SANDBOX` unset: awl then runs every command in its own
bubblewrap sandbox with no network. Where `/usr/bin/bwrap` is missing or bubblewrap cannot start, `-p` in
Auto, Full access or Plan mode stops before its first request with exit status 2 and the reason on stderr
(also in `--output-format json`'s `error` and the summary's), rather than run with every command refused.
`AWL_SANDBOX=on` keeps the run going with each command refused (`not run: …`), as before this check; a
benchmark or CI container that is thrown away after the run can set `AWL_SANDBOX=off`
([safety.md](safety.md#running-awl-in-a-benchmark-or-ci-container) says what that leaves unprotected). awl then says so in one line on stderr.

`AWL_NETWORK=off` is a policy on what commands ask for. Commands are actually kept off the network by
awl's sandbox (bubblewrap with its own network namespace). With `AWL_SANDBOX=off` there is no sandbox,
and a command that does not say it needs the network can still reach it.

### Sockets under `/tmp`

Unix sockets let a command act outside the sandbox, so when the session sandbox starts (at the
first command) awl hides every socket at `/tmp/NAME` and `/tmp/DIR/NAME`, and all of `/tmp/.X11-unix`
and `/tmp/.ICE-unix`. It hides them by mounting `/dev/null` over each one, or, for a folder that holds
nothing but sockets (tmux's `/tmp/tmux-<uid>`, an ssh agent's), an empty folder with the same mode over
the whole folder, so any number of sockets there costs one mount; what a command writes into that folder
stays in the sandbox (`tmux -L NAME` in a command starts its own server there). Sockets deeper than that, like `/tmp/DIR/SUB/NAME`, and sockets created after the sandbox
started outside such a folder, stay reachable. A dead socket (no process holds it, and it is over ten seconds old)
beside other files is left as it is, since nothing can answer on it. This depth is tested (`tests/sandbox.sh`) and will not change without a release note.

To give commands one socket of yours on purpose, name it: `AWL_SANDBOX_SOCKETS=/tmp/run-1/web/fetch.sock`
(`:`-separated full paths, matched exactly). Every other socket stays hidden. Prefer this to relying on
the depth.

tmux's folder (`/tmp/tmux-<uid>`, made if it is not there) is always such an empty folder, and the sockets that `TMUX`,
`HERDR_SOCKET_PATH` and `HERDR_CLIENT_SOCKET_PATH` name are hidden at any depth, in the project too: they control
terminals outside the sandbox.

Under `/run` awl hides every socket the user running it could connect to, at `/run/NAME` down to
`/run/A/B/C/NAME` (and all of `/run/user`): the host's services, such as docker, the system bus,
systemd-resolved (which answers DNS for a command that has no network), tailscaled, cups, a database's
socket. A link there to a socket kept outside `/run` and `/tmp` hides that socket, and a folder the user
can enter but not list, or that holds nothing but sockets, is hidden whole (unless `AWL_SANDBOX_SOCKETS`
names a socket in it).
`AWL_SANDBOX_SOCKETS` keeps a named one reachable here too, for example
`/run/postgresql/.s.PGSQL.5432`. As under `/tmp`, a socket created after the sandbox started is not hidden.

Everywhere else commands can see (`/var`, `/srv`, a cache in the home), awl hides every socket the
kernel lists with a path in `/proc/net/unix` that the user could connect to, at any depth: lxd's and
incus's sockets under `/var` give root to their group. `AWL_SANDBOX_SOCKETS` keeps named ones here too
(the Nix daemon's, `/nix/var/nix/daemon-socket/socket`, for `nix` in a command); the project's own
sockets (unless the project holds `~/.config`) and SSSD's name lookups (`/var/lib/sss/pipes`) are left alone.

### What commands see of `HOME`

A scratch `HOME` under `/tmp`, or one that is or is inside the project, is readable to commands but for a
few known secrets. Any other `HOME` is empty to them except for the project, toolchains and caches
([safety.md](safety.md#your-home-folder)); `AWL_SANDBOX_HOME=path:path` shows more of it, read-only.

### What awl reads under `HOME`

Your scratch `HOME` is part of the contract. awl reads, if present:

- `$XDG_CONFIG_HOME/awl/AGENTS.md`, else `$HOME/.config/awl/AGENTS.md`: the user's own rules, sent
  before the project's `AGENTS.md` files. This is the place for an embedder's instructions (Hearth
  writes one to say the session is offline). It loads in every folder; the project's own files
  load only when the folder is trusted, as its skills do (next item).
- `$XDG_CONFIG_HOME/awl/SYSTEM.md` and `APPEND_SYSTEM.md`, else `$HOME/.config/awl/`'s: the system prompt
  instead of the built-in one, and text added to it, when `AWL_SYSTEM` and `AWL_PROFILE` are unset. Not used where
  commands can write them, a scratch `HOME` under `/tmp` included: name the files in the variables there.
  `AWL_SYSTEM` naming a file that cannot be read or is over 16 KB is exit 2 before any request.
- `$XDG_CONFIG_HOME/awl/prompts/`, else `$HOME/.config/awl/prompts/`: slash-command prompts (the TUI, and `-p "/NAME args"`).
- `$HOME/.agents/skills/`: user skills, listed in the system prompt. The project's own
  `.agents/skills/` load only with `--trust` or the project root as a line in
  `$XDG_CONFIG_HOME/awl/trusted` (else `$HOME/.config/awl/trusted`), and so do its prompt files
  (`.agents/prompts/`, which can replace `/review` and `/init`) and its `AGENTS.md` and `GEMINI.md`
  files; without either, `-p` names how many of each it skipped in one line on stderr. An embedder
  that runs awl in its own checkout and wants the project's rules passes `--trust`.
- `HOME` and `/etc/passwd`, for where your home folder is: when the project is that folder or holds it (a scratch `HOME` inside the project counts), or is awl's own state folder, `-p` needs
  `AWL_MODE` and is exit 2 before any request without it. With it, `-p` has one line more on stderr, unless the mode asks about everything or is `plan`.
- `$HOME/.local/state/omarchy/local-ai/gateway.key`: sent only when `AWL_KEY` is unset and `AWL_URL` is `localhost` or `127.*`.
- `$HOME/.local/state/omarchy/current/theme/colors.toml`: theme colors (read under `-p` too, unused there).

Under `-p` it writes only session files (plus a `view-<pid>.txt` next
to them for the run's duration). The TUI also keeps a status file next to each session and a
prompt history file in the state directory. `-p` writes no status file. Like
every awl it locks its session file while it runs, so another awl that tries to resume that file is refused.

## Run summary

With `AWL_SUMMARY=/path/file.json`, a `-p` run writes one JSON object there as it ends, whatever
the exit status (also on a bad setting, exit 2). It is written to a temporary file next to it and
renamed into place, so a reader never sees half of it. A path that cannot be written is ignored:
the run's own exit status stands. Without the variable nothing is written. Fields:

| Field | Meaning |
|---|---|
| `version` | The format version, `1`. New fields may be added in a version; a changed or removed field bumps it. |
| `awl` | The build, as `--version` prints it without the leading `awl `: `0.1.0 (8d7c9ae)`. |
| `status` | `done` (exit 0), `step_limit` (exit 1), `deadline` (exit 1), `budget` (exit 1), `error` (exit 1 or 2), `cancelled` (exit 130). |
| `exit` | The exit status, as in the table above. |
| `steps` | Model replies received. |
| `tool_calls` | An object: tool name (as the model wrote it, unknown names included, cut at 32 bytes) to how many times it was called. |
| `commands` | One object per `bash` call, in order: `command` (the command string, or `null` when the arguments were not valid) and exactly one outcome: `exit` (code), `timed_out: true`, `interrupted: true`, `background` (the job number: started as a job, or moved to one at its timeout), or `not_run` (the first line of the refusal the model got, at most 300 bytes; see [Tool results](#tool-results)). An `AWL_PLAN` step has `then` (its number, from 1) after `command`, and follows its call's entry; `tool_calls` counts it as a `bash` call. |
| `files_written` | Paths `write` and `edit` changed, as the model wrote them (usually relative to the working directory), each once, in first-change order; at most 64, each at most 200 bytes. Files commands changed are not known. |
| `session` | The session file's path. |
| `error` | Only with `status: error`: the last error message awl printed. |

```json
{"version":1,"awl":"0.1.0 (8d7c9ae)","status":"done","exit":0,"steps":3,
 "tool_calls":{"bash":2,"edit":1},
 "commands":[{"command":"pytest -q","exit":1},{"command":"pytest -q","exit":0}],
 "files_written":["src/app.py"],"session":"/home/u/.local/state/awl/sessions/20261101-120000-4242.jsonl"}
```

## The session file

One file per run, `$XDG_STATE_HOME/awl/sessions/<YYYYMMDD-HHMMSS>-<pid>.jsonl` (the pid with leading zeros,
seven digits; `_1`, `_2` appended when the same process starts two in one second: `/new`, a rewind). The newest name sorts last. One JSON object per line:

1. A meta line: `{"awl":"0.1.0","model":"…","cwd":"…"}`. Before `"cwd"`, a subagent's has `"parent"` (its
   parent's session path) and a rewound copy's `"from"` (the file names it was copied from, oldest first).
   A fork's has `"fork"` (the file name it was copied from) and `"fork_lines"` (lines 1 to that number are the copy).
2. OpenAI chat messages, in order, as sent to the model:
   - `{"role":"user","content":"…"}`
   - `{"role":"assistant","content":"…","tool_calls":[{"id":"…","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]}`.
     `content` and `tool_calls` may each be missing. `arguments` is a JSON string, as the model wrote
     it, and may not be valid JSON. The message may also carry `reasoning_content`.
   - `{"role":"tool","tool_call_id":"…","content":"…"}`: one per call, after its assistant message, in
     call order. Ids are the model server's and can repeat across turns, so match each call to the
     first unused tool message after it.
3. Between them, records: `{"awl":"<kind>","t":"2026-12-12T16:14:35.815Z",…}`, what awl knows about
   the messages (when, how long, how a call ended, who allowed or refused it, the tokens a request
   used). **Skip any line that has an `"awl"` key** to read the messages alone: that rule has held
   since before records existed, and a reader that follows it needs no change.

Lines are only appended. When a long run compacts its context, awl appends the summary it now
sends in place of older messages; the older lines stay. Old tool output is cut in what is sent to
the model (`[old tool output elided …]`), never in the file.

### Records

A record is one flat JSON object on one line; `t` is the UTC wall-clock time with milliseconds.
A record about a message is the line right before it: `prompt` before a user message, `request`
before the assistant message it produced, `tool` before a tool result; only `typed` is the line right after
its message. New fields and new kinds
may appear; a changed or removed one is a breaking change.

| `awl` | Fields |
|---|---|
| `start` | Once per process that writes to the file. `how`: `new`, `resume` (`-c`, `-r`) or `rewind`. `version`, `commit` (7 digits or `unknown`), `pid`, `ui` (`print` for `-p`, `tui`, `bg` for a background agent, `sub` for a subagent), `endpoint` (scheme and host only: no path, query or key), `cwd` (the folder this process runs in), `model`, `profile` (the per-model profile's match, `file`, `off` or `none`), `mode`, `sandbox` (`on`, `off`, `missing`), `network` (`ask`, `on`, `off`), `context` (`fresh`, `compact`), `window` (tokens, 0 unknown, as it is in the TUI with `AWL_MODEL` set: the server is still being asked), `system_bytes`, `elide` (`on`, `off`), `reset_at` (percent), in a git repository `git_branch` (empty when detached) and `git_commit`, and last `instructions`: an array of what the model was given or not ([log.md](log.md)), each `as`, `file`, `bytes`, `state` (`sent`, `out`), and `why`, `hash`, `found`, `listed`, `names` where they apply. |
| `prompt` | `by`: `user`, `steer`, `parent` (a subagent's, from the agent that started it), or `awl` (a note awl wrote to the model). `note_lines`: how many lines at the start of the message are a note of awl's, before the user's words. |
| `typed` | Right after a user message from the TUI, for `/rewind`. `typed`: the prompt as it stood in the input line. In it U+001D, U+001E and U+001F stand for an `@`, `!` and `/` that were pasted, and U+001C stands before and after a long paste. |
| `request` | One model request; a retry is its own record. `t` is when it was sent, `ms` how long it took, `ttft_ms` how long until the first thinking, text or call arrived and `last_ms` until the last one (when none did: `"ttft_ms":null` and no `last_ms` on a reply; neither key on a failed request with no token, or on a record from before awl kept them), `model` the model asked. `in`, `out`, `cached`: tokens as the server counted them, or bytes / 4 with `estimated: true`. `reasoning_tokens`: of `out`, the reasoning tokens, when the server counts them; `reasoning_hidden: true` when it streamed less than a byte of reasoning per token, so `ttft_ms` is the first visible token, not the first generated. `purpose`: `summary`, `report` or `ask` (the user asked about a call that waits for a yes) when it was not a step. On failure: `error` (awl's error name), and for a server's answer `http` and `detail`; no assistant message follows. |
| `tool` | `t` when the call started, `ms` until its result (a wait for approval included), `tool`, `id` (its result's `tool_call_id`; left out over 256 bytes), `status`, and where they apply `exit` (bash exit code), `job` (the background job it became; on an `agent` call, the background agent), `net: true` (ran with the host network), `then` (an `AWL_PLAN` step of the bash call before it, its number from 1: such a record comes after its call's result, which holds the step's output, and no message of its own follows it), `by` (who decided: `user`, `mode`, `prefix`, `env`, `no_terminal`, `sandbox`, `awl`), `tree_before` and `tree_after` (bash, where awl took a snapshot around it: git tree ids; equal when no file in them changed: files git ignores, in a nested repository or over 16 MB are not in them). |
| `approval` | A question to the user and the answer (never under `-p`): `for` (`command`, `file`, `guarded`, `network`, `mcp`, `plan`: the model's plan, where `yes` also writes a `mode` record; `question`: a question of the model's, whose `answer` is `answered` or `stop`), `answer` (`yes`, `no`, `always`, `prefix`, `stop`), `prefix`, `ms` waited, `asked` (how often the user asked the model about it, when they did), `by`. |
| `job` | awl saw a background job or agent end: `job`, `agent: true` for an agent, `end` (`exited`, `stopped`), `exit`. |
| `undo` | `/undo`, or `/rewind` with files, put `files` files back. `plus` and the rest as in `end`. |
| `shell` | The user ran a `!` command: `ms`, `ok`. Never the command itself: that is only in the next prompt, when there is one. |
| `mode` | `mode` (`ask`, `edits`, `auto`, `full`, `plan`), `by` (`user`, `approval`). |
| `model` | A `/model` or Ctrl-P switch: `from`, `to`, `step` (model replies so far). |
| `text_call` | The model's reply wrote a tool call as text (the server's tool-call parser missed it), so nothing ran and awl asked for the call again: `format` (`tool_call`, `tool_call+glm`, `tool_call+function`, `tool_calls+args`, `function` or `json`) and `name` (the tool it named). The `prompt` record of awl's note follows. |
| `repeat` | A reply was stuck repeating itself (`AWL_REPEAT`): awl stopped it, kept it up to the repeated block's first copy, and told the model to go on: `in` (`reasoning`, `content`, `bash` or `args`. An oversized repeating bash command, or a call whose arguments repeat for 16 KB in `bash` (256 KB in other tools, and for equal rows) or up to the token limit, drops the whole batch before dispatch) and `block` (the repeated block's length in bytes). The `prompt` record of awl's note follows. |
| `context` | `action`: `elide` (`outputs` cut from what is sent), `reset` or `summary` (`dropped` messages); `tokens` estimated afterwards. |
| `end` | A run ended: `outcome` (`done`, `cancelled`, `failed`, `max_steps`, `deadline`, `budget`), `ms`, `error` when it failed. Not from plain `awl -p`: `plus` and `minus` (lines that `write` and `edit` added and removed in this conversation so far), and where they apply `plan_done` and `plan_of` (the checklist's items), `ctx` and `ctx_of` (tokens in the context, and its size), `branch`, `pr` (the link of the pull request a command opened). |

`status`: `ok`, `failed` (a bash exit code ≠ 0 is in `exit`; another tool's error is in its result),
`timeout`, `background`, `interrupted`, `refused`, `declined`, `invalid`, `unknown`, `skipped`, `cut`.
They follow the result openings in [Tool results](#tool-results), without parsing text.

```json
{"awl":"request","t":"2026-12-12T16:14:35.815Z","ms":1840,"model":"m","in":4210,"out":96,"cached":4096}
{"role":"assistant","content":"","tool_calls":[{"id":"call_0","type":"function","function":{"name":"bash","arguments":"{\"command\":\"pytest -q\"}"}}]}
{"awl":"tool","t":"2026-12-12T16:14:37.660Z","ms":912,"tool":"bash","status":"failed","exit":1,"by":"mode"}
{"role":"tool","tool_call_id":"call_0","content":"1 failed\n[exit 1]"}
```

`awl log SESSION --json` prints the same file as one object per event, a message joined with its
record (`type`, `t`, the record's fields, then `text`, `reasoning`, `calls`, `arguments`, `output`);
`awl log --json` prints one object per session. A call with no result in the file (awl was stopped
while it ran) is an event with `"status":"unfinished"` and `"t":null`. See [log.md](log.md).

`python3 arena/atif.py SESSION.jsonl` maps the same file to one ATIF-v1.7 trajectory (`trajectory.json`
in Harbor). See [log.md](log.md#atif).

## Tool results

The tools are `read`, `write`, `edit`, `bash`, `fetch`, `todo` and `agent` (a subagent in plan mode whose final reply is the result: its commands cannot write the project or the session files, but can write `/tmp`, the build caches and `AWL_SANDBOX_WRITE`; [using.md](using.md#subagents)); the model searches through `bash`.
`advisor`, `agy`, `quota` and the tools of MCP servers are there too when they are set up. The terminal UI has `propose_plan` and `question` as well ([using.md](using.md#plan-mode)); `awl -p` never does. A call to a name that is not one
of the run's tools gets a result starting `unknown tool: NAME` (for `grep` and `find`, tools until
2026-12, it goes on to point at bash; for any other, it lists the tools). The calls of one reply run one at a time, in call order, except `agent` calls next to each other, which start together after the calls before them. A `bash` call's arguments are `command`, plus optional `timeout` (seconds, default 120), `background` and `network` (booleans), and with `AWL_PLAN=on` `then` (planned steps: their results follow the call's, each under `\n\n[then N: COMMAND]\n`, and a stop ends with `[then N not run: …]`; [using.md](using.md#planned-steps-awl_plan)).

A `bash` result is the command's output (stdout and stderr together), then the endings below. A progress
frame (text, then `\r` and more text on the same line) shows as its last frame, and `\r\n` as `\n`. Long output
keeps about its first 8 KB and last 12 KB, cut on whole lines (or a whole UTF-8 character when a line is longer),
with `\n[… lines A-B of N omitted: the full output (X KB) is in LOG. …]\n` between them (`part of line A of N`
when the cut is inside one line); A and B are line numbers in LOG, which holds the bytes as the command wrote them (over 64 MB: `: the first and the last 32 MB of the output (X KB) are in LOG`, and lines after the part left out have other numbers there; when a full disk did not take all of it: `: the output (X KB) is in LOG up to its first N KB`, and when the disk had room again, `, and its last 32 MB`, `, then part of its last 32 MB` or `, then from where the disk had room again` after it).

| Ending | Meaning |
|---|---|
| `\n[exit N]` | Exited with code N ≠ 0 (128 + signal number if killed by one). May be followed by hint lines `[PATH does not exist. …]`. |
| `(no output)` | Exited 0 and printed nothing. Exit 0 with output has no marker. |
| `\n[still running after N s: it continues as background job J (pid P); its output goes on in LOG. …]` | Still running at its timeout: it was not stopped, and goes on as background job J (see below). No exit status yet. When the command closed its output or sent it elsewhere (`exec >FILE 2>&1`), `it closed this output or sent it elsewhere, so LOG gets no more of it` stands in place of `its output goes on in LOG`. |
| `\n[a process it started in the background still has this output open: what it writes goes on in LOG (background job J). …]` | Exited (any exit code is shown above it, `(no output)` is not), but something it started with `&` still has its stdout or stderr open (a server, or a quiet `sleep 60 &`). awl keeps reading that output into LOG, so the process does not stall on a full or closed pipe; it is job J (see below). However many there are, they take none of the 16 places for background jobs. awl stops what is in the command's process session on exit, but not after a normal end of `awl -p` with `AWL_SANDBOX=off`. Not under `AWL_SANDBOX=docker`, where output written after the command exits is not kept. |
| `\n[timed out after N s; process group killed]` | Still running at its timeout and stopped: in Plan mode with the sandbox on, with the network allowed for this one command, or with no log file to go on in (`/tmp` cannot be written). No exit status. |
| `\n[interrupted by user]` | Stopped by SIGINT. No exit status. |
| `\n[ran with network, approved by the user for this command only]` | Ran with the host network (TUI only). `\n[ran with network, allowed by full access mode]` under `AWL_MODE=full`, `\n[ran with network, allowed by the user's setting for commands that destroy nothing]` because of `AWL_APPROVE=safe`. |

A background command's result is `started background job N (pid P); output goes to /tmp/awl-…log. …`.
When a background job ends, the next tool result starts with one line per finished job:
`[background job N (CMD) exited with code C; output in LOG]` (for what a command left writing to its output:
`[background job N (CMD) ended: nothing holds its output any more; output in LOG]`). After LOG a note in parentheses says when it is not the whole output: ` (its first and last 32 MB; the middle is left out)`, ` (part of it is missing: the disk was full)` or ` (deleted since: that output is lost)`. When the model's reply has ended, those
lines come instead as a user message of their own (a `prompt` record with `"by":"awl"`) and the run goes on;
under `-p` a reply that ends while a job runs waits for one to finish: up to 10 minutes while a background agent runs, 30 s for bash jobs alone (a server never exits: past that the run ends and awl stops them, or with `AWL_SANDBOX=off` leaves them running; output a command left behind is not waited for; an empty reply, no text and no tool call, waits the same way, but if no job ends it is asked for again, and the third in a row fails the run; but when the model had answered and only awl's notices about jobs or agents followed, the run ends as done with that answer after the third) (stdout then holds
the text of every final reply, in order). An `agent` call with `background: true` returns
`started background agent N; …`, and its answer arrives the same way, as
`[background agent N (PROMPT) is done; its answer:]\nANSWER\n[subagent: …]` (`has failed; it said:` when it failed); `{"stop": N}` stops it.

An `edit` result is `edited PATH at line L (-A +B lines)` (several changes: `edited PATH: N changes at lines
L1, L2 (-A +B lines)`; `replace_all`: `replaced N occurrences in PATH`, with ` (the first 3 shown)` past three),
then `:\n` and the changed lines as the file now reads, with one line before and after each change, numbered
as `read` numbers them (the first line of each part and every 10th, `N→`), parts apart joined by `…`; about
3 KB at most, then `[… more changed lines; read the file to see them]`. A line over 400 bytes shows 400 of them,
from 100 bytes before its first change when that is further in (`…` marks a cut end), and ends
` [this line has more changes further on; read it to see them]` when a later change on it is past those 400. An edit that leaves the
file empty ends `; the file is now empty` in place of the lines.

`read`, `write`, `edit` and `bash` also take the argument names other tools use: `file_path`, `filePath`,
`absolute_path`, `filename` and `file` for `path`; `cmd` and `script` for `command`; `old_str`, `oldText`,
`old_text` (and the `new_` forms) for `old_string` and `new_string`, in `edits` too; `contents` for `content`;
`replaceAll`; `start_line` and `line_start` for `offset`; `max_lines` for `limit`; `timeout_seconds` and
`timeoutSeconds` for `timeout`. A name is taken only when its object (the call, or one of `edits`) does not
also have awl's own, or another name already taken for it; MCP tools get their arguments as sent. The session
file keeps the call as the model sent it. An `invalid arguments for TOOL: …` result goes on with
`. TOOL takes NAME (required), NAME, …` and, for names it does not take, `; this call also had NAME, …`.

Every tool result except `todo`'s then ends with one more
line, after the endings above: `\n[time T, context C of W]` (time since the run started, the context
used and the window, e.g. `[time 3m12s, context 48k of 180k]`), or `\n[time T]` when the window is
unknown. With `AWL_DEADLINE` the time has its limit: `[time 3m12s of 15m, context 48k of 180k]`.
With `AWL_BUDGET_TOKENS` the run's tokens follow, `…, context 48k of 180k, tokens 1.2M of 3M]`; with `AWL_METER=full`
their parts too, and the cost when `AWL_PRICE` is set: `…, tokens 1.2M (in 1.2M, cached 1.1M, out 22k), cost $0.84]`.

Notes awl adds at the end of a result, each on its own line, for the model's sake:
`[awl: you have made this exact call N times …]`, `[awl stopped your reply here: at most 16 tool calls
run per reply …]`, `[awl: N steps are left in this run. …]`, `[awl: T are left before this run's deadline
stops its tools. …]` (once, at `AWL_DEADLINE_WRAP`), `[awl: N tokens, room for about K more replies at this context size, are left
before this run's token budget stops its tools. …]` (once), `[awl: the rest of this result is left out: the run's
token budget (AWL_BUDGET_TOKENS) …]` (the last results before the final report), `[awl: that timeout was the time this run has
left (AWL_DEADLINE), …]` (a bash command still running when the deadline cut its timeout), and
`[awl withheld N credentials (KINDS) from this output; …]` when credentials in the output were replaced
with `[REDACTED]` (the session file holds the redacted result too; `AWL_REDACT=off` turns it off).
`[changed since you read it: PATH, …]` names files the model read that something else changed since
([using.md](using.md#files-changed-since-the-model-read-them)).

A call that did not run has one of these results instead. Each opening is stable:

| Result starts with | Cause |
|---|---|
| `not run: ` | Refused before it started, such as a command over 128 KB, which Linux does not start (`not run: this command is N bytes long…`). Under `-p`: `not run: the network is off in the sandbox and only the user can approve…` or, with `AWL_NETWORK=off`, `not run: AWL_NETWORK=off: …` for `network: true`; `not run: the sandbox did not start: …` or `not run: awl runs the model's commands in a bubblewrap sandbox and /usr/bin/bwrap is missing…` (with `AWL_SANDBOX=on`; unset, `-p` stops before its first request instead, see [Environment](#environment)). |
| `[not run: ` | The reply was cut off by the token limit inside this call, or (`[not run: the run's deadline is near`) the run reached the point where its deadline stops its tools (`AWL_DEADLINE`). |
| `[skipped: ` | An earlier call in the same reply was interrupted. |
| `not read: ` | `read` of a path the sandbox hides from the model. |
| `not written: ` | `write`/`edit` outside the sandbox's writable paths, or to a guarded file (`.git/config`, `.git/hooks`, `AGENTS.md`, `GEMINI.md`, `.agents`, and the others [safety.md](safety.md) lists) with nobody to approve. |
| `invalid arguments for ` | Arguments were not JSON, or a field was missing or of the wrong type. |
| `Plan mode: ` | `AWL_MODE=plan` and the call would change a file. A plan-mode bash command that writes to the project gets the shell's own `Read-only file system` error instead. |
| `not asked: ` | `propose_plan` or `question` was not put to the user: Plan mode is off (for a plan), there is no terminal, or the plan or question breaks its limits. |
| `The user answered: ` | `question`: the option picked, or the words typed. |
| `The user approved the plan` | `propose_plan`: a yes. Plan mode is off from here on; the plan follows when the user edited it. |
| `The user did not approve the plan` | `propose_plan`: a no, followed by what the user wants changed when they said it. |
| `too many background jobs` | 16 already run. |
| `The user declined` | A person said no (TUI and background agents only, never `-p`). |
| `unknown tool: ` | The model named a tool awl does not have. |
| `spawn pipe: `, `spawn fork: `, `background fork: `, `background /tmp/awl-…` | The system refused a pipe, fork or log file. |

## Running awl inside another sandbox

awl's command sandbox cannot start inside some outer sandboxes (nested user namespaces, a covered
`/proc`). With `AWL_SANDBOX` unset, `awl -p` then stops before its first request (exit 2); with
`AWL_SANDBOX=on`, set by an embedder that wants the run without commands, commands fail closed with
`not run: the sandbox did not start: …`. awl never runs them
unsandboxed on its own. The options, and their risks, are in [nested-sandbox.md](nested-sandbox.md).
