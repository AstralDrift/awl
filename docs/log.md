# What awl records and how to read it

Every session is one append-only file, `~/.local/state/awl/sessions/<UTC start>-<pid>.jsonl`
(`$XDG_STATE_HOME/awl/sessions/` when that is set), mode 0600, in a folder the model's commands
cannot see. `awl log` reads them back; nothing is sent anywhere.

```
awl log                  # every project's sessions, newest first (the newest 30)
awl log yesterday        # also: today, 2026-12-11, --since 2026-12-01
awl log --here           # only sessions started in this folder
awl log -g "rm -rf"      # sessions where a prompt, reply, thought, call or output has the text
awl log 3                # one session as a timeline: a number from the list,
awl log 20261212-1614    #   the start of its name, or a file (a path with a /, or ending in .jsonl)
awl log 3 --full         # whole thoughts, arguments and outputs (long ones are folded)
awl log 3 --json | jq 'select(.type=="tool" and .status!="ok")'
awl log 3 --review       # a page: how it ended, what changed, what ran after, trouble, time, tokens
awl log 3 --calls        # one list, a row each: also --thoughts, --files, --instructions
awl log --repeats --here # what came back across this folder's sessions
awl log --approvals      # approvals across saved sessions, candidates, -p refusals
awl log --approvals DIR  # the same, from that folder of .jsonl files
```

