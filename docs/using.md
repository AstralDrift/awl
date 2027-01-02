# Using awl

Everything the TUI does. `/help` inside awl shows the keys and commands.

The model gets seven tools: read, write, edit (one change or an `edits` list, all or nothing),
bash (with background jobs; a command still running at its timeout becomes one instead of being
killed), fetch (a URL as text, saved to a file under /tmp, as much of it as came in two minutes; the same network rules as bash), todo
(a checklist that survives context trimming) and agent (a subagent, below). In the terminal UI it also gets
propose_plan (to ask you to approve a plan; [Plan mode](#plan-mode)) and question (to let you choose; [Questions](#questions)). Some set-ups add more: agy when
Antigravity's agy CLI is installed ([agy.md](agy.md)), quota when a model account is set up ([quota.md](quota.md)), advisor
when you name one ([advisor.md](advisor.md)), and the tools of your MCP servers ([settings.md](settings.md#mcp-servers)). There is no search tool: the model
searches with grep, rg or find through bash. awl itself is one static binary with no libc, with
its own TLS and DNS; `zig build check` holds it to a 3 ms start and 8 MB of memory (measured
on 2026-12-28: 0.2 ms, 2.7 MB idle and 4.5 MB peak over 50 turns, without the commands it runs;
the program is 3.6 MB for x86_64).

When a normal reply ends the run, awl reports how many items remain open on the
last checklist the model set during that run. A headless run also warns if it
finished waiting with background work still running. These notices use no extra
model calls and leave the answer and exit status unchanged.

## Keys

| Key | What it does |
|---|---|
| Enter | send; while the model works, queue a message for its next step |
| Shift-Enter, Alt-Enter, Ctrl-J | new line. Shift-Enter needs a terminal that tells it from Enter: Ghostty, Kitty, foot, Alacritty, WezTerm and xterm do when awl asks; tmux with `set -s extended-keys on`. Elsewhere it is Enter |
| ↑ ↓, Ctrl-R | earlier prompts; Ctrl-R finds those containing what you typed; ↓ past the newest, or after Ctrl-R, brings back what you were writing |
| Tab | complete; after `/` or `@`, pick a command or a file; beside a [long paste](paste.md#a-long-paste-is-one-item), open it, and in its text close it again |
| Shift-Tab | next mode: Supervised → Auto-accept edits → Auto → Plan → Supervised (never Full access: `/mode full`; from it, Supervised); works while the model works too; the status line shows it, or a note where that line does not (in a picker: the item above) |
| Esc, Ctrl-C | stop the turn; what you typed or queued comes back |
| Ctrl-C, Ctrl-D | Ctrl-C clears the line, twice quits; Ctrl-D quits |
| Esc Esc | at an empty prompt: rewind to an earlier prompt |
| ← | at an empty prompt, or while a turn runs with nothing typed: agents and sessions |
| Ctrl-P | switch model |
| Ctrl-O | next [view](#views): compact, normal, detailed, behind the scenes; at the prompt or while the model works. The status line names it for 3 seconds |
| Ctrl-X | the running or last tool call [in a window](#a-tool-call-in-a-window): all of it, with copy buttons; at the prompt or while the model works |
| Ctrl-T | show or hide the task checklist |
| Ctrl-F | beside a [long paste](paste.md#a-long-paste-is-one-item): keep it as a file the model reads in parts |
| Ctrl-G | write the prompt in `$VISUAL` / `$EDITOR` (vi when neither is set) |
| Ctrl-L | clear the screen |
| Ctrl-V | attach the image on the clipboard (a screenshot) as `[image N]`; needs `wl-paste` (Wayland) or `xclip` (X11) |
| `@file` | attach a small text file to the message, or an image (`.png` `.jpg` `.jpeg` `.webp` `.gif`); dropping the file on the terminal [does the same](paste.md#a-dropped-file) |
| `!` + command, e.g. `!ls` | run that shell command yourself (one line; several lines are sent as text); the model sees its output with your next message |

The input line also takes Ctrl-A, Ctrl-E, Ctrl-U, Ctrl-K and Ctrl-W, as a shell does.

## Commands

| Command | What it does |
|---|---|
| `/help` | the keys and commands |
| `/new` | new conversation (also `/clear`) |
| `/resume [N]` | open a saved conversation |
| `/rewind` | go back to an earlier prompt |
| `/fork` | go on in a copy of this conversation; the original stays as it is ([Forks](#forks)) |
| `/diff` | show the uncommitted changes |
| `/agents` | agents and sessions (same as ←) |
| `/agy` | the agy tool: which agy awl found (or why none), its model, whether it is signed in, its quota ([agy.md](agy.md)) |
| `/quota [24h\|7d\|30d]` | what your model accounts have used and how much is left: your tokens by day and model, the project's per-minute limits against its busiest minute, its throttling ([quota.md](quota.md)); `/quota doctor` checks each step |
| `/agy model [NAME]` | agy's model, until awl exits (`/bg` agents too); a call may then name no other outside `AWL_AGY_MODELS`; with no name, the current one and `agy models`; `none` is agy's own default; `default` goes back to `AWL_AGY_MODEL` |
| `/mcp` | the MCP servers: the config files read, each server's state and tool count, why one failed or was left out ([settings.md](settings.md#mcp-servers)) |
| `/bg TASK` | start a background agent on TASK |
| `/model [NAME]` | switch model (`AWL_SWITCH_REASONING`: `keep` sends earlier reasoning to the new model, `drop` strips it) |
| `/effort [LEVEL]` | reasoning effort for this session, from the next request on (`off` sends none; `default` returns to `--effort`, `AWL_REASONING` and the profile; no argument shows the current one, and says when the server refused it). A level typed while awl works counts after that turn, for what you typed behind it too. It lasts through `/new`, `/resume`, `/rewind` and `/fork` until awl exits; `awl -c` and `awl -r` start without it |
| `/advisor [NAME]` | the advisor and the calls left for this prompt; NAME changes its model, `on` and `off` allow or refuse calls ([advisor.md](advisor.md)) |
| `/mode [MODE]` | `supervised` (or `ask`), `edits`, `auto`, `full` or `plan` ([Safety](safety.md)); with no argument, the mode and what each allows; Shift-Tab cycles all but `full` |
| `/plan [TASK]` | turn Plan mode on, and send TASK: the model plans first and asks before it changes a file ([Plan mode](#plan-mode)); in Plan mode without TASK, show the plan |
| `/approve [safe\|off]` | `safe`: commands that awl knows to destroy nothing run without asking: reads, builds and tests, `git commit`, and with the network reads with `curl`. The others ask where the mode would ask, and the question says why: with the network every git command (`git fetch`, `pull`, `push`, `clone`), every `gh` and every `go` command, and every install. Shows it with no argument. It lasts through `/new` and `/resume` until awl exits; `AWL_APPROVE=safe` has it on from the start ([Safety](safety.md#safe-commands-without-a-question)) |
| `/network [on\|off]` | the host network for every command this session, without asking (also `/online`, `/offline`); shows it with no argument. The sandbox restarts, ending its background jobs. Plan-mode commands stay offline. It lasts through `/new` and `/resume` until awl exits; `awl --resume` starts offline again. `AWL_NETWORK=off` refuses it ([Safety](safety.md)) |
| `/undo` | undo the last turn's file edits, in this conversation |
| `/copy`, `/copy code` | copy the last reply, or its last code block |
| `/expand [N]` | a tool output or a diff in full: the last one, or number N (a row that was cut names it); with N also a [long prompt](#the-screen), and without it the last long prompt while there is no output yet |
| `/view [NAME]` | how much of the work shows: `compact`, `normal`, `detailed` or `behind` ([Views](#views)) |
| `/think [VIEW]` | how much of the model's reasoning shows: `off`, `peek` or `full`; `/think last` prints the last turn's thoughts in full |
| `/context` | context use, the system prompt in use and files touched |
| `/usage` | tokens by request and by turn |
| `/compact` | free up context now |
| `/full` | full-screen mode on or off |
| `/theme` | reload the theme colors |
| `/update` | install the latest awl and restart it in this conversation ([Updating awl](#updating-awl)) |
| `/quit` | leave awl (also `/exit`, Ctrl-D) |

### Pushing to GitHub

Log in once with `gh auth login`, over HTTPS or SSH, and start plain `awl` in the project. When the model runs `git push`, the
question says where it goes and as whom:

    It gets the network and can push to github.com/you/repo as you, for this call only.

Press `y`, and it is pushed. The same goes for a private `git fetch`, `pull` or `clone`, and for any host that your git has a saved
login for. The command never sees the login ([Safety](safety.md)). When a login is missing, the question says what to run.

- A push that changes files under `.github/workflows` needs one more permission, which `gh` asks for only when you
  chose HTTPS: `gh auth refresh -s workflow`.
- **In Full access nobody asks.** awl then pushes to branches of this project's `origin` other than the default one, and opens pull requests there. The
  default branch, force pushes, tags, deleting a branch, changes of `.github/workflows` and other repositories are refused: do those yourself with `!`
  ([Safety](safety.md)). Each push shows a line like `pushed fix-login to github.com/you/repo (Full access)`.
  From a shallow clone nothing is pushed: run `git fetch --unshallow` first.
- `/network on` lends no login: turn it off, or push yourself with `!git push`.
- Under `/approve safe` every git command with the network asks in Supervised and Auto-accept edits, and in Auto when it asks for the network. In Full access only what needs your login does,
  and in Auto with `/network on` nothing does.
- `gh pr create` and `gh pr view` work the same way, and `git push && gh pr create` is one question. Reviewers, labels, assignees
  and other `gh` commands do not get the login: run them with `!`. So do Git LFS uploads.

## Views

One setting says how much of the work shows. Ctrl-O goes to the next view, `/view NAME` to one of them,
and `AWL_VIEW` sets the one awl starts with.

| View | What it shows |
|---|---|
| `compact` | one row a step, with its file or command and what came of it; no thinking, no diffs. What fails still shows why, and an edit you are asked to approve its diff. In full screen finished steps [fold](#steps-that-fold) |
| `normal` (the default) | thinking as a few sentences while it lasts, then one row; the newest lines of a running command, then its row; the lines of a failure that say why; short diffs |
| `detailed` | all of the thinking, the whole of every command, output, file read and diff |
| `behind` (the scenes) | `detailed`, and a line after each model request (tokens in and out, the share the server had cached, how full the context is, time to the first token, total time, speed) and each call (its time, and how much of its output the model gets) |

Context resets, retries and withheld credentials are noted in every view. awl draws inline, so a
change applies to what is printed from then on: rows already printed belong to the terminal and stay as
they are, and so does the conversation in full-screen mode. `/expand` prints the last tool output whole in
any view, `/expand N` an earlier one by its number. A long prompt of yours shows whole in `detailed` and `behind`. A view is a display choice only: the model is sent the same bytes in all of them. `awl -p` ignores it.

### Steps that fold

In the `compact` view of [full screen](#the-screen) the steps show one by one while they run. When the model writes text, or the
turn ends, two or more in a row fold into one:

    + 1 edit, 2 commands, 2 thoughts        +4 −2   1.9s

A click opens them in place, each with its own row, the thoughts too, and a click on the open row (`-`) folds them again. A click on a step in
it opens [its window](#a-tool-call-in-a-window). The time is the sum of its rows' times. A step that
failed or that you refused, a question, a warning and a shown diff never fold. Leaving full screen prints every step, as the
terminal's scrollback cannot open a row. After 1024 long prompts and folded rows the steps that follow stay open.
If you scrolled up and the fold leaves less than a screen of text below what you read, the end shows at first (`↑ 0 rows`). As output
arrives, the view stops with the same row at the top; End follows the output instead.

### A tool call in a window

A row shows a line of a command, and `/expand` its output. The window shows the call whole: the command, path or
arguments, the diff of an edit, and the output, each under a heading with a copy button. A thought opens in the same window, whole.

- **Open it** with Ctrl-X, at the prompt or while the model works: the call that runs, else the last one. In
  [full screen](#the-screen) a click on the row of a call or a thought, or on any line of a call's output, opens it. Inline the
  terminal has the mouse, so a click there is the terminal's own.
- **Copy** with a click on a button, or its key: `c` the command, `o` the output or the diff. A command is copied as
  the model gave it, byte for byte: with the project's path, which its row leaves out. An output is copied without
  colors and without the control and invisible characters in it; a long line of a diff stays one line. It goes
  through the terminal (OSC 52), as `/copy` does.
- **Move** with ← and → to older and newer calls and thoughts, those too short for a row of their own among them, with the wheel, ↑ ↓, PgUp, PgDn, Home and End in a long one. Esc closes the window;
  what you typed is still in the prompt.
- A command that still runs shows its newest output, up to 32 KB, and goes on in the window. The turn goes on too. When it needs an
  answer from you, the window closes first, and no key meant for it answers.
- The window has what awl kept: the last 1024 calls and thoughts at most, 4 MB in all, until awl exits. Of a thought that is the first 256 KB. Of a long output that is
  what the model got, its start and its end; the notes under it name the file with the rest. A withheld key is
  withheld here and in what you copy.

## Thinking

While the model reasons, awl shows one of three views. `peek` (the default) shows whole sentences
of the reasoning over the state line, a new one every 2 seconds at most under the ones before it, then
folds them into one `thought` row with the last of them and the time (none for a thought under a second). Models think much faster than anyone reads, so it passes
over most sentences and gives you time to read the ones it shows; a taller window shows more of them
(3 to 8 rows, or `AWL_THINK_ROWS`). The state line counts the tokens thought so far. `full` prints the whole
reasoning, dimmed, into the scrollback as it streams, and keeps it. `off` shows only the
`thought` row. Each view above has its own: `compact` has `off`, `normal` has `peek`, the other two
`full`, so Ctrl-O reaches all three. `/think VIEW` or `AWL_THINK_VIEW` sets another one until the view
changes; `/think` and the `view` item of `AWL_STATUS` name it (“view normal · thinking off”). `/think last` prints every thought of the last turn in full, numbered, so a
thought that folded or scrolled past before a tool call can still be read. One thought alone opens [in a window](#a-tool-call-in-a-window), of earlier turns too. The view is a display
choice only: what the model is sent and its token budget do not change.

A mistyped command names the one you meant. A message typed while the model works reaches it before
its next step, or as the next prompt if it finished first. A command waits for the turn to end, and
what you type after a command waits behind it, so everything happens in the order you typed it; the
timer line names the commands that wait. A skill, `/NAME` too, is a message, not a command. Ctrl-C gives
the messages back to the prompt, and the commands still run. What `/quit` leaves behind it unsent, a
half-typed prompt too, is named, and ↑ has it next time.

## The screen

awl draws inline, so the terminal keeps its scrollback and plain copy and paste. Replies stream
with light markdown (headings, **bold**, `code`, bullets, task lists, quotes, rules, clickable
links, code blocks without fence lines and in color, tables with aligned columns that wrap to fit). Rows
break between words, at 100 columns in a wider window; a list item's later rows start under its text, and a long line of code goes on under its first column. These are real
line breaks, so prose copied with the mouse has them too: `/copy` copies the reply as the model wrote it. A long table
appears when it is whole; until then the state line counts its rows. A run of blank lines in a reply shows as one, but in a code block all of them stay.
Each call is one row: a mark, what it did in bold and the accent color, to what in the color of code, what came of it and how long it took.
A row that needs more than 100 columns goes on to the window's edge.

| Mark | |
|---|---|
| `✓` | a command that worked |
| `·` | something read or looked up |
| `±` `+` | a file changed, a file made |
| `►` | running now; on a terminal it turns (`⠹`) for as long as awl works, unless `AWL_ANIMATE=off` |
| `&` | runs in the background, started there or still going at its time limit; its own row says how it ends |
| `✗` | failed: the lines of its output that say why follow (`/expand` shows all) |
| `■` | not run: you said no, the mode refused it, or it was stopped |
| `?` | a question to you |
| `!` | a warning, or a request to the model that failed |

Under a change stands its diff with the file's line numbers, the changed words marked. On a terminal that says it has 24-bit color, awl
asks it once for its background and colors and tints the changed lines to fit; otherwise it uses the
terminal's own 16 colors, and the `+` and `-` signs say the same without any.

While the model works, the prompt stays where it is, with a state line over it: `WORKING`, `NEEDS YOU` or `RETRYING`, the step,
and the time of the turn so far. Over that stands what runs now. A command that runs for a second or more shows its three newest lines,
changed at most once a second, and how many came (`214 lines so far`); after 10 s with none the state line says `last output 12s ago`,
so slow and stuck look different. A request that failed says why, which try comes and when, and leaves one row.
A question is a block with a yellow edge and its keys (`n` goes on without the call, `Esc` stops the task); answered, it leaves the call's own row.
Its title says whether it is one command line or a script and of how many lines; it does not count commands, as only the shell knows them. What is taller than the window stands above its keys,
which say how many rows it has: scroll up, as far as your terminal keeps them. When a long change is cut, `s` shows the rest.
`e` asks the model about the request while it waits: `⏎` alone asks why it is needed, what it does and what could go wrong, or type a question of your own.
The answer stands above the question (a request taller than the window stays above the answer), which you then answer as before, or ask again. It is [the model's word](safety.md), not awl's. Esc goes back to
the question meanwhile, Ctrl-C stops the task. The model does not remember the exchange, and a saved session does not hold it; its tokens count.
At [the model's plan](#plan-mode) `e` edits the plan instead, and [a question of the model's own](#questions) has no `e`.
Under lines that look alike it says what differs: spaces and tabs, line ends, or a masked value. A window too small for the keys says so, and `y` does nothing there. The finished row takes the place of
the live ones, and what is printed is not touched again. A command in the background leaves one row when it starts and one when it
ends, with its exit code and time; a subagent one row, its answer behind `/expand`. Text before a call has no mark: `●` is the answer.

The live
lines go through the same credential check as the finished output (`AWL_REDACT`). What later output could
still make part of a key waits: the last run of letters and digits of an unfinished line, a private key without its END line, and lines that end
in 48 or more characters of base64, until another line follows them. So a long base64 dump
does not show live, nor do lines that hold only a hash until another kind of line comes, nor may an unfinished line of tens of KB before it ends.

- On start awl shows its version, the model, and the last conversation held in this folder or two
  hints. It adds a line when the project's AGENTS.md was loaded or commands are not sandboxed.
  The prompt is ready first: type at once, or before it shows; Enter counts from the start. In a
  terminal that can show pictures an owl then draws itself above it in 0.9 s and stays still
  (`AWL_WELCOME`: see [settings](settings.md); `text` leaves it out, `ascii` is the owl made of characters).
- A status line under the prompt shows the model, context use (amber from 60%; red from 80%, near
  the context reset), the mode, “approve safe” beside it after `/approve safe`, “network on” after `/network on`, and the git branch (`AWL_STATUS`).
- Each turn ends with one row: done, stopped or failed, the number of calls, the files and lines
  changed, how much of the checklist is done (`plan 3 of 5`) when the turn changed it, the model, the mode, the speed and the time (in `behind` also the context and tokens).
  The speed (`278 tok/s`) is the turn's output tokens over the time the model took to generate them: the wait for the first token, the tools
  and your answers do not count, nor do subagents. It is missing when the server gives no token counts. In a narrow window the mode goes first, then the context, then the model. A turn of 15 s or more that ends after the terminal reported it lost the focus rings
  the bell and sends a desktop notification (`notify-send`, "awl finished: “task” after 42s"); so
  does an approval question asked then ("awl asks: allow? …"). A terminal that sends no focus
  reports (tmux without `focus-events on`) never counts as away; there an approval left 30 s
  unanswered is notified. `AWL_NOTIFY` sets the length or turns them off.
- When the model keeps a checklist, it stays pinned over the state line while the model works:
  a bar with a part for each item (thick when it is done or in progress) and how many are done, then the
  item in progress with the time since it became the current one, and the next few. In a new turn that item stands still and has
  no time until the model sends the list again. Ctrl-T hides it (a `☰ 2/5`
  count stays on the state line) and shows it again.
- Full-screen mode (`awl --full`, `AWL_FULL=1` or `/full`): the conversation scrolls above a
  fixed input and status line (PgUp/PgDn or the mouse wheel; an arrow at the top right says how
  far up you are, what you read stays in place while output arrives, and End returns to the newest). A click on a tool
  call or a thought opens it [in a window](#a-tool-call-in-a-window). A drag selects text and copies it on release (OSC 52, like `/copy`); Shift-drag
  is the terminal's own selection. In a wide window replies and thinking wrap at 100 columns, while code,
  tables, long commands and tool output use the full width. A click on `Show more` under a long prompt opens it in place, and one on `Show less` folds it
  again. Leaving it prints the conversation on the normal screen, so
  it stays in the scrollback.
- A resized window, inline: the terminal wraps the printed rows itself, in the middle of a word too. When the size has stood still for a moment,
  awl lays out what is on the screen again, so that words are whole: paragraphs, code, tables, tool rows, diffs and the row that ends a
  turn. A command that was cut in a narrow window shows more of itself in a wider one. What has scrolled off, and a row that the
  window's top cuts, stay as the terminal wraps them. Full-screen mode lays out the whole conversation at each size.
- A narrow window: under 80 columns a command, a path, a line of a diff and a line of output go on in further rows, broken between
  words, up to 3 rows (4 under 50 columns), and then end in `…`. From 80 columns on, and always in the `compact` view, each takes one row.
- Copy on select, inline: awl leaves the mouse to the terminal, so the wheel scrolls its
  scrollback and its selection works as always, and text you highlight in awl's terminal also
  goes on the clipboard; the status line says “copied N lines”. On Wayland a
  `wl-paste --primary --watch` child tells awl each time the PRIMARY selection changes (only its
  size, never the text); a change seen while awl's terminal has the focus is read and copied
  through the terminal (OSC 52), one made in another window is left alone. It fails closed:
  awl copies only after the terminal reported focus in, reads every key and focus report
  waiting before it acts, stops at focus out, and drops what was queued on every focus change
  and after Ctrl-Z and `fg` (the focus is unknown again until the next report). kitty reports
  nothing until the focus first changes, so a drag made before you ever leave the window is not
  copied; a terminal that never sends focus reports has no copy on select at all. A selection
  over 256 KiB is not copied (“selection too large to copy”). What awl copies is whatever
  PRIMARY holds, so a program that writes PRIMARY while awl's terminal has the focus is copied
  too. Under tmux, screen or zellij there is no watcher: a pane's focus does not follow its neighbours,
  and tmux copies a drag itself (`set-clipboard`). X11 and ssh sessions have no watcher either;
  the terminal's own copy on select setting still works there. `AWL_COPY_SELECT=off` turns it
  off.
- Pasted text is only ever text: no key, command or answer in it runs, and only Enter sends
  (what holds when the terminal does not mark its pastes, and all limits: [docs/paste.md](paste.md)). A long
  paste is one item in the prompt. Typed text or dictation taller than the screen is shown as a window around the cursor; Ctrl-G opens all
  of it in `$EDITOR`.
- A prompt that takes more than 8 rows shows its first 6 once it is sent, and a row that says how many more there are and which
  `/expand N` prints it whole. In full-screen mode you can click that row. The model always gets the whole prompt. The last prompt of a conversation you go on
  with is shown the same way, in every view.
- `/copy` goes through the terminal (OSC 52), so it works in kitty, foot, ghostty and alacritty,
  and over ssh.
- Colors follow the active Omarchy theme and change with it (from the next prompt). `NO_COLOR`
  drops them.
- The terminal title shows the folder, with `⋯` while awl works and `?` while it waits for you;
  the old title comes back on exit (`AWL_TITLE=off` leaves it alone).
- In a pane of [Herdr](https://herdr.dev) (0.9.2 or later) awl shows there by itself, with nothing to install: *working* in a turn and while a
  background subagent of this conversation runs, *blocked* while a question of this conversation waits for you (not one of a `/bg` agent), *idle* at the prompt, also after an
  error and while a background command runs (it may be a server). Leaving awl clears it. `awl -p` typed in
  a pane is *working* until it ends; with stdin or stdout piped, as when another program runs it, it reports nothing. `env -u HERDR_ENV awl` turns this off;
  [safety.md](safety.md) says what is sent.

## Conversations

- `/resume` lists the conversations started in this folder, `/resume N` opens one, `awl -c`
  continues the newest, `awl -r FILE` opens a session file; each shows the last prompt and the reply to it.
  `/new` starts over. When a full disk holds back the end of the conversation, `/new`, `/resume` and
  opening or forking another session in the agents view stop and say so; the same again at once leaves without it. Prompt history is
  kept across sessions.
- `awl log` (in a shell) lists every project's conversations, `awl log SESSION` prints one as a
  timeline: [log.md](log.md).
- Esc Esc at an empty prompt (or `/rewind`) goes back to before an earlier prompt: pick it, then
  choose whether the files changed since go back too (tracked like `/undo`). The prompt returns to the input line, and
  the conversation as it was stays in ← as "… (before rewind)". `/undo` there puts back its turns too, if they were not yet.
- `/undo` puts back the files the last turn wrote, edited or changed with commands; repeat it to go
  further back ([safety.md](safety.md) says what commands' changes it covers). If a file holds a text
  that is not awl's own, such as an edit you made since, `/undo` first makes a copy of it and names the copy
  (for many files: how many, and the folder that holds them). If the last turn ran a command that awl did not record, or changed
  a file over 16 MB, the first `/undo` changes nothing and says why; the next one goes on to the turn before. When the turn it undid
  was not the last one, `/undo` shows you, not the model, the start of that turn's prompt.
- `/diff` shows every uncommitted change, new files included, colored, then the files changed and
  the lines added and removed. Control bytes in changed files show as `^X`.
- `@path` attaches a small text file to the message. Tab completes the name, and picks from the
  project's files (needs `fd`) when it is not unique; Tab after `/` picks a command, or a skill in the middle of the prompt.
- Images: Ctrl-V attaches the clipboard's image and `@shot.png` attaches an image file, each as
  `[image N]` in the message (up to 8, 10 MB each). They go to the model as image parts, so it needs
  vision (on llama.cpp, a model loaded with its `mmproj`). A server that refuses them gets the
  message again without them, with a note. A resumed session sends them again.
- The model can look too: `read` on a PNG, JPEG, GIF or WebP file attaches it to the request, in a
  message after that step's tool results. `read` on a PDF returns its text (poppler's `pdftotext`,
  run in the sandbox) with a `--- page N ---` line where each page starts; a scanned PDF comes back
  as page images, three per call. `fetch` of an image or a PDF shows it the same way. An image an
  old step read becomes a marker as the context fills, or when a request would carry over 20 MB of
  images. `AWL_VISION=0` makes `read` refuse images for a model without vision. A server whose
  model list says the model takes no images, or that refuses the first one as a model without
  vision, turns them off until the next `/model`; one that does not say gets a hedge in read's
  result, since a server without vision may drop images without an error.
- `/compact` starts a fresh context now that points at the session view (a summary in
  a session that is not saved).
- `/model` and `/resume` without an argument open a picker (the server's models, or this
  folder's conversations): filter by typing, choose with ↑↓ and Enter, Esc cancels. Ctrl-P switches to the next model in `AWL_MODELS`, or opens the model picker.
- `/context` shows the window use, the system prompt in use (built-in, or your files), the tokens used so far (with the share the server served from
  its prompt cache) and the files read and changed. `/usage` shows more of the tokens: a chart of
  the input per request (cached and new; the context growing, and falling where it was
  compacted), a table of the last turns, and the background agents started in this folder with
  what each used.
- Your own commands: `~/.config/awl/prompts/NAME.md` or `<project>/.agents/prompts/NAME.md` runs
  as `/NAME args` (`$ARGUMENTS`, `$1`..`$9`; an optional `description:` front matter shows in the
  picker and `/help`). As it is sent, one line shows the description; `/expand` shows the prompt.
  `/review` (the uncommitted changes, read only) and `/init` (writes AGENTS.md, the project
  notes agents read at the start of every session, or edits the one there, and ends with what it
  wrote) are built in; a file with the same name replaces them. A project's prompt files load only
  in a trusted folder, as its skills do (below).
- Name a skill anywhere in the prompt to use it: `rework the parser and /tdd the edge cases`. NAME
  comes from its front matter (`.agents/skills/*/SKILL.md`, the project's first; a home skill of the
  same name is hidden). `/NAME` and `/skill:NAME` both work, at the start, in the middle, at the end
  and on any line; name several to send several (one named twice goes once). The name turns bold in
  the accent colour when awl takes it, and one line names the skills used after you send. Type `/`
  after a space to pick from your skills: ↑↓ choose, Tab fills the name in, Esc closes. Enter fills in
  too once you have typed a letter of the name or moved with ↑↓; before that it sends the prompt as it
  stands. At the very start of the prompt `/` opens the commands: the built-ins, your prompt
  commands and the skills, filtered as you type (`/sk` lists every skill as `/skill:NAME`); ↑↓ choose,
  Tab fills the highlighted one in, Esc closes. Enter runs a name you typed in full, as it stands; on
  `/` alone, on part of a name, or after ↑↓ to another name, it fills in the highlighted one, and the next
  Enter runs it. Typing or deleting a character drops what ↑↓ chose. Tab on `/` alone, on a name that
  nothing matches, or with the menu closed opens the picker. `/` alone and Enter with the menu closed sends
  nothing, and a line says so.
- A skill's name counts only as a word of its own, with a space or line start before it, and a space,
  the end or `. , ; : ! ? )` after it. Paths, URLs, names awl does not know, and code in backticks
  stay text. At the very start a command or saved prompt of that name wins; `/skill:NAME` is always
  the skill. An unknown `/skill:NAME` is not sent: awl says so and gives you the text back.
- **Pasted text never loads a skill.** A name in a paste stays text and is not highlighted, also when
  you edit it (a pasted path cut down to `/tdd`) or recall the prompt with ↑, and a line says so after you send; type the name to use the skill. An
  attached `@file` never loads one either. The slash decides: one you type yourself in front of a pasted
  word (`/`, then a pasted `tdd`) makes it a typed name, and so does a name you pick from the list; opening
  the list with Tab changes nothing, and a pasted name that Tab completes by itself stays text. When a prompt with a pasted `/` in it comes back
  changed from the editor (Ctrl-G), awl cannot tell the parts apart: all of it counts as pasted but the word it
  starts with, the names you typed too, and a line says so. Type or pick a name after that to use it. This needs a terminal that marks its pastes
  ([docs/paste.md](paste.md)); without the marks a paste counts as typed.
- What is sent: the skill's text as written, `$1` and `$ARGUMENTS` included, without front matter, in a
  `<skill>` block that names its file, then your prompt as you wrote it. When the prompt starts with
  the skill's name, only the words after it follow the block. `-p`, `--bg -p`, `/bg`, a message typed
  while awl works and a message to a background agent follow the same rules.
  This is how a skill marked `disable-model-invocation: true`, which the model is never shown, is
  used at all. A SKILL.md of 1 MiB or more is refused, not cut.
- The text given to `-p` counts as typed, whatever wrote it: a script that puts other text into it can
  name a skill that way. There an unknown `/skill:NAME` exits 2 before any request only at the start of
  the prompt; elsewhere it is text.

## Forks

`/fork` copies the conversation and goes on in the copy, to try something else from the same point; `f` in the
agents view does the same for the selected one. The original stays as it is: `/resume` opens it again.
**A fork copies the conversation, not the files**: both work on the same files of the project. For files of its
own, start awl in a git worktree. After `/compact` the copy goes on with the compacted context; `/resume`, and a fork
of a conversation that is not open here, send the whole conversation again, since only that is in the file.

- The fork is named `… (fork)`. The agents view says which conversation it is from (`fork of “…”`), and so do
  `/resume`, `awl -c` and `awl -r` when the name does not. `awl -c` opens the fork: it is the newest.
- `/undo` and `/rewind` put back only what the conversation you are in changed, and what a deleted one did. If the other one
  changed a file since, `/undo` here names a copy of what it held.
  A rewind to before the fork leaves what the original changed after that point; awl says so to you and to the model.
- Background jobs belong to this awl window: they go on, and you and the model hear of their end where you are then.
- Images, and what you typed or pasted, are in the copy. What you allowed with `p` asks again. A subagent is
  continued only in the original.
- Typed while a turn runs, `/fork` waits for its end, and so has the reply. Words after it are not sent: fork, then type them.
- Not forked, and awl says so: a conversation with no message yet, one whose turn runs in another awl, a subagent
  (its parent continues it), a session file over 1 GB, and one that could not be saved whole. When the copy does
  not fit on the disk, nothing of it is left and you stay where you were.

## Plan mode

`/plan TASK` lets the model look around first and change nothing until you agreed to its plan. (`/plan` alone,
`/mode plan`, Shift-Tab and `AWL_MODE=plan` turn the mode on too.) Files are read-only, and commands and subagents run
without a question while the sandbox holds them ([Safety](safety.md)). When the model knows what to do, it calls its
`propose_plan` tool: the plan is shown, and awl asks:

    ? Carry out this plan?
      y  yes, in Auto
      m  yes, in Supervised: each change and command asks
      n  keep planning, and say what to change
      Esc  stop the task

      e  edit the plan in your editor

- After `y` or `m` the mode changes and the model carries the plan out in the same turn.
- After `n`, type what should change and press Enter; Enter alone gives no reason. The model works it in and asks again.
- `e` opens the plan in `$VISUAL` or `$EDITOR`. The edited plan is shown, and awl asks again. The model gets your version.
- The plan is kept beside the session as `<time>.plan.md` and deleted with it. `/plan` in Plan mode shows it. When the
  file has changed by the time you press `y` or `m`, awl first shows what it says now and asks again. When awl cannot save the
  session there is no file and no `e`.
- The approved plan stays with the model through a [context reset](#long-sessions). A new plan you approve takes its place, `/new` ends it.
- A plan is at most 32 KB.

A model may write its plan as an ordinary reply instead; the turn then ends, and you can tell it to call `propose_plan`. The tool
is there only in the terminal UI: `awl -p`, background agents and subagents do not have it, nor does awl with piped input. There, in
Plan mode, the model's reply is the plan.

### Questions

In the terminal UI the model can ask you something with its `question` tool, in every mode, when your answer changes what it does
and neither your request nor the code settles it:

    ? Where should the cache live?
      1  in SQLite (recommended)
      2  in a JSON file
      t  type an answer of your own
      Esc  stop the task

A number picks that option. After `t`, type your answer and press Enter; Enter alone goes back to the options. There are 2 to 4
options, and one question at a time. An answer allows nothing: a command, an edit or the network still asks as the mode says.

## Planned steps (AWL_PLAN)

With `AWL_PLAN=on` the bash tool takes `then`: up to 8 commands the model already knows it will run
next, each `{command, timeout, exit, contains}`. After the call awl runs them in order, each only if the
command before it exited with `exit` (default 0) and, with `contains`, that text is in its result as the
model sees it (awl's endings such as `[exit 1]` included, the notices of finished background jobs before it not); the first whose
guard does not hold stops the rest, and the model decides from its result. No model request is made between
them, which is what saves tokens: each step that runs would otherwise cost a request that resends the whole
conversation. Each step is a bash call of its own as far as safety goes: the same approvals (ask mode asks
for each), sandbox, redaction and output caps; a step cannot ask for the network (it has what any command has
without asking: none, unless `/network on` or `AWL_SANDBOX=off`), so one that needs it goes in a later call. Their results come back after the call's own, each under `[then N: COMMAND]`, and a stop says why
(`[then 2 not run: the command before it exited 1, not 0; …]`). When every step ran, the `then` list is left
out of the call's arguments in the history, since the results name each command (a command over 2000 bytes
shows only its start there, and its call keeps the list); after a stop, the call keeps it, so the model still
sees the steps that did not run. A step may also be a bare command string, and the list may come as a JSON
string. A malformed list (no command, more than 8, a key other than the four, a step that repeats the
command) runs the call alone and says so: a misnamed guard key never lets a step run unguarded. Each step
that ran gets a `tool` record with `"then": N` ([log.md](log.md)) and an entry in the run summary; `awl log`
shows it inside its call's result. A message you type while the steps run reaches the model after them.

This is guarded decision reuse and callback substitution from HarnessMinusMinus (Jiang et al.,
[arXiv 2610.32813](https://arxiv.org/abs/2610.32813)), the parts that need no training: terminal steps
only, one chain (so a step commits without a selector request), guards that read only the result before
it. It is off by default: whether a model writes useful plans, and whether that saves tokens without
losing tasks, is for an A/B ([benchmarks.md](benchmarks.md)).

## Command file changes (AWL_CHANGES)

With `AWL_CHANGES=on`, after a command awl diffs the working directory before and after it ran and
appends `[changed while it ran: +new.txt, ~src/a.py (you read it), -old.log]`. A rename is
`old -> new`. At most 20 paths are named; the rest are counted (`and 5 more`). A path the model
read with `read` is marked `(you read it)`. The note says the files changed while the command ran,
because you may be editing too. Ignored files are left out, as `/undo`'s trees leave them out.

Plan-mode commands and background jobs get no note. Under `-p` awl takes the trees only when
this setting is on, so a benchmark can measure it. When a tree fails, the result says `[awl could not see which
files it changed]`. Where awl takes no trees at all, there is no note: without `git`, in your home folder and the other
places that [safety.md](safety.md) names as not tracked, and after awl has said that it stopped. `/undo` still tracks commands only in the
TUI. Off by default until an A/B shows it saves requests without losing tasks.

## Files changed since the model read them

A file the model read with `read` can change without it: in your editor, by a watcher or a background job.
The next tool result then ends with `[changed since you read it: app.py]`. awl checks before and
after each tool runs, so a change you make between turns is told with the first result of the next one.

- **Once.** A file is named once, then not again until the model reads, writes or edits it. At most 20 paths
  are named; the rest are counted. When the call itself read, edited or wrote the file, the note says that the
  lines shown are the new ones, or that the change came before the edit or write.
- **Not awl's own changes.** `write`, `edit` and `/undo` are never told. A command (or an MCP or agy call) that
  changes a file it names, or names as `*.py`, is not told either: after `sed -i s/a/b/ app.py` the model knows. A
  file changed while a command ran that does not name it is told, whether a script, a formatter run on the whole
  project or you changed it. With `AWL_CHANGES=on` a file in that note is not told twice.
- **Contents, not times.** When a file's size, times or inode differ, awl compares a hash, so a `touch`, a
  `chmod` or a save with nothing changed is silent. Over 64 MB the times alone decide. A rewrite of the same
  size that also leaves both times as they were (a program writing through a memory map can) is not seen.
- **What is checked.** The 64 files read last, since the last context reset, trimming (`AWL_ELIDE=on`), rewind
  or `/new`; the note is about text the model can still see. Not checked: files the model only saw through a
  command (`cat`), and awl's own session view and command logs.
- **Not told.** A change something else makes to a file while a command that names the file runs: it counts as
  the command's. And one made between sessions: after `awl -c`, awl watches only the files read since it started.

## Subagents

The model can hand a question to a subagent with the agent tool: the same awl binary, started as
`awl --sub -r FILE` in this folder with the current model, the prompt on its stdin (no argv size limit,
and not in `/proc/PID/cmdline`). It sees none of the conversation,
runs in plan mode (nothing to approve), never gets the network (`AWL_NETWORK=off`), and has no
agent tool of its own. Plan mode's sandbox is all that holds its commands: the project and the
session files are read-only to them, but, as for any command, `/tmp` (and a home or state folder
under it), the build caches and `AWL_SANDBOX_WRITE` stay writable. Its commands run only in the OS sandbox: with
`AWL_SANDBOX=off` it runs none and has read alone. Only its final reply, or its error, comes back as
the tool result (replies with no text, an answer left in the reasoning, are asked for again like any empty
reply, and the third comes back as its error, `no answer was received`, not an earlier reply's text), so the files it read cost the main conversation nothing. Agent calls next to each other
in one reply run at once (three of 1 s take about 1 s), after every call before them and before any
after them, so they see the reply's earlier writes; not when each needs a yes: in ask mode, and in plan mode where commands ask too
([Safety](safety.md)), awl asks before it starts one, one call at a time. A last line gives its requests, its tokens and its
session file; the model passes that file as `session` to ask a follow-up, also for the part of an
answer over 64 KB that was cut. Only a subagent of the current conversation can be continued (its session file, however `-r`
named it, or one it was rewound from), and one
call at a time (a second is refused while it answers). Its tokens count as the parent's, on the
status line, in `/usage` and in `--output-format json`, also when it was stopped. Esc, or the parent dying (even by SIGKILL),
stops every running subagent and the command it is running. Its session file names the parent's
session: `-c` and `/resume` skip it, ← lists it under its parent (`└ agent: <its prompt>`), and
`awl log` lists it marked `[sub]`.

While subagents or background agents of this folder run during a turn, each has a row over the state line: its task, step,
what it does now, and how long it has run (`◆ list the tests  step 3 · bash make test · 1m 56s · quiet 1m 15s`; while it runs, the `◆` turns as `►` does).
`quiet` appears after 10 s with nothing new from its model or its command, in yellow after a minute: a slow one
goes on without it, a stuck one does not. One that ended meanwhile says how. The rows take at most a quarter
of the window, and the last says how many more there are. The state line counts them: `◆ 2 subagents running · ←`. ← (with
nothing typed) opens the agents view with each one under this session; `⏎` on one shows its live
transcript (its prompt, the step it is on, what it reads and runs, then its reply), and `x` stops
it. A finished one stays under its parent and says how it ended: `✓` done, `✗` failed or timed out (with
the reason), `■` stopped; one that was killed says `ended unexpectedly`. `⏎` shows its transcript; it is
continued only by its parent's agent tool, so the view does not open, message or fork it.

With `background: true` the agent call returns at once (`started background agent N; …`) and the model
works on while the subagent runs; up to 8 run at once, and Esc leaves them running. Its answer, with the
same last line, comes later as a message of its own: `[background agent N (PROMPT) is done; its answer:]`, or `has failed; it said:`.
`{"stop": N}` stops one (its session can still be continued). A background bash job's exit comes the same
way: `[background job N (CMD) exited with code C; output in LOG]`, at the top of the next tool result, or,
when the model's reply has ended, as a message and the model goes on, with no polling. In the TUI what
finishes while the prompt is empty starts a turn at once; while you type a draft it goes with that prompt. With `-p` (and for `--bg` agents and
subagents) a reply that ends while jobs or background agents run waits for the next one to finish: up to
10 minutes while a background agent runs (past that the model is told once, and the run ends when it next
stops), 30 s for bash jobs alone, since a server never exits (past that the run ends). awl then stops what
still runs; only `awl -p` with `AWL_SANDBOX=off` leaves bash jobs running after a normal end, and says how to stop each
([embedding.md](embedding.md)). Ctrl-C ends the wait and stops them. A job you stop yourself in the ← view (below) starts no turn: the next
tool result or your next prompt says `[background job N (CMD) was stopped by the user; output in LOG]`.

The agy tool is the other kind of subagent: Google's Antigravity CLI, run on your Antigravity
sign-in, outside awl's sandbox and with its own permissions. What those do not allow it asks you, in awl ([agy.md](agy.md)).

## Background agents (←)

Press ← at an empty prompt (or `/agents`) for a full-screen view of this folder's conversations
and background agents. It updates live, groups what needs you first (**Needs you**, **Running**,
**Sessions**), and previews the selected one: its state, any question it is waiting on, and the
end of its conversation. Wide terminals show the preview beside the list, narrow ones below it.

       RUNNING
     ▌ ⠹ port the parser                              12m 3s
         4 of 7 · add the tests               +104 −4 · #528

       SESSIONS
       ○ README stats section                             2h
         last turn 9m 40s                      +31 −2 · #527

- **The second row of a session** says how far it is: the items finished in the model's checklist and the one in work
  (without a checklist the step and what runs), what it wants to do when it needs you, how it ended, or how long
  its last turn took. On the right stand the lines it added and removed, and its pull request. On a narrow list the
  lines go first, then the pull request. A session with nothing to say has no second row.
- **The conversation in the preview** looks as it does at the prompt: headings, bold text, colored code and tables, each call as a row with
  how it ended, and under an `edit` or `write` what it changed. Everything is laid out for the width of the preview, between words.
  A change has no line numbers there: the conversation does not hold them.
- **The preview** adds the step beside a checklist item, the branch, how full the context is, and the pull request's link.
- **What is counted:** lines, by awl's own `write` and `edit`; what a shell command changed is not in them, and what
  `/undo` puts back goes from them. The pull request is the last one that a command with `pr create` or `mr create`
  (`gh`, `glab`) printed: awl asks no server, so it does not say whether it is open or merged, and one made on the
  website or by an MCP tool is not shown. The branch is the one after the last command. Conversations from an awl
  before this one, and runs of plain `awl -p`, have none of these.
- **Background agents** run on their own while you keep working: `n` in the view, or `/bg TASK`
  at the prompt. Each is a separate `awl --bg` process with its own sandbox, using the current
  model and mode ([what it inherits](safety.md)). It keeps running if you close awl. It sends a desktop notification when it asks a question,
  or ends a run of 15 s or more, unless an awl TUI's terminal reported it has the focus (that TUI
  shows a note instead);
  never when you stop it. One that you start yourself with `awl --bg -p TASK` in your home folder is [in Supervised](safety.md), and says in that terminal when it waits for you.
- `m` messages the selected one: a running agent reads it before its next step (steering); a finished or
  saved session continues in the background with it.
- `y` / `d` answer an agent's question (a command in Supervised mode, the network, a guarded file). The preview
  shows the whole command; one that does not fit is opened by the first `y` (or `space`), and a second allows it.
- `e` asks a waiting agent's model about its request, as `e` does at awl's own questions: the answer comes under the question. `y`, `d` and `x`
  count at once, also while the model is asked. An agent that an awl without `e` started cannot be asked.
- One that failed or timed out shows why, and the path of its log, in the preview; the note at the prompt gives
  the reason too.
- `x` stops an agent; `⏎` opens a session here (or shows a running agent's live transcript full screen);
  `space` expands the preview to the full screen (`space` or `esc` again shrinks it); `r` renames; `f` [forks](#forks) it and opens the copy; `⌫` deletes (asks
  first; what it changed can then be undone in the conversation you are in); `/` searches; `⇥` switches between this folder and all folders; `esc` or `←` goes back.
- **Background jobs** lists this awl's background shell jobs, and what a command left running with `&`: the
  command, how long it has run (and `no output for …` after 10 s without any), and once ended its exit code. The
  last eight that ended stay listed. The preview shows the end of the output (`space` for
  the full screen) under the same check as a running command's live lines, control codes left out. Of a log over
  64 KB it reads the last 64 KB and leaves out the first 16 KB of those: they may be the rest of a key (one longer than that could still show its end). `x` asks, then stops the job
  with every process in its session (also what `timeout` runs there, and PROG when the command ends with a plain `setsid PROG`,
  but nothing else that called `setsid`): SIGTERM, and SIGKILL after half a second. If something the command started runs on in
  a session of its own, the view and the model's note name its pid until it ends (of more than three, the first three and how many more);
  after Ctrl-C on a running command a line on the screen and the model's result name it. A process whose parent has already ended
  (`(setsid PROG &)`, or a script that starts a server and returns) no longer shows which command it came from. awl names it only in the default sandbox,
  and only when nothing else can have started it: no other job and nothing an earlier command left ran when the command began,
  and no other command had started when the process did. Otherwise, and always with `AWL_SANDBOX=off`, it runs on without a word.
  With `AWL_SANDBOX=docker` awl names none of these. The status line and the state line
  count the jobs that run.
- ← also opens the view while a turn runs (with nothing typed ahead). The turn keeps going behind
  it: this session shows as running, and its output is printed when you leave the view. `esc`
  closes the view and does not stop the turn; Ctrl-C there closes it too. Opening or forking
  another session waits until the turn ends (the view says so); the view stays up when it ends.
  When the turn needs your approval, the view closes and the question is asked at the prompt.
  Keys (Esc too) are dropped until a second passes with none, and Enter does not answer it, so no
  key meant for the view does. A long output while the view was up shows its start and end, with a
  line for what was left out.
- The status line shows `◆ 2 agents running` or `? 1 needs you`, and a note above the prompt
  says when an agent finished or is waiting.
- A session is open in one place at a time: one in use by a background agent or another
  terminal cannot be resumed (`-r`, `-c`, `/resume`, the view) until that one is done. A plain
  `awl -p` run is no exception, though it leaves no status file: a second one that resumes the same
  session meanwhile exits 2.
- How it works: every running awl (a subagent too, while it runs) keeps a small `<session>.live` status file and holds a lock
  on it, so a crashed agent never shows as running. A background agent reads messages from
  `<session>.inbox` and answers from `<session>.answer`; its own output goes to `<session>.log`.
  What its model said about the question that waits is in `<session>.why` until you answer.
  The agent wakes when `.answer` is written; the view wakes when a session file is created, moved,
  deleted, or a `.live` file is written. Without inotify both fall back to a timed poll (5 s for an
  answer, the old 250 ms / 2 s intervals in the view).

## Updating awl

When a newer release is out, awl shows a line under its name. You choose when to install it.

- `/update` installs the release and restarts awl in this conversation with the same model and mode.
  If a job is running, awl asks you to wait until it finishes.
- `awl update` in a shell installs the release. A running awl uses the new version the next time you start it.
- `awl update --rollback` restores the previous program in one rename. It works offline and uses up the backup.

awl uses `curl` for HTTPS downloads, including on machines with a proxy or IPv6. It ignores `.curlrc`.
Before downloading a program it checks the Ed25519 signature on `SHA256SUMS` with one of two built-in
public keys. It checks the program's SHA-256 against that signed list before running it. If the signature
is missing, wait for the maintainer to [sign the release](releasing.md#signing-updates) and try again.

awl checks that the new program starts and reports the right version before and after putting it in place.
It keeps the old program beside it as `awl.previous`. If the second check fails or `/update` cannot launch
the new program, awl restores the old one. For a problem you notice later, use `awl update --rollback`.
If awl cannot run at all, replace it from the same folder, for example with
`mv -fT ~/.local/bin/awl.previous ~/.local/bin/awl`. Each successful update keeps just one previous version.

awl never runs sudo. For a system installation it shows the command for the administrator
([Updates where root owns awl](#updates-where-root-owns-awl)). For the first install, including
an upgrade from v0.13.0 or earlier, follow [Install](../README.md#install) and
[Verifying a download](releasing.md#verifying-a-download).

To show the notice, the terminal interface asks `github.com` for the latest version once a day in the
background. The next start shows the result. Set `AWL_UPDATES=off` to stop these requests and hide the
notice. You can still update by hand. `awl -p` skips the check. A build in `zig-out` skips both the
check and the update.

### Updates where root owns awl

For an installation in a root-owned folder such as `/usr/local/bin`, the administrator has three choices.

- They run `sudo /usr/local/bin/awl update` themselves when they want a newer one.
- They allow just that command as root. Use `sudo visudo -f /etc/sudoers.d/awl` to add this line.
  Replace `NAME` with the login name, putting a `\` before any `@`.

      NAME ALL=(root) NOPASSWD: /usr/local/bin/awl update

- The machine does it each day, with this in `/etc/cron.daily/awl-update`, owned by root with mode 755.

      #!/bin/sh
      exec /usr/local/bin/awl update

The last two allow a new signed program to run as root without a separate review. Keep the folder and
the copy of `curl` under root's control. Use sudo's default environment filtering. Only the administrator
can undo the installation with `sudo /usr/local/bin/awl update --rollback`. Pause any daily job first.

## What awl saves

Your conversation goes to the server in `AWL_URL`. There is no telemetry. The daily [update check](#updating-awl)
asks GitHub only for the latest release. Three things you can set up get what the model sends them, not the conversation: an advisor
([advisor.md](advisor.md)), MCP servers ([settings.md](settings.md#mcp-servers)) and the agy tool, which
talks to Google itself ([agy.md](agy.md)). On disk awl writes:

| Where | What |
|---|---|
| `~/.local/state/awl/sessions/<time>.jsonl` | one file per conversation: the messages, and between them records of when each prompt, request and tool call happened, how it ended and who decided (`awl log` reads them back, [log.md](log.md)). Credentials in tool output are `[REDACTED]` ([safety.md](safety.md)). Readable by you only. Kept until you delete it (`⌫` in the ← view) |
| next to a session: `.title`, `.live`, `.log`, `.inbox`, `.answer`, `.why`, `.plan.md` | the name you gave it; a running awl's status (locked, so a crashed agent never shows as running); a background agent's output, the messages sent to it, the answers to its questions, and what its model says about the one that waits; the latest plan the model proposed, credentials `[REDACTED]` as in the session ([Plan mode](#plan-mode)) |
| `~/.local/state/awl/sessions/view-<pid>.txt` | the running conversation as plain text for the model to search; removed on exit (`view-<pid>-2.txt` when an awl in another container that shares the folder has the first) |
| `~/.local/state/awl/sessions/undo/<hash>/` | a git repository per working directory: its files as they were around the model's commands, for `/undo` and rewind. Kept between sessions, deleted after 30 days unused; what an undo wrote back stays 7 days (`refs/undo/*`). Delete it whenever awl is not running |
| `~/.local/state/awl/sessions/undo/kept/` | copies of the texts that `/undo` and `/rewind` overwrote or removed, for at least 7 days (of a link: its target as text, in `<name>.link-target`). What you put there yourself stays |
| `~/.local/state/awl/sessions/.latest-release` | the latest release that GitHub named |
| `~/.local/state/awl/history` | the prompts you typed, for ↑ and Ctrl-R |
| `/tmp/awl-<pid>-*.log` | the full output of a background job, or of a command whose output was too long to send whole |
| `/tmp/awl-<pid>-<n>.txt` | a page the model fetched, or a long paste you kept with Ctrl-F |
| `~/.local/state/awl/sessions/mcp-<name>.log` | what an MCP server wrote to its stderr |
| `~/.config/awl/trusted` | the folders you answered "always" for |
| the file named by `AWL_SUMMARY` or `AWL_DEBUG_KEYS` | only when you set them ([Settings](settings.md)) |

`XDG_STATE_HOME` moves `~/.local/state`. The files `/undo` can put back are held in memory and
gone when awl exits.

## What it loads

- The system prompt: awl's own, or yours ([below](#your-own-system-prompt)).
- A per-model profile (`AWL_PROFILE`): a system prompt of its own or text added to the end, tool
  descriptions replaced, and a default effort, for models whose id contains a name in awl's built-in
  table (the longest match wins). The table has one entry, [Muse Glimmer 1.5](#muse-glimmer-15).
  `AWL_PROFILE=FILE` adds that file's text instead, `off` uses no
  profile. `/model` and Ctrl-P change to the new model's profile; `/context` names the one in use.
- `AGENTS.md`: your own `~/.config/awl/AGENTS.md` (or `$XDG_CONFIG_HOME/awl/`), then the git root
  down to the working directory, outermost first so the nearest wins (24 KB cap). Nothing above the
  repository; outside one, only the working directory's file. A folder with no `AGENTS.md` gives its
  `GEMINI.md` (Gemini CLI's and agy's name) instead. `AWL_AGENTS=off` loads none. The project's own
  files load only in a trusted folder, as its skills do (below): your own file always loads.
- Skills in the Agent Skills format from `~/.agents/skills/` and `<project>/.agents/skills/`:
  only each skill's name and description go in the prompt; the model reads a `SKILL.md` when a task
  matches. A repository's own skills are text whoever wrote it puts in front of the model, so they load
  only in a trusted folder, and so do its prompt files (`.agents/prompts/`) and its `AGENTS.md` and `GEMINI.md`
  files: the TUI asks once (y: this time, a: always, kept as a line in
  `~/.config/awl/trusted`, except a path with a line break, which is asked about each time; anything else: no, and the banner says how many it left off); `-p` and
  background agents never ask and load them only with `--trust` or that line (a background agent or a
  subagent started from an awl that loaded them gets them too). A skill without `name:` takes its folder's name; a name
  outside the spec (1-64 of a-z, 0-9, single inner hyphens) is warned about, and dropped when it could
  not be typed after `/skill:`; when two skills share a name the first wins (the project's before
  yours) and the note at start names both files; the same file reached through two links is one
  skill. awl loads 512 skills; past that, the first by folder name are kept (the project's before yours), and the
  note at start names the first of them by path (as many as fit in 4 KB) and counts the rest. The
  system prompt lists 32 and says how many more there are. Control bytes in a name or description show as `?` wherever they are printed.

### Your own system prompt

Two files of yours change the system prompt, for every model and in every project:

- `~/.config/awl/SYSTEM.md` replaces awl's built-in prompt. `AWL_SYSTEM=FILE` names another file.
- `~/.config/awl/APPEND_SYSTEM.md` is added to the prompt, built-in or yours. `AWL_PROFILE=FILE` names
  another file.

`$XDG_CONFIG_HOME/awl/` is used instead of `~/.config/awl/` when that is set. A user file is read only when
its variable is unset, so `AWL_SYSTEM= AWL_PROFILE=off awl` runs with the built-in prompt whatever files
you have. After the prompt awl still adds the working directory, the model, the date, the system, how
commands run, `AGENTS.md` and the skills list; the tools are sent as always. Rules for how to work on your
projects fit better in `AGENTS.md` (above), which leaves the built-in prompt as it is.

- **Limits.** Each file is up to 16 KB. If the replacement cannot be read or is larger, awl says so and
  exits with 2 before any request; an addition is left out with a note.
- **An empty replacement** is allowed and sends no base prompt, only what awl adds after it.
- **Same prompt everywhere.** Subagents, the advisor and background agents read the same files when they start.
  A file you edit during a session reaches the ones started after that; the running awl keeps its prompt.
- **No project prompt.** A `SYSTEM.md` in a repository is not read.
- **Not where the model's commands could write it.** A user file in `/tmp`, in the project or behind a link
  in a folder of yours is not used, and a note says why ([safety.md](safety.md)). `AWL_SYSTEM` and
  `AWL_PROFILE` read any file you name: keep it out of the project, or a command can change it for the next run.

`/context` shows which prompt is in use: `built-in`, or each file with its size.

awl's built-in prompt is one paragraph and a short list of rules: copy what cannot be made again before a risky step,
check the result the way the task says it will be used, clean up only what the model made, check again after the last
change, and say in the answer what was guessed or not verified. It depends on who runs:

- In the TUI four more rules say how to work with you: finish the job, fetch before saying what the project has, answer
  first and briefly, claim only what the sources say.
- With `-p` and in a background agent a sixth rule says that nobody will answer questions: go on until the task is
  done or cannot be done, take the most sensible reading of what is unclear, and say so.
- A subagent reads and answers, so it gets the rules on checking and on saying what was guessed, and that nobody will
  answer it.

A replacement (`SYSTEM.md`, `AWL_SYSTEM`) takes the place of all of this, the sixth rule too: a prompt of yours for `-p` has
to say itself that nobody will answer.

### Muse Glimmer 1.5

A model whose id contains `muse-glimmer-1.5` (case ignored, `_` or `:` as good as `-`; not `1.50`) gets a profile that
follows Meta's advice in its [prompting guide](https://dev.meta.ai/docs/muse-glimmer/prompting) and [recommended
settings](https://dev.meta.ai/docs/muse-glimmer/settings). Muse Glimmer 1.0 does not: it has another chat format and
other effort names.

- **System prompt: the shared one.** Meta advises an outline: a role, an objective, priority rules, the output format and
  when to stop. On 7 coding tasks run twice each, a prompt of awl's with that outline solved as many as the shared prompt
  (10 of 14 each) and took 37% more time and 36% more output tokens, so awl keeps the shared one. The shared prompt then
  still asked for short reasoning and had no rules; the one with rules has not been measured against it.
- **Effort `xhigh`.** Glimmer's own default and its highest level, for problems where depth
  matters more than time; other models get `medium`. `/effort` wins, then `--effort`, then `AWL_REASONING`, then the profile. Glimmer knows `low`, `medium`, `high` and `xhigh`. With another value
  (`minimal`, `none`) awl uses `xhigh` and says so once; nothing stops, and a model you switch to gets your value as
  written. `/effort` changes it without restarting awl, for the session only; `/effort default` returns to the
  setting awl started with. When a server refuses the effort, awl leaves it out until the next `/effort LEVEL` or
  `/effort default`, which is sent again.
- **Effort `low` where awl asks for no thinking**, since Glimmer's thinking cannot be switched off: `AWL_THINKING=off`,
  the request after `AWL_THINK_MAX` or a reply cut off mid-thought, the report at a deadline or a spent token budget,
  and the summary in a session that is not saved. This holds for an effort you set too; with the effort `off` they send none.
- **Text that overrides the effort.** Glimmer's chat template takes `Reasoning strength:` or `Reasoning effort:`
  anywhere in the system message over the effort in the request. When a prompt file, an `AGENTS.md` or a skill's
  description has those words, awl names the file once and leaves the text as it is.
- **Sampling is left to the server.** Meta's temperature 1.0, top_p 0.95 and top_k 64 come with the checkpoints and
  GGUF files, so a server uses them when a request names none, and awl names none.

`AWL_PROFILE=off` sends what a model without a profile gets: effort `medium`, any effort you name.
Together with `AWL_REASONING`, which changes the effort alone, that is enough to compare the two. A file in
`AWL_PROFILE` takes the profile's place, so the effort is `medium` again, and one you name goes out as written.

## Names in new Go tests

In Go every top-level name in a package's test files is shared by all of them. When an unattended run adds a test file and
another change adds a test or helper of the same name, the tests of that package no longer build, though both changes are
right. So when `awl -p` is about to end and the run added a file ending in `_test.go`, awl asks the model, once, to
rename what is not named the usual Go way yet: a test is `TestSubject_Case`, a helper, type or variable starts with the
subject of its file in lower case (`retryQueueFixture` in `retry_queue_test.go`). `TestMain`, `init`, `main` and `_` stay as
they are, as do examples (`ExampleParse` says what it documents) and all of `export_test.go`. An ending such as `_linux` or `_amd64` is not part of
the subject. awl also asks for the final answer again, in full, since the new one takes the place of the old.

- **The answer that stands** is on stdout, the one from before on stderr, with the progress. For that, awl holds the text of a
  reply that it may give back until the reply is complete; text beside a tool call goes to stdout as always. With
  `--output-format json` the one from before is only in the session file. When no whole reply comes to awl's message, the answer
  from before stands. Once the model has gone back to work, the run ends as any other, and when it brings no answer after that,
  `awl -p` prints the one from before.
- **When not.** A session with a person, a background agent and a subagent are not asked; nor is a run near its step limit,
  its deadline or its token budget. A file that was there when the run began does not count, also when it was changed or moved, nor does
  one in `testdata`, `vendor`, `node_modules`, a folder whose name starts with `.` or `_`, or another git repository inside the project,
  nor one that git ignores.
- **Only the folder awl runs in**, and those below it: started in a subfolder of a repository, awl does not see a test file added elsewhere in it.
- **How awl knows.** It lists the project's `_test.go` files before the model's first tool call, and again before each
  request after that. A listing that takes too long (0.5 s for the first, 0.1 s later) ends this for the run, and nothing is asked. A test file that a
  command brought in from elsewhere, such as by `git pull`, counts as added.

## Long sessions

- Old tool outputs stay as they are, so the server's cached prompt prefix holds until the context reset,
  the only thing that frees room. `AWL_ELIDE=on` trims them once the prompt passes 60% of the window
  (never the checklist); each trim edits an old message, so the server rereads the prompt from there.
- While awl runs, the session is
  also kept as plain text, `view-<pid>.txt` next to the session files (each message starts with a line
  `{"n":<line in the session file>,"role":…}`; the model's commands can read this one file, read-only;
  removed on exit). Trimmed outputs say where they are in the view (`read it there (offset=…,
  limit=…)`), every tool result ends with the run's time and the context used (the server's last count and an estimate of what came since, this result included; before any count, bytes / 4), and at 85% (`AWL_RESET_AT`; or when
  the server says the request is too long: a 413, or a 400, a 422 or an error event in the stream that says so;
  again on the next such answer, while each reset shrank the context, up to 3 in a row) awl starts a fresh context with no model request: the task (whole, or its start and end when it is long, as below) and in the same message one note naming the view, the [plan](#plan-mode) you approved last (at most an eighth of the window), the checklist, the files
  read and changed, the user's messages since the task that would be dropped (the newest of them whole, or when awl estimates it at over a third of the window by its start and end, with the lines of the view that hold all of it: the estimate is by words, so by the server's count the limit falls between a quarter and a half of the window; the earlier ones in 16 KB together, less
  in a window under 32K tokens: a long one by its start and end, the oldest dropped first), and the newest messages. A resumed session starts from the server's last
  count in its file (with none, from bytes / 4); one that is already over the reset point does this before its first request.
- A burst of large results does not overfill the window. awl estimates each result as it arrives, and when the
  next request would leave less than 5% of the window, or too little for a useful reply (4096 tokens; a sixteenth of a
  window under 64K, at least 1024 from 8K up; `AWL_MAX_TOKENS` when that is less), it starts the fresh context before it sends, with the newest reply and
  all its results in it. Results that do not fit even there are cut in the middle, in the order of the calls (a
  small one stays whole): the result says how much is left out and the lines of the view that hold it
  (`[awl: 41200 bytes of this result are left out here: … read on there (offset=…, limit=…).]`). With no view
  (a session that is not saved) it says to run the call again for a smaller part. The session file always has the whole
  result. Images are not cut: when the server refuses a request as too long and nothing else can go, they are
  left out with a note. A line of over 2000 bytes in the view needs a command to read whole (`cut`, `python3`).
- From 10 points below the reset point (75%) one tool result tells the model, once per context, that room is
  tight and to note its progress. A burst that fills the window in one step resets without it.
- Some servers refuse a request when the prompt and the reply limit (`max_tokens`) together pass the window. After such a
  refusal awl sends the same messages once more with a lower limit: the room that is left when the server says how long the
  prompt is, else the least useful reply (also when the server stopped counting where the prompt no longer fit, as vLLM
  does). Only when that is refused too, when the room left is less than the least useful reply, or when the prompt alone is
  too long by the server's words or count or by awl's, does it start the fresh context. When nothing can be dropped, as with
  one long prompt, awl asks for the little room that is left, if the server says exactly how long the prompt is.
- A server that does not report its window has to refuse one request before awl knows. When the refusal names the
  window, awl keeps to it for that model and says so, also when it is under `AWL_CTX`; `/model` to another model goes
  back to that one's own window. A number that cannot be right (too small for the system prompt) is not
  used, and one under a prompt the model has taken only when the prompt itself was refused: the server may have started
  again with a smaller window. awl tries it once more, in the next prompt that would pass it, and forgets it when
  a longer request goes through. When the refusal says neither the window nor
  that the request is too long, the run fails: set `AWL_CTX`.
- The note carries progress. The changed files are those written or edited, and the files read in the project
  (not in awl's own sessions folder; both compared as real paths, links followed) whose time stamp is after awl started, so a file a command changed (a
  heredoc, `sed -i`, a script) is listed. Not listed: a file a command created that the model never read, and
  one a command wrote with its old time stamp kept (`cp -p`, `tar x`, `rsync -a`). The model's newest words
  among the dropped messages (its text, or its reasoning when it wrote none) come last in `<last-progress>`,
  introduced as quoted words, not instructions, up to 400 bytes, cut at the front, with the note's own markers in them defused. The lists hold up to 64 files each.
- In a session that is not saved there is no view: at the same points the model instead summarizes the work and awl continues from the task, the summary, the plan you approved last, the checklist, the user's messages since the task and the newest
  messages.
- Transient model errors (connection loss, a reply that ends without a `finish_reason`, `[DONE]` or its token usage after the last piece, or whose `finish_reason` is `error`, `abort` or `insufficient_system_resource`, 408, 425, 429, and every 5xx but 501 and 505, so 529 overloaded too; once the run has had a reply, also an answer that is not valid HTTP) are retried with backoff (1, 2, 4, 8, 16 s), or after the wait the server names in `Retry-After` / `retry-after-ms` or in the error's text (`try again in 1.5s`), when that is longer (up to 600 s; a longer one fails at once). An error whose code says the quota or credit is spent (`insufficient_quota`) is not retried. Nor is a 500 from a chat template's exception (llama.cpp's `Jinja Exception`): the same request raises it again. One on a request without thinking that carried `reasoning_effort` is sent once more without the effort (`AWL_REASONING`). A reply cut off mid-stream (the connection lost, an error event) is retried too, whole: nothing of it is kept or run, and the note says the text shown so far is dropped. At a terminal, `awl -p` that has printed some of its text fails instead, as it cannot take the text back; to a pipe or a file it writes each reply only once it is whole. A server that goes away after the run has had a reply (no connection, or HTTP 502, 503 or 504) is waited for as long as `AWL_TIMEOUT` says, 10 minutes by default, unless `AWL_RETRIES` is set ([settings.md](settings.md#all-settings)). No tool call of a reply that failed runs, even one that came whole: the server says the reply is broken, so more calls may be missing. A `finish_reason` of `content_filter` is not retried: the run fails and says so; any other value ends the reply. After a failed connect the server's name is looked up again. Ctrl-C stops a wait, that lookup's too.
- A reply with no text and no tool call (an empty one, or one whose answer stayed in its reasoning; a tool call
  left in its reasoning is the next case) does not end the turn: the same request goes again a second later with nothing added, twice at most; a third ends the
  run as failed ("no answer was received"; `-p` exits 1), not as done with an empty answer. An empty
  reply may also mean that the model waits for its background job. So where awl waits for jobs (`-p`, `--bg`, subagents) it
  first waits, after each empty reply, as after an answer: 30 s for bash jobs, 10 minutes with a background agent. A job that
  ends in that time wakes the model with its notice, and the count starts again. If none ends, the empty reply counts and
  the request goes again: a long build costs at most three requests (about 90 s), then the run fails. If `AWL_DEADLINE`'s stop point comes
  during the wait, awl asks for the final report. When the model had already answered (text, no tool call) and only awl's
  notices about jobs or agents came after that, awl asks again twice all the same (that answer may have been waiting for them);
  after the third empty reply the answer stands and the run ends as done. So it does when the deadline's stop point, the token
  budget or a server error comes before awl has asked twice more, or right after such a notice (the latter not once awl has asked
  for [other names in new Go tests](#names-in-new-go-tests) in that run). A reply of thinking alone that was cut
  (at the token limit, by `AWL_THINK_MAX`, for a loop) takes nothing from that answer; one that brought text or a tool call does, cut
  or not. The answer that stands is what `awl --sub` prints and what `--output-format json` gives as `response`. awl first waits for
  the jobs that still run, as after any answer. In the TUI an empty reply beside a running job gives the prompt back.
- A reply with no tool calls whose text ends with one (the server's tool-call parser missed it: `<tool_call>{"name": …}</tool_call>`, GLM's `<tool_call>NAME<arg_key>…`, `<function=NAME>…</function>`, Mistral's `[TOOL_CALLS]NAME[ARGS]{…}`, or a JSON object or array alone on its lines or after `[TOOL_CALLS]` or `<|python_tag|>`, fenced or not, with `name` and `arguments` (or `parameters`), naming a tool awl offers or an MCP server's; or, with no text, its reasoning ends with one, unless `AWL_KEEP_REASONING=0` keeps that from the model: such a reply is an empty one) is not taken as the answer: nothing in it runs, and awl asks the model to make the call through the tools interface or give its answer again. A third such reply in a row fails the run with a note about the server's tool-call parser. An example followed by prose, a `<tool_call>` example in a code fence, a tool's schema or a JSON answer without `arguments` or `parameters` is still an answer; an answer that must end with call-shaped JSON should end with a line of prose after it. The session file gets a `text_call` record each time.
- A reply stuck repeating itself (local models loop most in their reasoning; a Qwen reply once ran 69K tokens) is stopped as it streams instead of running on to the token limit: when the reasoning or the text, before any tool call, ends with the same block of 200 bytes or more said at least 4 times back to back over 4 KB or more, awl closes the connection (the server stops generating), keeps that reply up to the block's first copy, and tells the model it was repeating itself and to go on. After a loop in the reasoning the next request asks for no thinking, as after `AWL_THINK_MAX`. A third such reply in a row fails the run (`-p` exits 1). Text that repeats lines but not a whole passage word for word (a table, similar lines of code, a log quoted once) is not a loop; text made of a unit under 200 bytes said over and over (one line or one byte, a JSON array of one object, a blank grid) passes for one only past 16 KB. A tool call written as text over and over is answered as a call written as text (it did not run), not as a loop. Under `awl -p` the looping text already printed stays on stdout (`--output-format json` gives only the final answer). A repeating bash command that has already reached the Linux limit for one argument (32 pages including the terminating zero) also stops the stream. This check recognizes the literal `command` key in any field order and counts escaped characters conservatively. So does a bash call once its arguments end with 16 KB or more of one block of at most 8 KB repeated exactly, or with 256 KB or more when the block has a line break in it (equal rows); a call to any other tool, where a wrong stop would cost a file or a prompt, needs 256 KB of either; shorter runs of zeros, spaces or equal lines, and rows that differ, are data and run as sent. A call that the token limit cut while it repeated itself is treated the same. No tool from that reply runs, nothing of it is sent back, and the model is told to make the call again without the repetition. The session file gets a `repeat` record each time. `AWL_REPEAT=off` turns this off.
- Commands the model runs never see `AWL_*` variables (so not the API key).
