# Settings

Each setting is an environment variable, or a line in `~/.config/awl/settings`. `awl -h` lists them too.

## The settings file

`awl setup` asks for your model's server, key, model and mode and writes them there. Every setting below can go in it:

    # one on a line: NAME=value
    AWL_URL=https://api.example.com
    AWL_KEY=your-api-key
    AWL_MODE=ask

- **The environment wins.** A variable that is set, also to nothing, is used in place of the file's line.
  `AWL_MODE=plan awl` changes one run.
- **A key stays with its server.** If the environment names another `AWL_URL` than the file, the file's `AWL_KEY` and
  `AWL_KEY_CMD` are not used. A file without `AWL_URL` means the default address. The same goes for the advisor's key,
  which without `AWL_ADVISOR_URL` belongs to awl's own server.
- **The value** is the rest of the line, as it is: no `$NAME` and no `~`. Quotes around all of it are taken off, and
  `export` before the name is allowed. A comment has a line of its own.
- **A line that is no setting** stops awl with its number (exit 2); so does a setting that is there twice.
- **Where.** `$XDG_CONFIG_HOME/awl/settings`, else `~/.config/awl/settings`; up to 16 KB. The model's commands can neither
  read nor write it, and a file they could have written is not used ([safety.md](safety.md)): one in `/tmp`, in the
  project you start awl in (your home folder is fine), or behind a link in a folder of yours. awl then says so.

## All settings