The list shows, per session: when it started (your time zone), how long it spanned, the folder,
the model, prompts, tool calls, files written, tokens, the first prompt, and what went wrong, each
kind that happened: `[2 failed, 1 timed out, 1 refused, 1 declined, stopped mid-run]` (a background job that ended with another code than 0 is one that failed). The timeline shows each prompt, each model reply with its thinking, each tool
call with its arguments, output, status and duration, every question awl asked and the answer, and
ends with a summary (commands run and failed, refusals, approvals, network approvals, files
written, tokens) and where the time went: `time: model 2.6s (1.3s to first tokens) · tools 4.5s (4.1s waiting for you) · retry waits 3.0s · other 1.1s`. Retry waits (shown when there were some) run from a failed request's end to the next request; other is awl itself, cutting context, anything not a request, a call or a retry wait. `first tokens unknown` when a reply was recorded without `ttft_ms` (before awl kept it; an empty reply, `ttft_ms: null`, does not count), `first visible tokens` when a reply's reasoning was not streamed, and `other unknown` when a run has no end record (killed): its requests and calls count, its duration does not. A `/compact` typed between runs is in no run: its summary request (and any retry wait) shows on its own line, `outside runs: /compact summaries 3.0s`, not in model. `--json`: `model_ms`, `first_token_ms`, `tool_ms`, `approval_ms`, `retry_ms`, `other_ms`, `compact_ms` (`null` where the text says unknown). Plain text, no pager: pipe it. Colors only on a terminal, never with `NO_COLOR`.
Whatever a session holds is printed as text: a control character in it (an escape sequence in a
command's output, in a tool or model name) shows as `?` or a space and never reaches your terminal.
`--json` prints one object per session, or per event. A background agent's session is in the list
too, marked `[agent]`.

### One list, a row each

`awl log SESSION` with one of these prints rows as wide as the terminal, from 30 columns on (`COLUMNS` sets it; 80 in a pipe; under 60 a row takes two lines; `--full`: whole; `--json`: an object a row).
The number under `#` is the call's place in the session, the same in every list.

- `--calls`: when, how long (the wait for your approval left out), the tool, how it ended, the command or path. A `*`
  marks an exit code that may be only a part's: `pytest | tail` ends as `tail` does, also under `set -e` without
  `pipefail` or inside `( )`. awl reads the command roughly, and marks it when in doubt (`||`, `;`, `&`, `!`, `$(…)`,
  `find -exec`, `bash -c '…'`). `exit 0?`: awl cannot read the command, so a failure may be hidden in it: `eval`, `source`,
  a command or script text in a variable, text with several commands given to a program awl does not know
  (`flock f -c 'a; b'`). A script's or program's own exit code (`bash a.sh`) is taken as it is. `job exit 3`: a background
  job's end, from awl's own record; 129, 130, 137 and 143 are a job that a signal ended (`kill`): stopped, not failed. `no end`: a background job whose end is not recorded (all of them, before awl kept
  that record). `no result`: nothing says how the call ended, or whether
  it ran: awl was stopped before it, while it ran, or while it waited for your yes.
- `--thoughts`: the model's thinking, its first words; `--full` prints all of it. `~` is an estimate (4 bytes a token).
- `--files`: the files `write` and `edit` changed, how often, first and last. A command's changes are not listed by
  name: with git trees recorded (below) awl says around how many commands files changed, and what was compared; what a command
  changed elsewhere is not known.
  `1?`: a write or edit with no result recorded, so the file may have changed.
- `--instructions`: each system prompt file, `AGENTS.md`, `GEMINI.md` and skills folder awl looked at when it
  started: `sent`, or `left out` and why (the folder is not trusted; over the 24 KB limit for all of them, which leaves
  a file out whole; cannot be read; commands can write it; a setting). `(changed since)`: the file on disk is not
  the text that was sent (only an ordinary file is read for this, and awl waits for none). `unknown`: the record is
  damaged. Then the model's own reads and commands that name such a file. Sent is not followed: awl
  does not judge that.

### A review of one session

`awl log SESSION --review` is a page of about 30 rows, from the records alone. It never says that the work is right.
In a pipe it is plain text, ready to paste.

The first lines answer the quick questions. Each stands on a record; where that is missing, the line says so or is not there:

| Line | The record that proves it | When it is missing |
|---|---|---|
| `Ended` | the last run's `end` | awl was stopped or still runs: `no end recorded`. A damaged line after the last `end`: `not known`. A session from before records: `not recorded`. An earlier run with no `end`: the time worked is `at least` |
| `Failed last` | for each command (the same text), the `tool` record of its last run, or the `job` record of the background job it became | the last run ended with 0 or has no recorded end: the command is not named here, only counted under `Failed` |
| `Files changed` | `write` and `edit` calls with status `ok`; git trees that differ around a command | always, for commands, subagents, other tools and your own commands: `what ... changed is not known`. Trees that differ say that files changed *while* the command ran: you or a background job may have done it. A write with no result `may have changed` its file |
| `Ran after that` | the order of the calls and their status, after the last change known or your last `/undo` | a change with no result, or a damaged line: `not known`. A call with no result, or a background job, may have changed files since: counted |
| `Failed` | the status and exit code of every command | `none` only when each is known to have ended with 0 and no line is damaged, else `none known`. No result: `may or may not have run`. Counted apart: no end recorded, timed out, stopped, `not known`, ok only by the last part, other calls that failed |
| `Not shown` | the records of subagents, other tools, `!` commands, a rewind, damaged lines | a full-screen session of awl 0.5.1 or older has no record of `/undo` or `!` after the last prompt: the line says so |
| `Work`, `Tokens` | `prompt`, `tool` and `request` records | a stopped run, a damaged line, replies or token counts with no record: `at least`. No records at all: requests and tokens are not there |

`Files changed` says when you took changes back with `/undo`. Then, each only when there is something to show (instructions always):

- **Files changed.** For each file, the commands after its last change, and the last one that names the file, if one does. awl
  cannot know whether a command checks a file. `N last part`: the exit code may be only a part's
  (the `*` of `--calls`). Where git trees were recorded, `same files` means that the files compared
  were as after the last command when this one started, `older files` that they were not; nothing is said when a file was written after the last
  command. Files that git ignores, in a nested
  repository, over 16 MB, or outside the folder are not in a tree. Without trees "after" is the order
  of the calls, and the first lines say that what the commands changed is not known.
- **Instructions**, as `--instructions`.
- **Trouble**: commands that failed, timed out, were stopped or have no end recorded, and other calls that failed, the last of each named; the first
  call with no result; earlier runs with no end; reads that gave the same text again (while the
  model still had the first); a call that failed again with the same arguments, exit code and output (only times, as in `0.31s`, may
  differ);
  failed requests, context cuts, calls that did not run. Repeated is not always wasted: a test run again after a fix is
  good work.
- **Time and tokens**: where the time went, the slowest calls, and the tool outputs that cost most by being sent
  again: each request holds every earlier output, so an output of 5k tokens followed by 20 requests costs about 95k more.
  It is counted from the output's size (4 bytes a token) and the replies until the context was next cut: about, not
  exact. Cached tokens, which cost less, are shown beside the total.

### Across sessions

`awl log --repeats [DIR]` (with `--here`, a day, `--since`, `-n`) counts over sessions, five rows each: programs and Python
modules that were missing (as the shell or Python said so), commands that failed more than once, files read more than once,
the slowest commands. A suggestion follows only where the counts speak for one, the strongest fix first: a program missing in
two sessions belongs in the project's setup, a command that failed three times over two sessions in a hook or CI if it is a
check, a file of 16 KB or more read whole three times is worth splitting, a command of 30 s run three times wants a faster target.

`awl log --approvals [DIR]` reads every session in the usual folder, or in `DIR`.
`--here`, a day, `--since` and `-n` still narrow which files it opens.
It prints three sections.

1. **approvals.** Each `approval` record pairs with the tool call that follows it.
   Command calls group by prefix.
   The prefix is the same first word or two the TUI offers for `p`.
   File and guarded calls group by path pattern (`lib/a.zig` becomes `lib/*.zig`).
   Network calls group by host.
   Each group shows the count, the yes and no totals, and the median wait.
   Yes is `yes`, `always` or `prefix`.
   The header is the wait summed over those records.
2. **candidates.** A command prefix approved at least twice and never declined.
   A prefix allowed with `p` lasts one session.
   This list is the evidence for or against a saved per-project prefix list.
3. **`-p` refusals.** In a session whose `ui` is `print`, each call refused with `by`
   `no_terminal`, `mode`, `sandbox` or `env`, and the next call the model made.
   A refusal the model worked around stands out.
   The same "what followed" is what a desire-path report looks for.

The file holds two kinds of lines. **Messages** are the conversation as the model gets it (user,
assistant with its `reasoning_content` and `tool_calls`, tool results), unchanged since before
records. **Records** are what awl knows about them: lines `{"awl":"<kind>","t":"<UTC time, ms>",…}`,
written as each thing happens, one write each (a crash loses at most the line being written).
Records are never sent to the model. When the file cannot be made or written (no permission, a full
disk), awl goes on and says once that the conversation is not being saved; a line the disk cut is
closed before the next one, and a record too long for its 64 KB buffer is left out, never cut.

| Record | Written | Fields |
|---|---|---|
| `start` | when a process creates, resumes or rewinds the file | `how` (new, resume, rewind), `version`, `commit`, `pid`, `ui` (tui, print, bg), `endpoint` (scheme and host; no path, query or key), `model`, `profile`, `mode`, `sandbox` (on, off, missing), `network` (ask, on, off), `context`, `window`, `system_bytes`, `elide`, `reset_at`, `git_branch`, `git_commit` (the project's, in a repository), `instructions` (last; what the process gave the model or left out, up to 24 KB of it: objects with `as` (system, append, agents, skills), `file` (empty: built in), `bytes`, `state` (sent, out), then `why` for one left out, `hash` of the text of a file that was sent, and for a skills folder `found`, `listed` and `names`, the first 40) |
| `prompt` | before a user message | `by`: user, steer (typed while the agent worked) or awl (a note awl wrote: a cut-off reply, the step limit, a summary) |
| `request` | per model request, each retry included; before the assistant message it produced | `ms`, `ttft_ms` (until the first thinking, text or call arrived: connecting, the server's queue and reading the prompt; `null` when none did), `last_ms` (until the last one), `model` (the one asked, so `/model` shows), `in`, `out`, `cached` (tokens, as the server counted; `estimated: true` when it sent none), `reasoning_tokens` (of `out`, when the server counts it; `reasoning_hidden: true` when less than a byte a token was streamed), `purpose` (summary, report), `error`, `http`, `detail` when it failed |
| `tool` | before a tool result | `ms` (the wait for an approval included), `tool`, `status`, `exit` (bash), `job`, `net: true` (ran with the network), `early` (an agent call started with the agent calls before it: ms from its start to its turn, so it ran `early` + `ms` if it had not ended by then, at most `early` otherwise), `then` (an `AWL_PLAN` step of the bash call before it: its number from 1; it made no request of its own, and its record follows its call's result, which holds its output: `awl log` shows it inside that result, and counts it in its totals as a call of its own; in `--json` it is a `tool` event with empty `arguments` and `output`), `by`, `tree_before`, `tree_after` (bash: the project's files as git tree ids of awl's own repository, where awl took them: in the full-screen interface for `/undo`, elsewhere with `AWL_CHANGES=on`) |
| `approval` | when a question is answered | `for` (command, file, guarded, network, mcp), `answer` (yes, no, always, prefix, stop), `prefix`, `ms` (the wait), `by` |
| `mode` | when the mode changes | `mode` (the `AWL_MODE` value: `ask`, `edits`, `auto`, `full`, `plan`), `by` (user for `/mode` or Shift-Tab, approval for "all from now on") |
| `network` | when `/network` turns the host network on or off for commands | `network` (on, off), `by` (user) |
| `model` | when `/model` or Ctrl-P switches models | `from`, `to`, `step` (model replies so far, so a run can be split at the switch) |
| `retry` | when a reply had no text and no tool call and the same request goes again | `reason` (empty), `n` (1 or 2: the count in a row; a third empty reply writes none and the run fails) |
| `job` | when awl sees that a background job or agent ended | `job` (its number), `agent: true` for an agent, `end` (exited, stopped), `exit` (an agent: 0 done, 1 failed) |
| `undo` | when `/undo` put files back | `files` (how many) |
| `shell` | when your own `!` command ended | `ms`, `ok`. Never the command: it may hold a password. awl writes its text and output only with your next prompt, which the model gets |
| `context` | when context is cut | `action` (elide, reset, summary), `outputs` or `dropped`, `tokens` left |
| `end` | when a run ends | `outcome` (done, cancelled, failed, max_steps, deadline, budget), `ms`, `error` |

`status` is one of: `ok`; `failed` (bash: `exit` ≠ 0); `timeout` (with `job` when the command goes on
in the background); `background` (started as a job); `interrupted`; `refused` (not run: `by` says
whether the sandbox, the mode, a setting such as `AWL_NETWORK=off`, or having no terminal to ask in
decided); `declined` (the user said no); `invalid` (bad arguments); `unknown` (no such tool);
`skipped` (not run: you stopped the run at its question, or at an earlier call); `cut` (the reply ended inside the call). `by` on a call
that ran says who let it: `user` (asked, yes), `mode` (auto), `prefix` (a prefix allowed earlier).

**Stopped mid-run.** An `end` record is written when a run returns, Ctrl-C included. When awl
itself is stopped during a run (killed, its terminal closed, the machine off) there is none, and
the call it was running has no result. `awl log` shows each such call as `NO RESULT` (in `--json`:
`"status":"unfinished"`, `"t":null`), says `no end recorded for this run` where the run breaks off,
and marks the session `stopped mid-run` in the list. A session that is still running reads the same.
`awl -c` (or `-r`) on such a session gives each of those calls a result saying awl was stopped and
the call may have run in part, in the request only, and says how many; a tool result that answers
no open call (one written late by another awl) is left out of the request. The file is unchanged.
Each awl holds a lock on the session file it writes, so resuming one that another awl still runs
is refused, with the pid of the awl that holds it (from the kernel's lock table, btrfs
included; left out if it cannot be found). If that awl is gone and a process it left
still holds the file, the note says so. A command awl started keeps no copy of the lock, even one
that outlives a killed awl. `/resume` on the conversation already open reloads it.

**Redacted.** Tool results are written after credentials in them are replaced with `[REDACTED]`
([safety.md](safety.md)); records pass through the same filter. The endpoint's scheme and host are
recorded; its path, its query and the key never, also when a server's error text quotes the key.
Your prompts, the model's replies and the commands it wrote are saved as they are: a key typed into
one is in the file. `awl log` withholds the known shapes from everything it prints, sessions from
before redaction included (`AWL_REDACT=off` shows them); a password or a URL with credentials has no
such shape and is shown.

**Not recorded.** The model's thinking when `AWL_KEEP_REASONING=0` or when the reply was cut at
the token limit (awl does not keep it in the message then, and there is no record for it); moving
a refused file to `.awl-refused` and withholding a credential from a command (each is a sentence
in the tool result, not a field); the system prompt's text (only its size, and which files went into it); a reply
that was interrupted or failed mid-stream (its `request` record remains, its partial text does
not); which files a command changed (only `write` and `edit` name theirs; the trees say whether the files in them changed while it ran, and awl prunes the trees themselves); the end of a background
job that still ran when awl ended, or when you opened another session; the fresh-context note awl sends after a reset (it is derived from the file); keys
you pressed, `/commands` other than `/mode`, `/network`, `/model` and `/undo`, and anything shown only on screen.

**Sessions from before records** (and ones written by other tools in the same format) still list,
show and resume: times read `--:--:--`, tokens `-`, and a call's status is read off its result
where the result's own wording settles it (`[exit N]`, `not run: …`, `The user declined…`).

**Retention.** Nothing is deleted: remove files under the sessions folder yourself
(`<name>.jsonl` and its `<name>.*` companions).

The line format, for programs that read session files: [embedding.md](embedding.md#the-session-file).

## ATIF

`python3 arena/atif.py SESSION.jsonl` writes one ATIF-v1.7 trajectory for that session:
agent `awl` (version, commit, model, tool schemas), user and agent steps, tool calls matched to
results by the first unused message with the same id, per-step token metrics, and awl records ATIF
has no field for in `extra`. Subagent sessions beside it are embedded. The converter is not in the
awl binary: the release size budget has little room, and Harbor converts on the host after a trial.
The Harbor adapter writes `trajectory.json` into the trial logs.
