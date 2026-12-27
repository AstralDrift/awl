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
awl log 3 --review       # a page: what the session file records, in order
awl log 3 --calls        # one part of it: also --files, --instructions; --thoughts
awl log 3 --doubts       # questions the model wrote down, and if its answer names them
awl log --approvals      # approvals across saved sessions, candidates, -p refusals
awl log --approvals DIR  # the same, from that folder of .jsonl files
```

The list shows, per session: when it started (your time zone), how long it spanned, the folder,
the model, prompts, tool calls, files written, tokens, the first prompt, and what went wrong, each
kind that happened: `[2 failed, 1 timed out, 1 refused, 1 declined, stopped mid-run]` (a background job that ended with another code than 0 is one that failed). The timeline shows each prompt, each model reply with its thinking, each tool
call with its arguments, output, status and duration, every question awl asked and the answer, and
ends with a summary (commands run and failed, refusals, your own approvals, network approvals, apart from them what `/approve safe` ran, files
written, tokens) and where the time went: `time: model 2.6s (1.3s to first tokens) · tools 4.5s (4.1s waiting for you) · retry waits 3.0s · other 1.1s`. Retry waits (shown when there were some) run from a failed request's end to the next request; other is awl itself, cutting context, anything not a request, a call or a retry wait. `first tokens unknown` when a reply was recorded without `ttft_ms` (before awl kept it; an empty reply, `ttft_ms: null`, does not count), `first visible tokens` when a reply's reasoning was not streamed, and `other unknown` when a run has no end record (killed): its requests and calls count, its duration does not. A `/compact` typed between runs is in no run: its summary request (and any retry wait) shows on its own line, `outside runs: /compact summaries 3.0s`, not in model. `--json`: `model_ms`, `first_token_ms`, `tool_ms`, `approval_ms`, `retry_ms`, `other_ms`, `compact_ms` (`null` where the text says unknown). Plain text, no pager: pipe it. Colors only on a terminal, never with `NO_COLOR`.
Whatever a session holds is printed as text: a control character in it (an escape sequence in a
command's output, in a tool or model name) shows as `?` or a space and never reaches your terminal.
`--json` prints one object per session, or per event. A background agent's session is in the list
too, marked `[agent]`, and a subagent's, marked `[sub]`.

### A review of one session

`awl log SESSION --review` answers "what did my agent do?". The page shows what the session file records, in the order it
was recorded, with the record's own words. It works nothing out: not whether the work is right, not what a command
changed, not what a missing record would have said. In a pipe it is plain text, ready to paste.

```
Folder          /home/you/calc
Model           qwen3-coder
First record    2026-12-23 16:29:20 UTC, start
Last record     2026-12-23 16:30:02 UTC, end: done
Prompts         1
Model requests  4, 31.0s
Tool calls      5, 9.4s
Tokens          41.2k in (38.0k cached), 1.1k out

time      ! call   took  tool    result             what
16:29:20                 start   new                awl 0.6.1 in /home/you/calc
16:29:20                 prompt  user               add() gives wrong results, fix it
16:29:26  !    1  409ms  bash    exit 1             python3 -m unittest -q
16:29:34       2    1ms  edit    ok                 calc.py
16:29:35  !    3    0ms  write   refused by sandbox /etc/calc.conf
16:29:41  !    4   5.0s  bash    timed out, job 1   python3 slow_check.py
16:29:52       5   4.0s  bash    exit 0             python3 -m unittest -q 2>&1 | tail -3
16:30:01                 job 1   exit 0
16:30:02          41.2s  end     done
!  recorded as anything but ok, exit 0, done or background    ?  not recorded

Paths that write and edit wrote, and the calls that did
  /home/you/calc/calc.py  #2
  Commands, subagents, other tools and you can change files too: which ones is not recorded.