| Variable | Default | Meaning |
|---|---|---|
| `AWL_URL` | `http://127.0.0.1:12434` | OpenAI-compatible server: `http://` or `https://`, an address or a host name (resolved through /etc/hosts and the resolv.conf nameservers), with an optional path (`https://openrouter.ai/api`; a path ending in `/v1`, `/openai` or `/openapi` is used as it is, any other gets `/v1` added). `gcp`: Vertex AI in the accounts file's project ([quota.md](quota.md#vertex-ai-as-awls-own-model-server)) |
| `AWL_SETTINGS` | unset | `off`: the settings file is not read (clean evals and benchmarks). Only in the environment |
| `AWL_CA_FILE` | system bundle | PEM file of trusted CAs for `https://` (default: the first of /etc/ssl/certs/ca-certificates.crt, /etc/pki/tls/certs/ca-bundle.crt, /etc/ssl/ca-bundle.pem, /etc/ssl/cert.pem) |
| `AWL_MODEL` | first model the server lists | model id; `--model` sets it for one run |
| `AWL_KEY` | Local AI gateway key, if `AWL_URL` is `localhost` or `127.*` | bearer token |
| `AWL_KEY_CMD` | unset | shell command that prints a bearer token; run at start, again before 30 minutes are up and when the server answers 401 (e.g. `gcloud auth print-access-token`) |
| `AWL_ACCOUNTS` | `~/.config/awl/accounts.json` | the accounts file `/quota`, `awl quota`, the quota tool and `AWL_URL=gcp` read (an absolute path to a file), or `off` for none; not read where the model's commands can write it ([quota.md](quota.md)) |
| `AWL_AGY` | `~/.local/bin/agy`, `/usr/local/bin/agy`, `/usr/bin/agy` | the agy tool: an absolute path to Antigravity's `agy` CLI, or `off` for none; never `PATH`, and never a path the model's commands can write (not checked with `AWL_SANDBOX=off`) ([agy.md](agy.md)) |
| `AWL_AGY_MODEL` | agy's default | `--model` for the agy tool's calls; `/agy model NAME` replaces it. Once set, a call may name no other model outside `AWL_AGY_MODELS`; set but empty holds agy's default |
| `AWL_AGY_MODELS` | none | more agy models a call may name, separated by commas or spaces; with neither this nor a model set, a call may name any ([agy.md](agy.md)) |
| `AWL_MCP` | `~/.config/awl/mcp.json` | the MCP servers' config file (an absolute path to a file; anything else starts none), read instead of `~/.config/awl/mcp.json`; `off` starts none ([below](#mcp-servers)) |
| `AWL_MCP_TIMEOUT` | 60 | seconds an MCP server may take to start (initialize, then tools/list) and to answer one call |
| `AWL_MAX_STEPS` | 10000 | model calls per prompt (at least 1), in the TUI, `-p` and each subagent alike. The default is a guard against a run that never ends, not a budget: a long benchmark task is cut off by its own time limit first. A twentieth of the limit before the end (ten steps for a limit of 200 or less, fewer below 100, none below 10), the last tool result tells the model how many steps are left; at the limit awl asks for one report with tools off. Set it lower to cap a run, e.g. `AWL_MAX_STEPS=200`, the default up to 0.3.0 |
| `AWL_DEADLINE` | unset | seconds a run (one prompt, or all of `awl -p`, startup included) may take, or `@` and a Unix time (`@1766160000`); `--deadline` sets it for one awl; `0`: none. The time after each tool result reads `[time 3m12s of 15m, …]`; at `AWL_DEADLINE_WRAP` percent the model is told once how long is left and to wrap up; a bash call's timeout is cut to the time left (a command still running then goes on as a background job, as at its own timeout; one that cannot, a command with the network or in plan mode, is stopped). A tenth of the time, at most 60 s, is kept for the final report: at that point no more tools run (calls of a reply still waiting are answered `not run`), and awl asks for the report as at `AWL_MAX_STEPS`, without thinking, and ends the run as `deadline` ([embedding.md](embedding.md)). A subagent gets its parent's stop point as `@TIME`, so it ends first. A model request already under way when the time runs out is not cut, but from then on only the reply itself counts as data for `AWL_TIMEOUT`, not a server's keep-alives |
| `AWL_DEADLINE_WRAP` | 80 | when the wrap-up note comes, in percent of the deadline or of the token budget (`0`: no note, 0 to 100) |
| `AWL_BUDGET_TOKENS` | unset | tokens a run (one prompt, or all of `awl -p`) may use: prompt and completion of every request, cached input, retries, the final report and subagents included; `--budget-tokens` sets it for one awl; `0`: none. The line after each tool result reads `[time …, context …, tokens 1.2M of 3M]`. At `AWL_DEADLINE_WRAP` percent, or earlier when only one or two more replies fit, the model is told once to wrap up. Before each request `max_tokens` is lowered so that the request at its largest and a final report after it still fit; when a step no longer does, awl asks for the report as at the deadline and ends the run as `budget` ([embedding.md](embedding.md)). With `AWL_MAX_TOKENS=0` awl still sends a cap while a budget is set (65536 or less): without one a single reply could spend it all. A subagent or advisor gets an equal share of what is left, split with this run and those started with it. Prompt sizes are estimated (bytes / 3, or the server's last measured rate when higher), so a server that counts far more, sends no usage or ignores `max_tokens` can pass the limit; a request that failed before any reply is not counted, and neither are `agy` and `AWL_ADVISOR_CMD` |
| `AWL_METER` | short | `full`: the line after each tool result has the run's tokens without a budget too, with their parts: `tokens 1.2M (in 1.2M, cached 1.1M, out 22k)`; `cached` is a part of `in`, and `~` marks a count that is mostly estimated |
| `AWL_PRICE` | unset | `IN,CACHED,OUT` in dollars per million tokens (`0.5,0.05,2`): with `AWL_METER=full` the line ends with the run's cost, `cost $0.84`. awl has no price table. The one price is used for all of the run's tokens, a subagent's or advisor's on another model too |
| `AWL_RETRIES` | 5 | retries for transient model errors |
| `AWL_TIMEOUT` | 600 | seconds without data from the model, or without the server taking any of the request, before the request is given up (`0`: never). Keep-alives and empty pieces count as data only until the reply begins (a long prompt can take longer than this) and only until `AWL_DEADLINE`. The model list gets this long in all. A dead connection is found sooner: after 30 s without even an ACK awl opens a second connection to the server, and when that works and the first stays silent, the request goes again (once per request) |
| `AWL_CTX` | from the server | context window in tokens, when the server does not report it or reports it for another model |
| `AWL_ELIDE` | off | `on`: old tool outputs are trimmed from 60% of the window; off, they stay, so the server's cached prompt prefix holds until the one context reset ([using.md](using.md#long-sessions)) |
| `AWL_RESET_AT` | 85 | the context reset point in percent of the window, 50 to 95 (another value is exit 2). `AWL_CTX_MODE`, which chose between a fresh context and a summary, has no effect after v0.8.0: a full context always becomes a fresh one, and only a session that is not saved gets a summary ([using.md](using.md#long-sessions)). Remove it; a line with it in the settings file is an error |
| `AWL_REASONING` | `medium`; `xhigh` for Muse Glimmer 1.5 | `reasoning_effort` to send (`minimal`, `low`, `medium`, `high`, `xhigh`, ...; `off` sends none); `--effort` sets it for one run, `/effort` for this session only (`/effort default` returns here); one with a quote or backslash is not sent. Local AI's Qwen defaults to xhigh, about twice the tokens per turn; dropped automatically if a server rejects it. Muse Glimmer 1.5 takes only `low`, `medium`, `high` and `xhigh`: with another value awl uses `xhigh` and says so once (`AWL_PROFILE=off` sends it as written). A request without thinking (`AWL_THINKING=off`, `AWL_THINK_MAX`, after a reply cut off mid-thought) still sends it; if the server's chat template raises on that pair (llama.cpp's Qwen4: HTTP 500), it is sent again once without it, and no-think requests leave it out until `/model`. Muse Glimmer 1.5 cannot stop thinking: these requests, and the summary in a session that is not saved, send it `low` unless the effort is `off` |
| `AWL_MAX_TOKENS` | `65536` | output cap per reply (`max_tokens`; `0` sends none, except with `AWL_BUDGET_TOKENS`). Lowered to the room left in the window, by the server's last count and an estimate of what came since. Generous so heavy thinkers are not cut off. A reply cut off before any tool call gets a note asking the model to continue; one cut off inside a tool call runs nothing and asks for the call again |
| `AWL_SUMMARY` | unset | with `-p`: a file awl writes one JSON object to when the run ends (status, exit, steps, tool calls, each command's outcome, files written; [docs/embedding.md](embedding.md#run-summary)) |
| `AWL_SYSTEM` | `~/.config/awl/SYSTEM.md` if there, else built in | file whose text is the system prompt instead of the built-in one. Up to 16 KB (16384 bytes); a file that cannot be read or is larger is exit 2 before any request. An empty file is allowed: no base prompt is sent, only what awl adds. Set to nothing (`AWL_SYSTEM=`), the built-in prompt is sent and `SYSTEM.md` is not read ([using.md](using.md#your-own-system-prompt)) |
| `AWL_PROFILE` | auto | the per-model profile: `auto` (awl's built-in table, by model id; its one entry is Muse Glimmer 1.5: [using.md](using.md#muse-glimmer-15)), `off`, or a file whose text is added to the end of the system prompt in place of the table's entry (up to 16 KB; one that cannot be read or is larger is left out with a note). Unset, `~/.config/awl/APPEND_SYSTEM.md` is added if there; set to anything, `auto` and `off` too, it is not ([using.md](using.md#your-own-system-prompt)) |
| `AWL_AGENTS` | on | `off` loads no AGENTS.md files (clean evals and benchmarks) |
| `AWL_SANDBOX` | on | `off`: the model's commands run unsandboxed (only in a throwaway container or VM: [safety.md](safety.md#running-awl-in-a-benchmark-or-ci-container)). Unset, `awl -p` stops before its first request where bubblewrap is missing or cannot start; `on`, set, runs it anyway with every command refused. `docker`: they run in a Docker container instead of bubblewrap (stock Ubuntu 24.04 without sudo: [safety.md](safety.md#the-docker-sandbox)). WSL is not supported. See [safety.md](safety.md) |
| `AWL_SANDBOX_IMAGE` | ubuntu:24.04 | With `AWL_SANDBOX=docker`: the image commands run in; installed already (awl never pulls), run by its ID |
| `AWL_DOCKER_PLATFORM_OK` | unset | With `AWL_SANDBOX=docker`: `1` runs an image of another architecture than this machine's (emulated, much slower) instead of refusing it |
| `AWL_SANDBOX_MEMORY` | 4096 | With `AWL_SANDBOX=docker`: MiB of memory, no swap |
| `AWL_SANDBOX_CPUS` | unset | With `AWL_SANDBOX=docker`: CPUs (`1.5`); unset: no limit |
| `AWL_SANDBOX_PIDS` | 1024 | With `AWL_SANDBOX=docker`: processes and threads at once |
| `AWL_SANDBOX_FILE_SIZE` | 1024 | With `AWL_SANDBOX=docker`: MiB a command may write to one file |
| `AWL_SANDBOX_TMP` | unset | With `AWL_SANDBOX=docker`: MiB of a `/tmp` of the container's own; unset: the host's `/tmp` |
| `AWL_VISION` | on | `0`: `read` refuses images (and scanned PDFs) instead of attaching them, for a model without vision. A server whose model list says no images, or that refuses the first image as a model without vision, turns this off until the next `/model` ([using.md](using.md)) |
| `AWL_REDACT` | on | `off`: credentials in tool output go to the model and the session file as they are, and `awl log` prints those it finds. See [safety.md](safety.md) |
| `AWL_SANDBOX_NET` | off | `on`: every command gets the host network (with `AWL_SANDBOX=docker`, Docker's bridge network) without asking. `/network on` or `off` changes it for the session from inside awl |
| `AWL_APPROVE` | off | `safe`: a command that awl knows to destroy nothing (a fetch, an install, a read, an ordinary `git push` that needs no login) runs without asking, with the network too; what can destroy or publish, what needs your git login, and what awl does not know, still asks. `/approve safe` or `off` changes it for the session. [safety.md](safety.md#safe-commands-without-a-question) has the list and the limit |
| `AWL_NETWORK` | unset | `off`: a command that asks for the network is refused without asking anyone, and `AWL_SANDBOX_NET=on` and `/network on` are ignored (CI, sandboxes) |
| `AWL_SANDBOX_WRITE` | unset | `dir:dir`: more places commands may write (the project, `/tmp` and build caches always are) |
| `AWL_SANDBOX_HOME` | unset | `path:path`: more of your home folder that commands and `read` may see, read-only (the project, toolchains and caches always are: [safety.md](safety.md#your-home-folder)) |
| `AWL_SANDBOX_HIDE` | unset | `path:path`: files and folders of the project hidden from the model: commands find a device they cannot open or an empty read-only folder there, and `read`, `write`, `edit`, `@file`, `/undo` and the AGENTS.md and skill loaders skip them, through links too. A relative path is in the project (the git root); `~` is not expanded; a name with `:` cannot be listed. Only paths in the project, and each must be there (create it first, even empty): an entry that starts with `~`, holds the project, is outside it, is not there, is past 32 paths, is a folder holding a symbolic link or a file with a second name (hard link), or is reached through a link that leads outside the project, has `..` in its target or leads on through a second link stops awl (exit 2). Your own links from before awl started are followed, and where they lead hidden too; a link made, changed or removed at a hidden path while awl runs, or a hidden path gone, stops every command. A command already running when you replace a hidden file (an editor's save) can read the new contents before awl stops it: save secrets while the agent is idle. With `AWL_SANDBOX=off` only the file tools refuse ([safety.md](safety.md#hiding-files-from-the-model)) |
| `AWL_SANDBOX_SOCKETS` | unset | `path:path`: Unix sockets of the host's that commands may still reach (every other one is hidden) |
| `AWL_MODE` | `auto` | `ask` (Supervised: approve commands and edits), `edits` (Auto-accept edits: approve commands), `auto` (Auto: approve the network), `full` (Full access: no prompts but guarded files) or `plan` (read-only); the names work too (`supervised`, `auto-accept-edits`, `full-access`). [safety.md](safety.md) has what each allows |
| `AWL_STATUS` | `model,mode,branch,net,agents,ctx` | items of the status line under the prompt, in order (one that does not fit is left out; `ctx` last stands at the right): `model`, `ctx`, `mode`, `view` (“view normal”, and the thinking view when it is not the view's own), `think` (the thinking view alone: “thinking peek”), `net` (“network on” while commands have the network), `tokens` (input ↑ and output ↓ tokens since awl started; `~` when much of it is estimated), `branch`, `dir`, `session`, `agents` (background agents running or waiting); `off` hides it |
| `AWL_WELCOME` | auto | the owl at a fresh start. `auto`: drawn above a prompt that is already in use, in a terminal that answers within 250 ms that it shows pictures (the Kitty graphics protocol: Ghostty, Kitty) and has 18 rows; elsewhere, over SSH, in tmux and with `NO_COLOR`, text alone. With `--full` a small still one sits at the right above the status line while nothing needs the room. `vector`: the same, over SSH too. (Herdr says yes in any terminal; where the owl's rows stay empty, use `text`.) `ascii`: the older owl made of characters, animated for about 1.6 s, in 28 rows by 29 columns. `text`: no owl. `off`: no owl, and the startup text is one line. Resume shows none |
| `AWL_ADVISOR` | unset | a stronger model that the `advisor` tool asks for a second opinion ([docs/advisor.md](advisor.md)) |
| `AWL_ADVISOR_URL` | awl's server | the advisor's server, in `AWL_URL`'s form; awl's own key does not go there |
| `AWL_ADVISOR_KEY` | unset | the advisor's bearer token |
| `AWL_ADVISOR_KEY_CMD` | unset | a command that prints the advisor's token |
| `AWL_ADVISOR_CMD` | unset | a headless command used as the advisor instead (`gemini -p`, `claude -p`): the prompt on stdin, the answer on stdout |
| `AWL_ADVISOR_MAX` | `3` | advisor calls per prompt |
| `AWL_MODELS` | unset | comma-separated models that Ctrl-P cycles through |
| `AWL_THINK_BUDGET` | unset | `N`: send `custom_params: {thinking_budget: N}` (SGLang started with `--enable-strict-thinking` ends reasoning after N tokens) |
| `AWL_THINK_MAX` | unset | `N`: a reply that has thought past N tokens is stopped, its reasoning so far stays in the history, and the next request asks the model to act without thinking (`enable_thinking: false`; the effort as `AWL_REASONING` says) (opt-in; cut one first think from ~16 min to ~3 min on a 33B model) |
| `AWL_THINKING` | on | `off`: every request sends `chat_template_kwargs: {enable_thinking: false}` (Nanbeige4.3, Qwen3.x templates), with the effort as usual (a template that raises on the pair: see `AWL_REASONING`); faster, less deliberate |
| `AWL_REPEAT` | on | `off`: a reply stuck repeating itself runs on to the token limit (`AWL_MAX_TOKENS`). On, a reply whose reasoning or text ends with the same block of 200 bytes or more said at least 4 times back to back, over 4 KB or more (16 KB when it is made of a unit under 200 bytes, such as one line said over and over), is stopped before any tool call it would make, kept up to the block's first copy, and the model is told to go on (a loop in the reasoning: without thinking, as after `AWL_THINK_MAX`); a third such reply in a row fails the run. A bash call is stopped once 16 KB of its arguments in a row are one block repeated exactly; a block with a line break in it (equal rows), only at 256 KB or when the command exceeds the Linux single argument limit, and a call to any other tool only at 256 KB. The entire call batch is discarded. A call that loops and is cut at the token limit is answered the same way |
| `AWL_DOUBTS` | off | `on`: awl gives the model the guesses and open questions that it wrote down and did not settle back before the run ends, and names what is left in the answer ([using.md](using.md#doubts)). On 21 benchmark tasks it solved no more than `off` and took 41% more tokens. `off`: a run may end with such questions, and the answer does not name them by itself: no `doubt` status in `todo`, no rule on it in the prompt, nothing added to an answer. `ask`, for comparison: when an `awl -p` run that changed files is about to end, awl asks the model once, in the same conversation, for the cases it noticed and left and the questions it settled by a guess, and the run goes on. The answer after that is the run's result: the last text on stdout (the earlier answer is on stderr) and the `response` of the JSON output, which then has `"doubts_asked":true`. Not asked once the run was told to wrap up, in a subagent, with `--bg` or in the TUI. A change counts when `write` or `edit` made it, or when the working directory differs from its snapshot before the first tool call. So a command's change is not seen outside that folder, in files that git ignores, in a nested repository or in a file over 16 MB. Without git, in `/` or your home folder, and where a snapshot takes too long, no command's change is seen: a run with no other change is then not asked, stderr says so, and the JSON output has `"doubts_asked":false` and the reason in `doubts_unseen`. When the model gives no whole reply to the question (an error, a reply cut off or stuck), the earlier answer stands; once it has replied, the run ends as any other |
| `AWL_KEEP_REASONING` | on | send each turn's reasoning back as `reasoning_content`, so the model sees its own plan. Qwen3-style templates re-render every tool-call turn's reasoning into the prompt, so a long run carries all of it (two thirds of each request at medium effort). `N`: only the newest N turns' reasoning goes back (the older turns are rewritten, one short re-prefill per step); `0`: none |
| `AWL_SWITCH_REASONING` | `keep` | what happens to earlier reasoning when `/model` or Ctrl-P switches models: `keep` sends it to the new model; `drop` strips `reasoning_content` from turns written before the switch (the session file keeps the text). A value other than `keep` or `drop` is exit 2. The default stays `keep` until a live switch A/B says otherwise |
| `AWL_PLAN` | off | `on`: the bash tool takes `then`, the commands the model already knows it will run next, each with a guard on the result before it (`exit`, default 0; `contains`). awl runs them after the call without another request while the guards hold, and stops at the first that does not ([using.md](using.md#planned-steps-awl_plan)). Opt-in until an A/B shows it saves tokens without losing tasks |
| `AWL_CHANGES` | off | `on`: after a command that is not read-only and not a background job, awl appends the files it created, modified or deleted, and flags ones the model had read ([using.md](using.md#command-file-changes-awl_changes)). Under `-p` the working directory is snapshotted only when this is on. `/undo` still tracks commands only in the TUI. Opt-in until an A/B shows it saves requests without losing tasks |
| `AWL_VIEW` | `normal` | how much of the work shows: `compact`, `normal`, `detailed` or `behind` ([using.md](using.md#views)). Display only; `/view` and Ctrl-O change it in a session. `awl -p` ignores it |
| `AWL_THINK_VIEW` | the view's | how much reasoning shows: `peek` (whole sentences of it live, one more every 2 s at most, folded into one `thought` row when it answers), `full` (all of it, dimmed, kept in the scrollback) or `off` (the `thought` row only). Unset: `off` in the `compact` view, `peek` in `normal`, `full` in the others. Display only; `/think` changes it in a session, and Ctrl-O with the view |
| `AWL_THINK_ROWS` | from the window | rows at most for the reasoning shown live in `peek`; unset, a sixth of the window's height, 3 to 8. `1`: one sentence at a time. `0`: the `off` view |
| `AWL_DEBUG_KEYS` | unset | file to append every raw input chunk to, escaped (`\e` = Esc): shows exactly what the terminal sends on a keypress or paste |
| `AWL_NOTIFY` | `15` | desktop notifications (`notify-send`): `off` sends none; `N`: the seconds a turn (or a background agent's run) must last before its end is notified. Only when nobody is looking: the TUI notifies a turn's end only after its terminal reported focus out; an approval question at once then, or after 30 s unanswered when the terminal sends no focus reports. A background agent notifies its question or a long run's end unless an awl TUI reported focus in |
| `AWL_COPY_SELECT` | on | `off`: text you highlight in awl's terminal is not copied to the clipboard. On (Wayland with `wl-paste`, not under tmux, screen or zellij), awl watches the PRIMARY selection with `wl-paste --primary --watch wc -c`, which hands awl only each new selection's size, and copies (OSC 52, up to 256 KiB) a selection seen after its terminal reported focus in and before focus out; with no focus report yet, or after Ctrl-Z and `fg`, nothing is copied; see [using.md](using.md) |
| `AWL_TOOL_DIR` | unset | where awl finds desktop helpers (notify-send, wl-paste, wc, xclip) before /usr/local/bin, /usr/bin, /bin; never PATH, which sandboxed commands may write |
| `AWL_TITLE` | on | `off`: leave the terminal's title alone |
| `AWL_FULL` | unset | `1` starts in full-screen mode (same as `--full`) |
| `NO_COLOR` | unset | any value drops colors ([no-color.org](https://no-color.org)); bold and layout stay |

A numeric setting that is not a whole number (`AWL_MAX_STEPS=many`) is refused at start, exit 2,
like a bad `AWL_MODE`; nothing runs. The exception is `AWL_NOTIFY`, where a value that is neither `off` nor
a whole number means 15.

## MCP servers

awl can use the tools of [Model Context Protocol](https://modelcontextprotocol.io) servers that run
on this machine (stdio). Their config is the `mcpServers` shape that Claude Desktop, Cursor and
others use, so an existing one can be pasted as it is:

    {
      "mcpServers": {
        "github": {
          "command": "npx",
          "args": ["-y", "@modelcontextprotocol/server-github"],
          "env": { "GITHUB_PERSONAL_ACCESS_TOKEN": "..." }
        },
        "fs": { "command": "/usr/local/bin/mcp-fs", "args": ["/home/me/notes"] }
      }
    }

- **Where.** `$XDG_CONFIG_HOME/awl/mcp.json`, else `~/.config/awl/mcp.json` (a relative
  `XDG_CONFIG_HOME` is ignored, here and everywhere, as its specification says). `AWL_MCP=FILE` reads
  that file instead; `AWL_MCP=off` starts nothing. A project's `.agents/mcp.json` is not read, even
  with `--trust`: its servers would run the project's code as you, outside the sandbox, and the
  model's commands can change that code between sessions (`/mcp` says so when there is one).
- **Each server**: `command` (a program name, found on `PATH`, or an absolute path), `args`, `env`
  (added to awl's environment; a `PATH` there is also where `command` is looked for), and
  `"disabled": true` to keep one without starting it; at most 256 `env` variables. A server runs in
  its config file's folder, with awl's environment less the `AWL_` variables, those that point code
  loading at a folder (`PYTHONPATH`, `NODE_OPTIONS`, `VIRTUAL_ENV`, `npm_config_*`, `UV_*`, `GIT_*`
  and others, listed in [safety.md](safety.md)) and any whose value names a place the model's
  commands can write; a `PATH` without those places; its temporary files in a folder of this run's
  own in `~/.local/state/awl/sessions`; and caches of its own in `.../sessions/mcp-cache`
  (`XDG_CACHE_HOME`, `npm_config_cache`, `UV_CACHE_DIR`, `GOMODCACHE`, and the browser caches of
  puppeteer, Cypress, Selenium and Playwright): the first `npx -y` or `uvx` downloads its package
  there once. Its `env` can set any of these. Names are 1 to 32 letters,
  digits, `-` or `_`. Up to 16 servers. A `url` server (Streamable HTTP or SSE) is skipped with a note:
  awl speaks stdio only for now.
- **Tools.** The model sees each tool as `SERVER__TOOL` (other characters become `_`, at most 64), with
  the server's description (up to 2 KB) and input schema as written. The servers' tools add at most
  32 KB to every request (about 8k tokens); tools past that, in config order and then each server's
  own order, are left out and `/mcp` says how many. A result's text parts go to the model as tool
  output (48 KB at most, the rest counted), an image part is attached as `read` attaches one, other
  parts are named.
- **When.** Servers start with awl, while it asks the model server for its models; the first request
  waits for their answers (`AWL_MCP_TIMEOUT` for initialize, as much again for the tool lists) and
  carries their tools from then on. A server that does not answer in time, exits, or sends what awl
  cannot read, or that a message to was cut off, is stopped and noted once; the rest go on; past
  0.5 s awl says which it waits for, and
  Ctrl-C goes on without them. A call that does not answer in time (lines that are not its answer do
  not count) stops the server, and the model is told; Esc or Ctrl-C stops a call
  (`notifications/cancelled`) and the server goes on. A server that is stopped or exits is not
  restarted in that session.
- **Approval.** Every call asks in every mode but Full access, plan included. With no
  terminal (`awl -p`), no server starts unless the mode is Full access. See MCP servers in
  [safety.md](safety.md).
- **Logs.** A server's stderr goes to `~/.local/state/awl/sessions/mcp-NAME.log` (appended to,
  emptied past 1 MB), never to the terminal. `/mcp` lists the servers, their state, tool counts and
  why one failed.
- **Not started**: in a subagent (the agent and advisor tools), under `AWL_NETWORK=off`, and when a
  config, a program or its `#!` interpreter is somewhere the model's commands can write (as this
  session's sandbox sees it: see [safety.md](safety.md) for a server under another project), and
  while awl's session folder is in a folder they can write (a project that is the home, a state
  folder under `/tmp`). The config is hidden from them: it holds tokens.