```

`Instructions given to the model` and `Not in the record` follow. Everything the page can say, and the record it comes from:

| On the page | The record |
|---|---|
| `Folder` | `cwd` of the file's first line |
| `Model` | each `model` that a `start` or `request` record names, once; without one, the first line's |
| `First record`, `Last record` | the first and the last record that can be read: its `t` and its kind; `outcome` when it is an `end` |
| `Prompts` | how many `prompt` rows the list has |
| `Model requests` | how many `request` records, failed ones too; their `ms` added up |
| `Tool calls` | how many numbered rows the list has; the `ms` of the `tool` records added up |
| `Your answers` | how many `approval` records; their `ms` added up (a call's own `ms` has the wait in it) |
| `Tokens` | `in`, `cached` and `out` of the `request` records added up. `some of it estimated by awl`: one has `estimated` |
| `none recorded`, `none`, `no call recorded`, `no thought recorded` | nothing of the kind is in the file |
| `start`: `new`, `resume`, `rewind` | a `start` record: `how`; `awl` its `version`, `in` its `cwd` (awl 0.6.0 and older do not keep it) |
| `prompt`: `user`, `steer`, `parent` | a `prompt` record: `by`; `parent`: the agent that started this subagent wrote the prompt (awl 0.7.0 and older recorded `user` for it); the text is the message after it, without the lines awl put before what you typed (`note_lines`; in a file of awl 0.6.0 or older, without a note awl is known to write, where its end is certain: else the note stays). awl's own notes (`by` awl) are left out. `(its text is not in the file)`: no message follows the record |
| a numbered row | a call in the model's reply: tool and command, path, URL or prompt as the model gave them. `(the call is not in the file)`: a result is there, the reply that asked for it is not. `AWL_PLAN step 2`: a `tool` record with `then` |
| `exit 3` | that call's `tool` record: `status` ok or failed, with an `exit` |
| `ok`, `failed`, `background`, `interrupted`, `refused by sandbox`, `declined`, `invalid`, `skipped`, `timed out`, `unknown tool`, `cut` | its `status` (`timeout` and `unknown` in words); `by` when it was refused |
| `, network` | its `net`: it ran with the network |
| `, job 1` | its `job`: the command or agent, or what it left running (`exit 0, job 1`: `cmd &`), went on in the background under this number |
| `not recorded` | no `tool` record with a `status` for this call (or no `by`, for a prompt): awl was stopped before it, or is from before records |
| `(which call: not recorded)` | a `tool` record without the result, and without its call's `id` (awl 0.6.0 and older) or without the reply that made the call |
| `job 1`, `agent 1`: `exit 0`, `stopped` | a `job` record, written when awl saw the end: `exit`, else `end`. For an agent 0 is done, 1 failed |
| `undo`: `files 2`, `files put back by /undo or /rewind` | an `undo` record: `files` |
| `network`: `on`, `off`, `for every command, by user` | a `network` record (`/network`): `network`, `by` |
| `!`: `ok`, `failed`, `a command of yours: its text is not recorded` | a `shell` record: `ok` |
| `request`: `error` | a `request` record with an `error`: that, `http`, `detail` |
| `end`: `done`, `cancelled`, … | an `end` record: `outcome`, `error` |
| `took` | the record's `ms` (of a call: the wait for your answer included) |
| `--:--:--` | the row has no record, so no time |
| `!  recorded as anything but ok, exit 0, done or background    ?  not recorded` | the marks repeat the result beside them (a start, a prompt that is recorded and an undo have none); `!` is red on a terminal |
| `Paths that write and edit wrote, and the calls that did` | the calls to `write` and `edit` whose `status` is ok. `#4?`: how call 4 ended is not recorded |
| a path | as the tool was given it, after the `cwd` of the `start` record before it; `//` and `/./` are closed up, `..` is not (a link may be on the way), so two rows can be one file. `(as given: its folder is not recorded)`: that `start` has no `cwd` and is not the one that made the file, or a line since then cannot be read |
| `Commands, subagents, other tools and you can change files too: which ones is not recorded.` | the format has no record of it |
| `Instructions given to the model` | `instructions` of each `start` record: `state`, `bytes`, `file` (`(built in)`: empty), `as`, `why`, `found`, `listed`. `the same as at the start before`: the two are equal. `not recorded`: awl 0.6.0 or older |
| `Not in the record` | what the format has no record of: |
| | `which part of a command failed, in a pipe or a list of commands: there is one exit code` |
| | `how a background job ended, when awl did not see its end` |
| | `what a command left running with none of its output open to awl (`cmd >log 2>&1 &`)` |
| | `what a subagent did, and its tokens: it has a session of its own` |
| | `whether the model followed an instruction, and whether the work is right` |
| | a `start` record has no `instructions`, or there is none: `of an awl that did not keep them: instructions, /undo, ! commands, the end of background jobs` |
| `this record cannot be read`, `its time cannot be read`, a `?` for a number | the field is there and is not what awl writes, or is missing |
| `lines of the file that cannot be read: 2` | lines that are not whole JSON objects, or are neither a record nor a message |

The list has the prompts, the calls and what ended. Approvals, mode and model switches, context cuts and the model's words
are in `awl log SESSION`. A line that is gone from the file without a trace cannot be noticed by awl: the page then stands on the
records that are left.

`--calls` is the numbered rows and the jobs alone, `--files` the paths, `--instructions` the instructions, `--thoughts` the model's thinking, a row
each (`tokens`: `reasoning_tokens` of its `request` record, `-` when it has none). Rows are as wide as the terminal (`COLUMNS` sets it, 30 to 400; 80 in a pipe) and end
with `…` when cut; a path keeps its end (`…/src/a.zig`). Under 72 columns a call takes two lines, under 60 up to three, and so does one whose long tool name leaves no room for the rest; `--full` cuts nothing. `--json`: the same facts, an object a line, by `type`: `session`, `start`,
`prompt`, `call`, `record`, `job`, `undo`, `network`, `shell`, `request`, `end`, `file`, `instruction`, `thought`, `doubt`, `doubt_closed`, `doubts_not_shown`, `not_in_the_record`, `unreadable`.

`tests/log_oracle.py` reads made and damaged sessions a second time, by this table, and wants the same page line for line.

### What the model doubted

`awl log SESSION --doubts` lists the sentences in which the model guessed or left a question open while it worked
([using.md](using.md#doubts)), run by run, and looks whether the run's last answer names each. It makes no request and reads
sessions of any awl, so it also shows what a finished run got wrong and knew about.

```
time      answer    place  the model's words
16:29:31  left out      1  Blank lines are left out. A line with only spaces is unlikely to come up.
16:29:48  named            I'll assume the input is UTF-8.
```

`left out` does not say that the work is wrong, nor that nobody checked: look at the calls after that time. `no answer`: the run
ended without one. A run holds 1024 at most; `more of that run, not shown` counts the others. What is said again in nearly the same
words is one row, at its first time. `--full` shows a row whole: 320 bytes at most, cut around the words that guess.

`place` is the doubt's rank at the answer that awl gave back, else at the run's last answer, else at its end. With `AWL_DOUBTS=on`
awl gives them back in this order: five or fewer to be settled, more to be sorted into questions first ([using.md](using.md#doubts)). A doubt that this answer
names, or that came after it, has no place. A place does not say that awl asked: it does not in a run that changed nothing.

The questions that the model sorted its doubts into are rows of their own, after the doubts: `question: …`, in `--json` with the
type `question`. What became of each is in the run's `end` record.

With `--json` each is a line: `{"type":"doubt","t":…,"run":1,"answer":"left out","place":1,"text":…}`, `place` left out for one that has none, `run` counting the runs of the session from
1, and `{"type":"doubts_not_shown","run":1,"n":…}` where there were more. A doubt that the model put on its checklist itself is in the
run's `end` record, not here.

Below a run's rows stands each doubt that the model closed with a command that failed, had not ended or whose result is not known:
`closed with exit 1: ` and the model's closing line (`--json`: `{"type":"doubt_closed","run":1,"evidence":"exit 1","said":…,"text":…}`).
That is no fault by itself: a test of a refusal, or `grep` that finds none, ends with 1 as it should.

`unknown (pipe, exit 0)` is a command with a pipe anywhere in it. The exit code of a pipe is that of its last command only, so
`make test | tail` ends with 0 when a test failed, and `make test | grep FAIL` with 1 when none did: read the output. That holds after
`set -o pipefail` too, which awl does not read. A `|` in quotes counts when awl sees a shell that may run it (`bash -c`, `ssh`, `eval`,
`$(…)`), not with other programs (`su root -c`); a pipe in a script file is not seen.

When the closing line has only a part of the lines that ran (`make test` for `cd a && make test`), each different line with those words
counts by its last run, and one that did not end with 0, or has a pipe, comes before those that did.
Of several commands that the closing line names, one that ended with 0 and has no pipe is enough, unless the line has only words from inside
it (`modes` for `cat modes`). A file that a tool opened or changed is no command: beside a command it neither passes nor hides a failure, and a line that
names only the file has no `evidence`.

### Across sessions

`awl log --approvals [DIR]` reads every session in the usual folder, or in `DIR`.
`--here`, a day, `--since`, `-g` and `-n` still narrow which files it opens.
`--json` prints one object per line, by `type`: `approvals` (the totals), then each `group`, `candidate` and `refusal`.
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

**A fork** (`/fork`, `f` in the agents view) is a file of its own: the first line of the original with
`"fork"` (the original's file name) and `"fork_lines"` (how many lines the original had, the first among them) before `"cwd"`,
then those lines as they were, then what the fork adds, from a `start` record (`resume`) on. The name `… (fork)` is in
`<name>.title`. An older awl opens it as any other session. The list marks a fork `[fork]`, and counts and times only
what came after the copied lines, so a request and its tokens count once, in the original; so do the totals
of `awl log FORK`, which shows the copied lines too and says how many they are, and `--approvals`. `--json` has `fork`,
the original's name. `--review` counts all that is in the file.

The file holds two kinds of lines. **Messages** are the conversation as the model gets it (user,
assistant with its `reasoning_content` and `tool_calls`, tool results), unchanged since before
records. **Records** are what awl knows about them: lines `{"awl":"<kind>","t":"<UTC time, ms>",…}`,
written as each thing happens, one write each (a crash loses at most the line being written).
Records are never sent to the model. When the file cannot be made or written (no permission, a full
disk), awl goes on and says once that the conversation is not being saved; lines a full disk does
not take wait in memory and are written, in their place, once there is room. Lines that still wait when the conversation ends
(`/clear`, `/new`, another session opened, awl itself ends) are tried once more, then lost. A record too long for its 64 KB buffer is left out, never cut; only `typed` may be longer.

| Record | Written | Fields |
|---|---|---|
| `start` | when a process creates, resumes or rewinds the file | `how` (new, resume, rewind), `version`, `commit`, `pid`, `ui` (tui, print, bg, sub), `endpoint` (scheme and host; no path, query or key), `cwd` (the folder this process runs in: `awl -r` may open the file from another), `model`, `profile`, `mode`, `sandbox` (on, off, missing), `network` (ask, on, off), `window`, `system_bytes`, `elide`, `reset_at`, `git_branch`, `git_commit` (the project's, in a repository), `instructions` (last; what the process gave the model or left out, up to 24 KB of it: objects with `as` (system, append, agents, skills), `file` (empty: built in), `bytes`, `state` (sent, out), then `why` for one left out, `hash` of the text of a file that was sent, and for a skills folder `found`, `listed` and `names`, the first 40) |
| `prompt` | before a user message | `by`: user, steer (typed while the agent worked), parent (a subagent's, from the agent that started it) or awl (a note awl wrote: a cut-off reply, the step limit, a summary); `note_lines`: how many lines at the start of the message are awl's (what you did with `/undo`, `/mode` or `!`, a background job that ended), 0 when none |
| `typed` | after a user message sent from the terminal interface | `typed`: the prompt as you typed and pasted it, for a rewind ([embedding.md](embedding.md)) |
| `request` | per model request, each retry included; before the assistant message it produced | `ms`, `ttft_ms` (until the first thinking, text or call arrived: connecting, the server's queue and reading the prompt; `null` when none did), `last_ms` (until the last one), `model` (the one asked, so `/model` shows), `in`, `out`, `cached` (tokens, as the server counted; `estimated: true` when it sent none), `reasoning_tokens` (of `out`, when the server counts it; `reasoning_hidden: true` when less than a byte a token was streamed), `purpose` (summary, report), `error`, `http`, `detail` when it failed |
| `tool` | before a tool result | `ms` (the wait for an approval included), `tool`, `id` (the `tool_call_id` of its result; left out over 256 bytes), `status`, `exit` (bash), `job`, `net: true` (ran with the network), `early` (an agent call started with the agent calls before it: ms from its start to its turn, so it ran `early` + `ms` if it had not ended by then, at most `early` otherwise), `then` (an `AWL_PLAN` step of the bash call before it: its number from 1; it made no request of its own, and its record follows its call's result, which holds its output: `awl log` shows it inside that result, and counts it in its totals as a call of its own; in `--json` it is a `tool` event with empty `arguments` and `output`), `by`, `tree_before`, `tree_after` (bash: the project's files as git tree ids of awl's own repository, where awl took them: in the full-screen interface for `/undo`, elsewhere with `AWL_CHANGES=on`) |
| `approval` | when a question is answered | `for` (command, file, guarded, network, mcp), `answer` (yes, no, always, prefix, stop), `prefix`, `ms` (the wait), `by` |
| `mode` | when the mode changes | `mode` (the `AWL_MODE` value: `ask`, `edits`, `auto`, `full`, `plan`), `by` (user for `/mode` or Shift-Tab, approval for "all from now on") |
| `network` | when `/network` turns the host network on or off for commands | `network` (on, off), `by` (user) |
| `model` | when `/model` or Ctrl-P switches models | `from`, `to`, `step` (model replies so far, so a run can be split at the switch) |
| `effort` | when `/effort` changes the session's effort | `from`, `to` (empty: the default, from `--effort`, `AWL_REASONING` or the profile), `step` (model replies so far) |
| `retry` | when a reply had no text and no tool call (and no background job ended while awl waited for one) and the same request goes again | `reason` (empty), `n` (1 or 2: the count in a row; a third empty reply writes none and the run fails) |
| `job` | when awl sees that a background job or agent ended | `job` (its number), `agent: true` for an agent, `end` (exited, stopped), `exit` (an agent: 0 done, 1 failed) |
| `undo` | when `/undo`, or `/rewind` with files, put files back | `files` (how many) |
| `shell` | when your own `!` command ended | `ms`, `ok`. Never the command: it may hold a password. awl writes its text and output only with your next prompt, which the model gets |
| `context` | when context is cut | `action` (elide, reset, summary), `outputs` or `dropped`, `tokens` left |
| `end` | when a run ends | `outcome` (done, cancelled, failed, max_steps, deadline, budget), `ms`, `error`; with doubts `doubts_settled`, `doubts_guessed`, `doubts_open`, `changed_late`, the finished files that were different after the doubts were settled (not after Ctrl-C in the interactive UI, and as many as fit in 16 KB), `added`, what awl added to the answer, and `doubts`, a list: `text`, `found` (`read` in the model's words, `listed` by the model, or a `question` it sorted others under), `end` (`sorted` under a question, which is in `said`, `dropped` for the reason in `said`, `done`, `guess`, `named` in the answer, `open`), `said` (the model's closing line), `evidence` (how the command it names ended when it last ran: `exit 1`; `timeout`, `background`, `interrupted` or `failed` when it has no exit code; `unknown (pipe, exit 0)` for one with a pipe, whatever the code; `unknown` for one from before `awl -c`, or with over 4096 such commands after it. Left out when the doubt was not closed as `done`, when a command it names has no pipe and ended with 0 (see [above](#what-the-model-doubted)), when it names only files that a tool opened or changed or the task's words, and once a run's commands and paths fill 4 MB: so no `evidence` does not say that a check passed); `doubts_left_out`, how many more there were than the record holds |

`status` is one of: `ok`; `failed` (bash: `exit` ≠ 0); `timeout` (with `job` when the command goes on
in the background); `background` (started as a job); `interrupted`; `refused` (not run: `by` says
whether the sandbox, the mode, a setting such as `AWL_NETWORK=off`, or having no terminal to ask in
decided); `declined` (the user said no); `invalid` (bad arguments); `unknown` (no such tool);
`skipped` (not run: you stopped the run at its question, or at an earlier call); `cut` (the reply ended inside the call). `by` on a call
that ran says who let it: `user` (asked, yes), `mode` (auto), `prefix` (a prefix allowed earlier), `safe` (`/approve safe` or `AWL_APPROVE=safe`: nobody was asked).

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
job that still ran when awl ended (one that ends after you opened another session is in the file of its own conversation, after `/rewind` in the one that has its call); the fresh-context note awl sends after a reset (it is derived from the file); keys
you pressed, `/commands` other than `/mode`, `/network`, `/model`, `/effort` and `/undo`, and anything shown only on screen.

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
