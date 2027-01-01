# Changelog

Releases are tags `vX.Y.Z` on `main`; each attaches `awl-linux-x86_64`, `awl-linux-aarch64` and
`SHA256SUMS` (docs/releasing.md). Before 1.0 a minor bump may break the embedding contract
(docs/embedding.md); a patch release never does. Entries for the next release are also in `changelog/`.

## Unreleased

## v0.13.0

- **In your home folder awl now starts in Supervised:** it asks before each command and file change. Before, it started in Auto there, commands could change
  any of your files, and `/undo` did not bring them back. The same holds for a folder that contains your home folder, for `/`, for awl's own state folder, and for a
  subfolder of a home folder that is itself a git repository. A mode you set (`AWL_MODE`, `--dangerously-skip-permissions`) stays, and awl says what
  it allows there. `awl --bg` started there by hand waits for your answers too, and says so on stderr: a script sets `AWL_MODE=auto`.
- **In an editor (`awl acp`) a session in your home folder starts in Supervised too,** and its first answer says why. Before, it started in Auto. To keep that, set `AWL_MODE=auto`
  in the editor's entry for awl, or pick Auto in the editor. With `AWL_SANDBOX=off` the first answer now says, in every project, that there is no sandbox ([docs/acp.md](docs/acp.md)).
- **`awl -p` in your home folder needs a mode now.** Without one it stops before its first request, with exit status 2 and the reason on stderr and in the JSON result. It ran in Auto there before. **A script or a benchmark that
  starts awl in a home folder, in `/`, or in a container's `/root` sets `AWL_MODE=auto`** and runs as before. The same holds for awl without a terminal, and in any project whose `AWL_SANDBOX_WRITE` names your home folder
  ([docs/safety.md](docs/safety.md)). In every other project nothing changes, with `AWL_SANDBOX=off` neither: `awl -p` only says in one line on stderr that there is no sandbox.
- **agy asks you.** When Antigravity's agy needs a permission its settings do not give (a file outside the project, a
  command), the question now shows in awl, with the command or the change, and a yes lets agy go on. Before, agy
  declined the step by itself. Auto asks too; Plan mode refuses, and so does `awl -p` in every mode but Full access
  ([docs/agy.md](docs/agy.md#what-agy-asks-for)). In Supervised, agy now asks before each of its edits. This needs an agy
  with `agy acp`; an older one runs as before.
- An agy call in which agy was refused a step is a failed call, also when agy ends with an answer, and the model is told
  what agy was missing and not to change agy's settings.
- **The ← view says how far each session is.** A session has a second row: `4 of 7 · add the tests` from the model's
  checklist, the lines it added and removed, and the pull request it opened (`+104 −4 · #528`). They stay after it ended,
  and go on counting when it is continued. The preview adds the branch, how full the context is and the pull request's link. awl asks no
  server for any of it ([docs/using.md](docs/using.md#background-agents-)).
- **The agents view (←) shows a conversation as the prompt does.** Its preview had one color, dropped the formatting of a reply and
  cut every call to one row. Now it has headings, bold text, colored code and tables, each call with how it ended and how long
  it took, and the lines an `edit` or `write` changed, all laid out between words for the width of the preview
  ([docs/using.md](docs/using.md#background-agents-)).
- The output of a background job, expanded in that view, breaks between words too.
- **Shift-Enter starts a new line in the prompt,** as Alt-Enter and Ctrl-J do. It sent the message, or did nothing. The terminal has to tell it from
  Enter: Ghostty, Kitty, foot, Alacritty, WezTerm and xterm do when awl asks; tmux needs `set -s extended-keys on`
  ([docs/using.md](docs/using.md#keys)).
- Tab closes a long paste that Tab opened: it is one item in the prompt again. The line under the prompt says so while the
  cursor is in its text. Before, nothing closed it ([docs/paste.md](docs/paste.md#a-long-paste-is-one-item)).
- **Words stay whole after a resize.** Inline, a narrower window cut the rows of a reply, a command, a diff, code or a table in the middle of a
  word, and a wider one left commands cut with `…` where there was room. When the window has stood still for a moment, awl lays all of it out
  again for the new width, at the prompt and while the model works, without clearing the screen. What has scrolled off stays as the terminal
  wraps it; full screen (`/full`) wraps the whole conversation. In tmux two things stay as the terminal wraps them, so that nothing is printed
  twice: text above and including a row that wrapped with double-width characters, and text printed before the window became too short for
  what awl shows while it works ([docs/using.md](docs/using.md#the-screen)).
- **A narrow window shows more of a command.** Under 80 columns a command, a path, a line of a diff and a line of output go on in
  further rows, broken between words, up to 3 (4 under 50 columns), instead of ending after a few letters.
- In a narrow window, such as a phone's, the rows of a long line of code in a reply end between words and go on further in than
  the line starts, or under a list item's text. They were cut in the middle of a word and went on at the edge.
- **A tool call no longer looks like a reply.** What a call does (`run`, `read`) is bold and in the accent color, and its
  command or path has the color of code. A long command goes on to the window's edge instead of being cut at 100 columns;
  replies still wrap there ([docs/using.md](docs/using.md)).
- **No more empty rows between a reply and the calls after it.** Some models end their text with several line breaks,
  and awl printed each. A run of blank lines is now one, and none at the end of a reply; code blocks keep theirs.
- **A pane made wider no longer shows one row of a reply at full width.** Text after a word longer than the row starts a
  new row, so the terminal has nothing to join to it when the window grows.
- **A reply after one that ended on a code block keeps its first line.** When the closing fence was the last thing the
  model sent, awl took the next reply's first line for the rest of that fence.
- **The owl no longer stays on the screen in Herdr after awl ends.** In a pane of Herdr the startup owl stood over the
  shell's prompt after Ctrl-C until you typed `clear`. awl now takes it away when it ends, and on Ctrl-L. In Ghostty and
  Kitty it stays in the scrollback with the text, as before.
- A string or comment that goes on in the next row of code, or of a whole diff, keeps its color there. In shell code the name of each
  command is colored, and ordinary words among its arguments no longer are; with 16 colors, so are calls in every language.
- `*text*` in a reply is in italics; its stars showed as typed.
- With `--full`, a long indented line no longer leaves an empty row above it, the later rows of code start under its first, and a word
  that ends at the window's edge stays in its row.
- The row that ends a turn leaves out what does not fit, whole, and no longer stops in the middle of a word.
- **The README shows both Terminal-Bench 2.1 results, and how each was made.** v0.12.0 solved 64 of 88 tasks (72.7%), where a build from before v0.7.0 had solved 76 (86.4%). More than awl differed
  between the two runs, so the difference cannot be put down to any one change ([docs/terminal-bench.md](docs/terminal-bench.md)). The README no longer ranks awl on the leaderboard.

## v0.12.0

- **A run waits for a model server that starts again.** Once a run has had a reply, awl keeps asking a server that takes no
  connection or answers HTTP 502, 503 or 504 for as long as `AWL_TIMEOUT` says (10 minutes by default). It gave up after 31 s,
  less than many models take to load. A set `AWL_RETRIES` is still the exact number of retries, and a server that never
  answered is still given up after 31 s ([docs/settings.md](docs/settings.md#all-settings)).
- In `awl --full` the `compact` view folds finished steps into one row, `+ 2 commands, 2 thoughts`. A click opens them in place, and a click on a step
  opens its window. What fails never folds ([docs/using.md](docs/using.md#steps-that-fold)).
- A thought opens in a window, whole, as a tool call does: with a click on its row in `awl --full`, or with Ctrl-X and then ←
  ([docs/using.md](docs/using.md#a-tool-call-in-a-window)).
- `awl -p` sends its first request about 5 ms sooner, which was more than half of its start. It tried on every run whether the sandbox can start;
  now it tries again only after a restart of the machine, or when bubblewrap or the kernel's settings for it have changed. Where the sandbox
  does not start after all, commands are refused as before, and the next run tries it again
  ([docs/safety.md](docs/safety.md#running-awl-in-a-benchmark-or-ci-container)).
- The row that ends a turn names the model and the mode and says how fast the model was: `done · 3 calls · qwen3.6 · Auto · 278 tok/s`. The speed counts
  the time the model generated, not the tools or the wait for the first token ([docs/using.md](docs/using.md#the-screen)).
- The speed in the `behind` view no longer runs to absurd numbers when a reply arrives in one burst, and is left out when the token count is an estimate.
- `/approve safe`: where awl would ask (Supervised, Auto-accept edits, and Auto for a command that asks for the network), every git command
  with the network asks (`git fetch`, `pull`, `push`, `clone`, and `git status` too), as does every `gh` command, which can start git, since a
  repository's settings can name programs that git starts. The question says so, and how a git
  command that needs no network runs unasked. `git push` asks without the network as well. With `awl -p` they are refused: fetch before you
  start it. A background agent waits for your answer in the agents view. In Auto with `/network on`, and in Full access, git runs without
  this question, as before ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
- `/approve safe`: an install with the network asks (npm, pnpm, yarn, bun, pip, uv, poetry, gem, composer, mise,
  `go install`), since the project's files can say what it runs. So does what else these tools read the project for, such as
  `npm view`, `npm audit`, `uv lock`, `go build` and `go list`, and `cargo search` and `--version` of yarn, pnpm, cargo and
  rustc. With `awl -p` they are refused where awl would ask; a background agent waits for your answer. Without the network they run as
  before ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
- `/approve safe`: every `go` command with the network asks (`go get`, `go vet`, `go mod download` and `go mod tidy` too), since `go.mod`
  can name another version of Go, which `go` then fetches and runs.
- `/approve safe`: with the network a program runs unasked only where awl is sure that `PATH` leads to it: a script, what a version
  manager chooses, and a name that commands could give to another program ask. All programs ask where commands can write the settings
  that they read, or awl is not sure that they cannot, for example when the project is the home folder.
- `/approve safe`: `curl` and `zig fetch` run without a question only when every address of the host's name is known and
  public, IPv4 and IPv6, in `/etc/hosts` and from each of the first three nameservers in `/etc/resolv.conf`. An answer that is cut
  off, damaged, missing or without an IPv4 address asks, and so do `ndots` above the number of dots in the name and `curl -6`.
  Before, the first IPv4 address decided ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
- **A project's `AGENTS.md` that leads to a file hidden from the model is no longer sent.** The same goes for a skill or prompt file of the
  project. A command could make such a link in a subfolder, and awl sent the file's text at its next start or to a subagent. awl names the file it left
  out. If your project's `AGENTS.md` is a link into your home folder, `AWL_SANDBOX_HOME` with that folder brings it back
  ([docs/safety.md](docs/safety.md)).
- **A file system mounted while awl runs is read-only to commands**, like those that were there before, unless it is in a folder they may write. On hosts
  that share their mounts (systemd's default) commands could write to it, also to a private one ([docs/safety.md](docs/safety.md)).
- Where `/run/user` is there when the sandbox starts (systemd makes it at boot), all of it is hidden from commands, not only `/run/user/UID`. A login
  while awl ran could put a new folder there that commands saw, with its sockets ([docs/safety.md](docs/safety.md)).
- Two awls with the same pid, in containers that share one state folder, no longer use one session view: each model could read the other's
  conversation there. An awl also no longer removes the view of one that runs in another container.
- The binary is built with runtime checks: when a number overflows or an index is wrong, awl stops with `awl: panic: …` and exit code
  134 instead of going on with bad memory. It is larger for that, 3.6 MB on x86_64, and takes about 1 MB more memory
  ([docs/releasing.md](docs/releasing.md#runtime-checks)).
- **After a failure of its own (`awl: panic: …`, exit 134) awl cleans up.** It stops the command that runs, also one of yours
  (`!`), and the background jobs, and writes the part of the conversation that a full disk had held back, if there is room
  again. The terminal is put back also when awl fails a second time on the way. The cause stands on a row of its own, and only
  plain lines follow it. With `AWL_SANDBOX=off` some of what ran can go on, for example when the host process of `awl acp` fails
  ([docs/embedding.md](docs/embedding.md)).
- A damaged certificate or record from an https server ends only that connection, not awl: a damaged certificate is a TLS error, after
  the handshake awl tries again as after a lost connection. fetch fails and the session goes on.
- **`/undo` no longer passes over a turn whose commands awl did not record.** After a background job, a command in your home folder or a
  snapshot that failed, it undid an earlier turn that you may have wanted to keep. Now the first `/undo` changes nothing and says why, and
  the next one goes on to the turn before; `/rewind` names such commands too ([docs/safety.md](docs/safety.md)). The same holds after a
  write over a file too big to keep, and after a command that made, changed or removed a file over 16 MB: awl names the file. When git fails at `/undo` twice, awl gives that turn up and no longer undoes an earlier one in its place.
  It still cannot see a change to an ignored file. So when the turn that `/undo` undid was not the last one, it says so and shows you the start of its prompt.
- `/undo` says "nothing to undo" only when that is so, no longer when git failed or no copy could be made.
- **One git error no longer ends the recording of commands for the rest of the session**, as next to a build that makes and removes files. awl tries again
  with the next command, stops after three failures in a row, and says when it stops and why. With `AWL_CHANGES=on` the command's result says when awl could not see what changed.
- awl takes no more snapshots for `/undo` when the disk is almost full or a folder's store is over 2 GB, and says so. Before, they went on until
  the disk was full.
- `/new`, `/resume` and opening or forking another session in the agents view stop and say so when a full disk holds back the end of the
  conversation, which they dropped before; the same again at once leaves without it.
- **`awl -p` to a pipe or a file asks again for a reply that was cut off**, as `--output-format json` did; the run failed. So it
  writes each reply once it is whole, not piece by piece ([docs/embedding.md](docs/embedding.md)). At a terminal nothing changes.
- One damaged HTTP answer in the middle of a run is asked for again; the run ended with `stream failed: Http`.
- `AWL_KEY_CMD` that fails once during a run no longer ends it, and Ctrl-C while the command runs ends the run (exit 130), which
  went on.
- A name server that cannot answer for a moment (SERVFAIL) is asked again after a second; awl did not start.
- Without `AWL_MODEL`, a server that is still loading is told from one that has no model: awl says which HTTP error it answered.
- Once the reply has begun, `AWL_TIMEOUT` also ends a request whose server sends keep-alives or empty pieces without a pause between them.
  Before that they still count as data, since a long prompt can take longer; `AWL_DEADLINE` then ends the request, `AWL_TIMEOUT` seconds after
  it, now also when they come without a pause ([docs/settings.md](docs/settings.md)).
- TLS records without content no longer count as data, and a TLS handshake, the reply's headers and what follows its last piece each get
  `AWL_TIMEOUT` as a whole. A server that sent one of these without end held awl for as long.
- SIGINT and `AWL_DEADLINE` end an `awl -p` whose stdout or stderr is a full pipe that nobody reads. awl waited for good
  ([docs/embedding.md](docs/embedding.md)).
- `awl -p` started with stdin and stdout closed ends with exit 1, as nobody gets the answer. It could end with exit 0, and
  text for stdout or stderr could go into the session file or the connection to the model server.
- When `x` or Ctrl-C stops a command and something it started runs on in a session of its own (`setsid PROG >log`), awl says so to you and to the
  model, with the pid of each (of more than three, the first three and how many more). It said only that the command was stopped. A process whose
  parent has already ended (`(setsid PROG &)`) is named only in the default sandbox, and only when nothing else can have started it; with
  `AWL_SANDBOX=off` awl cannot tell ([docs/using.md](docs/using.md)). For a command with `setsid` in it, the line that says how to stop it names this limit too.
- Where there is no `pkill` (an image without procps), the command awl names to stop a background job now reaches everything in the job's
  session, also what `timeout` runs there, and signals each process once. It was a `kill` that missed them.
- A command that could not start because the sandbox got no process for it (a limit on processes) says so. The result was only `[exit 126]`.
- awl no longer refuses to start now and then, saying that one of its settings files has a second name where commands can write, because
  another program removed a folder in `/tmp` just as awl looked through it. Only a settings file with more than one name was affected.
- An `AGENTS.md` that is a named pipe no longer holds up the start.
- `write` refuses a named pipe instead of putting an ordinary file in its place, and `awl -p` keeps no old text of the files it
  writes in memory.
- In `awl --full` the view goes on following the newest output when finished steps fold, or when you fold a row at the end while
  output arrives. It could stop there and show `rows · PgDn` ([docs/using.md](docs/using.md#steps-that-fold)).
- In `awl --full` a view scrolled up keeps its place when finished steps fold, also when they took up more rows than you had scrolled.
  It went to the newest output and followed it ([docs/using.md](docs/using.md#steps-that-fold)).

## v0.11.1

- **awl works inside Zed, JetBrains IDEs and other editors that speak the Agent Client Protocol.** The editor starts `awl acp`, and
  awl's answers, commands, diffs, plans and questions show in its agent panel; modes, cancel, images, saved sessions and the
  editor's own stdio MCP servers work too ([docs/acp.md](docs/acp.md)).
- **Commands cannot change a project's `.zed/settings.json` and `.zed/tasks.json`**, which name programs Zed starts, and `write` and
  `edit` ask first, as with the same files of other editors.
- With `/approve safe`, a web or git address asks when programs could read another host in it than awl does: a `?`, `#` or
  second `@` before the first `/`, and in an ssh address also a `[` or `%`. The host awl looked up could be another than the
  one the program connects to. `https://a.com?q=1` asks too now; `https://a.com/?q=1` runs as before.
  A Go path with a `\` or with `..` after its host asks as well, and a package name that no registry has, such as `@a.com/b/c`
  ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
- A descriptor that whoever starts awl left open (`awl 9<~`) no longer reaches the model's commands: through a folder's they
  could open files outside the sandbox. Subagents, MCP servers, `AWL_KEY_CMD`, `AWL_ADVISOR_CMD` and the other programs awl
  starts do not get it either: `AWL_CA_FILE=/dev/fd/9` no longer works for a subagent, a path does. awl itself keeps it
  ([docs/embedding.md](docs/embedding.md)).
- When awl itself fails (`awl: panic: …`, exit code 134), it puts the terminal back once, and the line says the first cause.
- A security problem can be reported in private: [SECURITY.md](SECURITY.md) says how.

## v0.11.0

- **`/plan TASK`: the model plans first, and asks before it changes a file.** It hands in its plan with a new tool,
  `propose_plan`. awl shows the plan and asks: `y` carries it out in Auto, `m` in Supervised, `n` takes your words on what to
  change, `e` opens it in your editor. The plan is kept beside the session as `.plan.md`; `/plan` shows it. The tool is only in the
  terminal UI: `awl -p`, background agents and subagents send the requests they sent before. A saved prompt or a skill of your own named `plan` now
  needs another name (a skill also runs as `/skill:plan`).
- **The approved plan survives a context reset.** The fresh context has it next to the checklist, up to an eighth of the window, and says
  when Plan mode is still on.
- **The model can ask you a question with 2 to 4 options.** A number picks one, `t` takes an answer of your own. It does so with a
  new tool, `question`, in every mode of the terminal UI.
- **Plan mode looks around without asking.** A command, and a subagent, run without a question in Plan mode while the
  sandbox lets them change nothing of yours and gives them no network. With `AWL_SANDBOX=off`, `AWL_SANDBOX_NET=on` or
  an `AWL_SANDBOX_WRITE` folder they ask as before; `network: true`, `fetch`, MCP calls and agy always ask.
- `e` at an approval question asks the model about the request before you answer it: `⏎` alone asks why it is needed, what it does and what
  could go wrong, or type your own question. The answer stands above the question as the model's words, which awl does not check, and
  the request waits unchanged. The exchange is not part of the conversation; its tokens count. At a plan `e` opens your editor instead, and a
  question of the model's own has no `e` ([docs/using.md](docs/using.md#the-screen)).
- `e` in the agents view (←) asks the same of a background agent that waits for your yes: its model's answer comes under the question, and
  the agent goes on waiting. `y`, `d` and `x` count at once, also meanwhile ([docs/using.md](docs/using.md#background-agents-)).
- A tool call opens in a window: the whole command, its output or its diff, and a copy button for each. Ctrl-X opens the
  running or last call, also while the model works; in `awl --full` a click on a call's row opens it. ← and → go to
  older and newer calls ([docs/using.md](docs/using.md#a-tool-call-in-a-window)).
- While the model works through a checklist, a bar shows how far it is, with a part for each item, and the item in progress shows
  the time since it became the current one. The row that ends the turn says how much is done (`plan 3 of 5`).
- The mark of a call, a thought or a subagent that runs turns while it does. `AWL_ANIMATE=off` keeps it still
  ([docs/settings.md](docs/settings.md)).
- A prompt that takes more than 8 rows, typed or pasted, shows its first 6 rows in the conversation once it is sent, and
  how many more there are. `/expand N` prints it whole; in full-screen mode a click on `Show more` opens it in place and
  `Show less` folds it again. The model gets the whole prompt as before. The views `detailed` and `behind` show all of it.
- `arena/run.py`, `arena/tb.sh` and `arena/overnight.sh` do not start when `AWL_CTX_MODE` is set and the awl they would run does not know
  it, and record the context strategy of each run ([docs/benchmarks.md](docs/benchmarks.md)). `arena/ctx_ab.py` names its rows by that record.
- With `AWL_SANDBOX=docker`, a program that gets its input from awl (`read`'s PDF tools) could lose what came after about
  256 MB and end as if all had arrived. All of it now arrives, and one that leaves more than 256 MB unread is ended, so that `read`
  says that it could not read the file.
- The warning about hidden files that git tracks ends a shortened list with `, ...` after a whole name.
- The doubts are gone: `AWL_DOUBTS` (`on` and `ask`), the status `doubt` of `todo`, the `Not settled:` part of an answer and
  `awl log SESSION --doubts`. They were off by default and led to no more solved tasks: of 21 benchmark tasks 11 were solved without
  them, and 11 with them, for 41% more tokens ([docs/benchmarks.md](docs/benchmarks.md#gaps-passed-over-in-silence-arenagaps)).
  **Remove a line with `AWL_DOUBTS` from `~/.config/awl/settings`: awl does not start with it.** In the environment it is ignored.
  The JSON output no longer has `doubts_asked` and `doubts_unseen`, nor a session's `end` record its `doubts_*` keys. A session file that
  has records of doubts opens as before.
- `arena/tb_report.py` and `arena/report.py` say that GitHub and Hugging Face were mapped to `127.0.0.1` only for runs with
  a record of it. They printed it for every result, imported ones too. Each run now records what `/etc/hosts` held as the
  agent started; the reports count verified, failed and unknown runs apart ([docs/benchmarks.md](docs/benchmarks.md)).
- `fetch` asks a second time when a host name leads to this computer, the local network or another address that is not public, and
  names it: `docs.example.com is 127.0.0.1: this computer`. The name is looked up only after your first yes, and awl connects to the
  address it named. Where `fetch` runs without asking (Full access, or Auto with `/network on` or without the sandbox) there is no second
  question either ([docs/safety.md](docs/safety.md)).
- `awl -p`: when the run added a Go test file (`_test.go`), the model is asked once, before the run ends, to give its tests and helpers names that
  another change is unlikely to add too (`TestSubject_Case`, `subjectHelper`). Two such names in one package break the build of all its tests
  ([docs/using.md](docs/using.md#names-in-new-go-tests)).
- More files in which other tools name programs to start are guarded: Gemini CLI's `.gemini/settings.json`, Codex's
  `.codex/config.toml` and `.codex/hooks.json`, and Dev Containers' `.devcontainer/devcontainer.json` and
  `.devcontainer.json`. The model's commands cannot create or change them, and `write` or `edit` asks you first, in Full
  access too. The files of pre-commit, lefthook and husky and `.vscode/settings.json` are not guarded; [docs/safety.md](docs/safety.md)
  says what they can do.
- An `AWL_MCP` that names the project's own `.mcp.json` is hidden from the model's commands, as the documentation says of every
  `AWL_MCP` file. They could read it, tokens included.
- Full-screen mode: a click while a reply comes in is no longer taken for a drag that copies the lines which moved under it.
- A yes to a network command holds for the files it names as they were when awl asked. If a background job or anything else changed
  `fetch.sh` after the question about `sh fetch.sh` was asked, nothing runs: awl names the file and asks again. It compares what is in the
  file too, not only size and times, and looks once more right before it starts the command's sandbox. A change after that look is not
  seen, and a background job can time one. While a background job that awl knows of runs, the question says that it can change that file
  ([docs/safety.md](docs/safety.md)).
- A server that refuses a request because prompt and `max_tokens` together pass the window no longer costs the context: awl
  asks once more with a lower limit, and starts a fresh context only when the prompt itself is too long. Dense text
  (base64, columns of digits) could bring a fresh context at nearly every step.
- A window that becomes smaller during a run is learned at the first prompt it refuses.
- A result that is cut a second time to fit keeps its last line, with the time and the context, whole.
- After a context reset or a summary awl's note goes in one message with the task, no longer as a second user message in a
  row. Some chat templates refuse that, such as those of Mistral-Nemo, and a run ended at its first reset.
- The log of a sandboxed background job takes 64 MB at most, like every other log: its first and last 32 MB. The job wrote
  the file itself, so a chatty server could fill `/tmp`. What a full disk did not take is now marked there too. The same
  holds for a background job in the terminal without the sandbox.
- A command that ends with `setsid PROG`: awl waits for PROG, gives its exit code, and stops it like any other program (the
  command awl names, `x`, Ctrl-C, the end of a run). It returned at once with exit code 0, and nothing stopped PROG.
  `setsid PROG &` still detaches. A stop misses PROG when it has a redirection, comes after a `&`, stands in an `if`, a
  loop, a function or brackets, or when the command has a `trap ... EXIT`. Not with `AWL_SANDBOX=docker`, nor in a command
  with `-$$` in it (`kill -- -$$`). A script or program that calls `setsid` itself, as a command's only program, gets
  "Operation not permitted" unless `setsid` is in the command's text; `PROG; exit $?` runs it.
- With `AWL_SANDBOX=docker` where awl cannot see the container's processes (awl in a dev container with the host's Docker
  socket, Docker Desktop): when a settings file of awl's, like `mcp.json`, is replaced while the container starts, awl starts another
  one before any command runs. Commands could write to the new file for the rest of the session. The container for
  `/undo` no longer makes awl forget such a change either.
- On a file system that does not report file types, awl finds a second name (hard link) in a subfolder for a settings
  file that it protects, and does not start. A command could write the settings through that name.
- `awl setup` turns off the terminal's echo before it asks for the key, not just after: a key pasted the moment the question showed could appear on the screen.
- Ctrl-Z while `awl setup` asks for the key: the shell shows what you type again, and after `fg` the key still does not show.
- In a container restarted with its `/tmp`, the names of awl's logs could all be taken: a background job then did not
  start, a command past its timeout was killed instead of kept as a job, and `fetch` saved no page. awl now goes on to
  the next free name.
- If the process that copies a timed-out command's output cannot start, awl says that it stopped the command; it said that
  the command goes on, and the command died at its next output.
- A bash command over 128 KB is refused with its size and the advice to put it in a script file, not told as `command not
  found`.
- `read` shows the text of files in `/proc`, whose size says 0; it said `(empty file)`.
- A command is no longer refused with "the sandbox did not start: … Can't create file at …" when a socket goes away twice in a row
  while the sandbox starts: awl looks again and starts it anew, up to six times.
- Stopping a background job, or a command past its timeout, now reaches everything in it, also what a `timeout` in the
  command runs: the command awl gives the model (now `pkill -s PID`; `kill` where there is no `pkill`), `x`
  in the ← view, Ctrl-C and the end of a run. The work went on while the model was told that the job had ended. A sandboxed job now
  gets SIGTERM and half a second to stop at the end of a run, as one without the sandbox does.
- `AWL_SUMMARY` counts every tool under its own name; past 16 names the calls of all others were counted under the latest one.
- ↑ and Ctrl-R no longer lose the text you were writing: ↓ past the newest prompt, or right after Ctrl-R, brings it back, and an earlier prompt you
  changed is still changed when you come back to it. ↑ pressed while the model works leaves your text alone when the turn ends.
- Ctrl-Z while the model works: awl turns off the terminal's focus, paste and mouse reports before it stops, so moving the mouse or changing the
  window no longer types into the shell. `fg` turns them on again.
- Enter while the model works queues the message also when the terminal reports its focus or cursor at that moment; it became a new line in the text.
- `edit`: when `old_string` is in several places, the error names their lines (the first five, then how many more) and says that `replace_all: true` changes them all.
- `edit`: `replace_all` in a call with several changes is refused with a clear error. Before, awl ignored it without a word. In an entry of `edits` it counts too.
- The agent tool's description says that a subagent can only read files when the sandbox is off. Before, it promised commands there too, and each was refused.
- The note that a command was repeated with the same result comes for a long output that was cut, too. Before, the new name of the log file in each result hid the repeat.

## v0.10.0

- `AWL_DOUBTS` is off by default; it was on in v0.9.0. On 21 benchmark tasks, one try each, awl solved as many without it (11)
  as with it (11), and it took 41% more tokens. The answer no longer gets a `Not settled:` part by itself:
  `AWL_DOUBTS=on` brings it back, and all that goes with it ([docs/using.md](docs/using.md#doubts)).
- Full access pushes without asking, within limits: to branches of the project's own repository, and `gh pr create` there. The default branch, force
  pushes, deleting a branch, tags, other repositories and changes of `.github/workflows` are refused. awl judges the push itself, so a hook or a
  script gets no further ([docs/safety.md](docs/safety.md)). One line names each branch that was pushed, or
  may have been when the host's answer did not arrive. With `/approve safe` on, what needs the login asks in Full access too.
- The session record and `awl log` say whether a yes or Full access lent the git login.
- `/approve safe`: a push names `HEAD` or a branch that is there or that the line makes; anything else asks (`git push origin pull/7/head` ran
  unasked, a branch called `notes/today` asked). Started below the project's top folder, a push also asks while another part of the same pipe
  or a background job can change files. `go build main.go` with the network no longer asks.
- When a model had answered and only awl's notice about a job or agent came after that, the answer now also stands when the
  deadline, the token budget or a server error comes right after the notice, and when a later reply was thinking alone and was cut
  or, with `AWL_KEEP_REASONING=0`, quoted a tool call. The run failed (#328).
- `awl --sub` prints an answer that stands. It printed nothing, or the error that came after it (#328).
- Ctrl-C while awl summarizes a session that is not saved, other than for the final report, ends the run at once (exit 130). It
  sent one more request, and could end with exit 0 or 1. After Ctrl-C in `/compact` the next prompt is no longer stopped (#328).
- The summary of a session that is not saved is no longer the `response` of `--output-format json` when the next request fails, nor
  what `/copy` takes after `/compact` (#328).
- Where bubblewrap is not installed, a subagent's refused command says so and how to go on. It said that the sandbox was
  switched off with `AWL_SANDBOX=off`, also when it was not.
- While the model settles its doubts, finished work is to stay as it is unless words of the task or the project's own
  code show that it is wrong, or it crashes or fails a test that was there before. awl tells the model once which
  finished files are different, and keeps them in the session's `end` record (`changed_late`).
- A doubt that the model closed with a command that failed or had not ended is told: in a note, in the session's `end` record
  (`evidence`) and in `awl log SESSION --doubts`. It stays closed, as a test of a refusal fails as it should.
  A command with a pipe (`make test | tail`) is `unknown` in the last two, whatever its exit code.
- Doubts of a killed run are still there when the run that goes on from it is killed too, before awl gave them back.
- `arena/atif.py` keeps every tool result of a reply. When a mode, job or other record stood between two results, it dropped the
  later ones and listed them as missing.
- `arena/tb_report.py` accounts for every trial of a Harbor job: below each score it says how all attempts ended, passes over all
  of them, and how many planned trials are missing. Unfinished trials were left out without a word, and a cut-off
  `result.json` stopped the report. The score itself is counted as before
  ([docs/benchmarks.md](docs/benchmarks.md#reading-a-result)).

## v0.9.0

- In a pane of Herdr (0.9.2 or later) awl shows as *working*, *blocked* (a question waits for you) or *idle*, with nothing to
  install. Herdr did not know awl and showed no agent there. awl sends its state and nothing of the conversation, and never waits for
  Herdr ([docs/using.md](docs/using.md), [docs/safety.md](docs/safety.md)).
- `/effort [LEVEL]` changes the reasoning effort for the session, from the next request on, without restarting awl:
  `off` sends none, `default` returns to `--effort`, `AWL_REASONING` and the profile, and no argument shows the
  current one. A background agent or subagent started afterwards inherits it. After a server refused an effort,
  `/effort` says so, and the next `/effort LEVEL` or `/effort default` is sent again.
- The agents view deletes the session its question was about. When the list changed while it waited, `y` deleted the one selected
  then, also the conversation at the prompt; and a session that another awl had started on meanwhile is now kept.
- `AWL_TIMEOUT` over 2097 seconds is kept; 2098 gave up after less than a second, 3600 after 25 minutes.
- awl no longer hangs at the first command when `~/.gitconfig` has very many `safe.directory` or `filter` lines, and settings
  after the first 16 KB of them, such as your name, reach the sandbox.
- Typing `/` at the start of a prompt opens the commands under it, as `/` after a space opens the skills: the
  built-ins, the prompt commands and the skills, filtered as you type. ↑↓ choose, Tab fills the highlighted
  one in, Esc closes. Enter runs a name typed in full, as before; on `/` alone, on part of a name, or after ↑↓
  to another name, it fills in the highlighted one. Tab on `/` alone, on a name that nothing matches, or with
  the menu closed opens the picker. A paste opens nothing that Enter could fill in: it stays text.
- `fetch` resolves `.` and `..` in a redirect's address, and a redirect that is only `#part` stays on the page (#358).
- A subagent or advisor whose prompt could not be written whole is not started; it got the first part as if it were all. An advisor
  whose model name is too long is not started and uses up none of the prompt's calls (#358).
- Tab after `@` completes to what every matching name in a folder starts with. In a folder with many names it looked at the first few
  only, and could type a letter that led away from the others (#358).
- MCP servers and the model's commands get every variable meant for them, also where there are over 1,000 (#358).
- `AWL_APPROVE=safe`, or `/approve safe` in a session: a command that awl knows to destroy nothing runs without a question, with the
  network too: `git fetch`, `pull` and `clone`, installs, reads with `gh` and `curl`, an ordinary `git push` that needs no login. A forced push, a deletion,
  publishing a package, a request that writes to an API, the project's own code with the network (`make`, `npm test`), what needs your git login and whatever awl does not know still ask, and the question says why. Off by default
  ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
- A command that prints a lot is read up to four times as fast: awl copied its output a byte at a time. What the model gets is the same.
- Text typed ahead while a reply streams costs much less CPU in a wide terminal: each frame measured the end of the draft again
  from every byte, now once.
- A key in a long draft in Cyrillic, Greek or accented Latin letters costs far less: every letter was looked up in the
  table of wide characters, some twice, at each key. Chinese, Japanese and Korean drafts gain too, but less.
- The agents view reads only the session that was written to. While agents ran, every write of theirs made it read the start of
  every session file again, so with thousands of sessions it kept a processor busy and keys could wait. The text beside the list is
  laid out again when it changes, not at every step of the spinner.
- `/diff` with many new files no longer starts one git for each: 500 new files show in 0.12 s instead of 0.8 s, 2000 in 0.5 s
  instead of 3.1 s. A new link to a folder shows as the link it is, where git had an error. With more than ten new files, one that git
  cannot show, such as a repository inside the project, comes after the others.
- `--full` keeps every letter of a long word (a path, a URL, code) that wraps in an indented line, and, in xterm, the last
  character of a row that is exactly as wide as the window (#358).
- A table's row whose cells are all `-` is shown, and a `-` in a cell no longer moves its right-aligned column to the left (#358).
- A tool line keeps a path that holds the project's path in its middle, where it showed a file that does not exist, and `~`
  stands for the home folder only, not for `/home/alice` when home is `/home/al` (#358).
- A lost DNS packet is sent again after a second; with one name server, awl ended with "cannot resolve".
- When a command fails because the sandbox hides Docker's socket, the result says so, not only Docker's own "is the daemon running?",
  and names the two ways to run it: you, with `!` at awl's prompt or in your own terminal. The socket stays hidden: it is root on the machine.
- `awl log SESSION --doubts` shows the place that each doubt had among those that awl gives back, five at a time
  ([docs/log.md](docs/log.md#what-the-model-doubted)).
- A run no longer ends on a question the model saw and did not settle. awl reads the model's reasoning for guesses ("I'll
  assume", "unlikely") and open questions, gives them back when the model says it is done, and takes "done" only with a command that
  ran, a file that was opened or words of the task that answer it. A guess about what tests check closes nothing. What stays
  a guess is added to the answer under `Not settled:`, and `awl -p` prints the answer that stands, not one that was given back. The doubts outlive a context reset, a summary and a killed run
  ([docs/using.md](docs/using.md#doubts)). It is on, and not measured on a live model yet: `AWL_DOUBTS=off` turns it off.
- `AWL_DOUBTS=ask`, an experiment without a result yet, does something else in its place: before an `awl -p` run that changed
  files ends, awl asks the model once for the cases it noticed and left and the questions it settled by a guess
  ([docs/settings.md](docs/settings.md)).
- `todo` has a status `doubt`, shown with a `?`, for a question that decides whether the work is right.
- `awl log SESSION --doubts` lists the questions the model wrote down in a saved session, and whether its answer names them.
- WSL is no longer supported, WSL2 included: awl refuses the model's commands there and says so, and `awl -p` stops before its first
  request. The code that hid the Windows drives and `/run/WSL` is gone.
- `AWL_CTX_MODE` is gone. A full context always becomes a fresh one that points at the session view, as by default before; a session
  that is not saved has no view and still gets a summary the model writes.
- Without the sandbox, a background job that ends while a command runs is gone for that command: a loop on `kill -0 PID` ends with the
  job. It went on until the command's own time limit, because awl collected ended jobs only between two calls.
- Without the sandbox, the system prompt says "host network" instead of "network on", which is also true where there is no DNS.
- The aarch64 build and Ubuntu 26.04 are called experimental; Omarchy, Arch and Ubuntu 24.04 on x86_64 come first. The aarch64
  tests run nightly and before a release, no longer on every change. Releases have both builds, as before.
- `fetch` follows a relative redirect from a page whose address has a `/` after its `?`, and one that is only `?page=2`, to the
  right page, and takes an address with a `?` right after the host (#358).
- `fetch` says that a page did not fit in `/tmp`, where it named an empty or cut file with the page's full size, and that a
  page over 8 MB was cut (#358).
- `fetch` keeps the text of a web page after a bare `<`, as in `a < b` (#358).
- The `@` file picker lists every file, up to 20,000, and says when there are more; it left files out of the middle of a list over
  64 KB (#358).
- An advisor call that ran is no longer recorded as refused when a file attached to it is hidden, and one that could not start does
  not use up one of the prompt's calls (#358).
- Subagents and background agents get every environment variable, `AWL_URL` too, where there are over 1,000 of them (#358).
- A subagent's prompt that breaks off on stdin is an error, not sent as if it were whole (#358).
- After Ctrl-Z and `fg` in a turn, Esc stops the turn again and a paste has its marks: awl sets the terminal as it needs it
  as soon as it has it back, in a turn, at a question, during a `!command`, in the agents view and at the prompt. Before, that
  waited for the end of the turn. With `bg` awl goes on without the terminal and draws nothing on the shell; `fg` shows what
  came meanwhile. It used to stop when the turn ended there (#322).
- `/` alone is never sent to the model, with the `/` menu closed or during a turn either; a line says so (#327).
- The owl's start animation ends when the `/` menu leaves no room for it, where its later frames landed on the wrong rows (#327).
- Full-screen mode (`awl --full`) sends only the rows that changed, after a scroll of the terminal's own when the text moved. It sent
  the whole window for every key and every piece of a reply, which a slow line (ssh from a phone, a busy uplink) showed seconds late.
  All rows are sent again when the terminal may have lost some: a new size or the signal of one (dtach, screen), Ctrl-Z and `fg`,
  output that Ctrl-C dropped, anything else that wrote there, and every 10 s while something changes.
- `gh pr create` and `gh pr view` work after one yes, as `git push` does, and `git push && gh pr create` is one question. No command
  can read the login, and it opens and reads pull requests of the repository in the question only ([docs/safety.md](docs/safety.md)).
- `git push` works after one yes. When you are logged in with `gh auth login`, or git has a saved login, the question names the
  repository and the account, and awl adds the login outside the sandbox: no command, and no hook of the project, can read it.
  It serves that repository and that command only. Private fetches, pulls and clones too, and SSH remotes
  ([docs/safety.md](docs/safety.md)).
- When a login is missing, the question, the result and the screen say what to run, in place of git's "could not read Username".
- After `git push -u` the model is told that the push went through and only the upstream was not saved. It was told to ask you to run the push again.
- git that awl runs outside the sandbox no longer writes a log where a git config says (`trace2`): when yours includes a file that commands can
  write, a command could have text added to a file of yours.
- Herdr is no longer told *idle* for a moment when a background subagent has just finished and awl is about to go on.
- `pkill sleep` or `kill -9 -1` in a command no longer ends the sandbox, with every job and server in it (with `AWL_SANDBOX=docker`
  too; bubblewrap's sandbox needs `/usr/bin/setpriv` for it, which util-linux brings). When something else ends the sandbox, the next command says so.
- When a command puts a link in the place of a guarded file's folder, awl moves the link aside. It renamed
  the file the link leads to, which can be your own, in your home folder.
- With `AWL_SANDBOX=docker`, a command can no longer keep the container running after awl is killed, by opening the pipe that ends it.
- `awl log -g TEXT` passes over the session files that cannot hold the text before it redacts and parses them. A text that is in
  none of 4800 sessions (1.1 GB) took 30 s, now 0.5 s. One that most sessions have takes as long as before.
- A `bash` call stuck repeating a short piece (`0000…`, `10,20,…,270,10,20,…`) is stopped after 16 KB of it, not at the
  reply's token limit, which took 60 to 98 KB and over a minute on a local model. Other tools, and equal
  rows, keep their limits. When the token limit cuts a looping call, the model is now told that it repeated itself, not to write less text.
- A repository with about 200 linked git worktrees or more no longer makes the sandbox refuse every command ("too many
  paths to hide or pin").
- A `quota` call that a model writes as text runs like the other tools' calls, and one with wrong arguments is told what
  `quota` takes. The answer to a call of an unknown tool names `quota` and `agy` too when they are on offer.
- With `--full`, a window resized just as awl had drawn kept the old picture until the next key; it is drawn at its new size.
- `AWL_SUMMARY`: a command that was refused right after a background job ended has its refusal as `not_run`; it had
  the job's notice there.
- `awl -c` opens a long session about twice as fast, with the same context: 10 MB in 0.2 s, not 0.4 s.
- Full screen, scrolled up: a frame no longer wraps all the text below the view again, so paging, the wheel and a reply that streams
  meanwhile cost about the same CPU far up as near the end.
- awl starts faster when there are many saved sessions, and so do `awl -c` and `/resume`: they open the newest session files first
  and stop when they have enough, where they read the start of every file. With 3000 sessions a start took 36 ms, now 6, or 13 in a
  folder that has none of them.
- `awl setup` checks what awl needs on your machine: the sandbox, your model's server, awl on your PATH, git and GitHub. Each thing
  that is missing comes with the command for it. In a terminal it then asks for your server, key, model and mode, and keeps them.
- Settings can be kept in `~/.config/awl/settings`, one `NAME=value` on a line, instead of in your shell's startup file
  ([docs/settings.md](docs/settings.md#the-settings-file)). The environment wins over the file.
- When awl has no model server or its sandbox cannot start, it names `awl setup`. In a terminal it now says at the start that the
  sandbox cannot start; before, you learned that at the model's first command.
- A connection to the model server that died without a word (a lost NAT entry, a changed Wi-Fi network or VPN) is
  noticed in about 45 s and the request goes again; it held the run for `AWL_TIMEOUT`, 600 s. After 30 s without
  even an ACK from the server, awl opens a second connection to it, and only when that one works does it give up the first:
  while the network is down it waits as before.
- Plan mode refuses a change to a guarded file (`AGENTS.md`, git config) at once; it asked first and then refused after a yes (#358).
- The agents view says when an answer or a new name could not be saved; it said "allowed" while the agent went on waiting (#358).
- `awl log --approvals` takes `--json`, one object per line, and `-g TEXT` (#358).
- A saved prompt with Windows line endings no longer sends its front matter to the model, and a description over several lines
  (`description: >`) shows its text in `/help` and the picker (#358).
- A line piped into `awl` that starts with `/` is what it is at the prompt: a command, a saved prompt or skill, or, like
  `/etc/hosts has a bug`, text for the model. A name that nothing has is said to be unknown. It did nothing before (#358).
- A named pipe at `.git/HEAD` no longer keeps the prompt from showing (#358).
- When the 16 command prefixes a conversation can allow are used up, `p` says that the command is allowed this once; it said that
  the prefix runs without asking from then on, and went on asking (#358).
- `AWL_ELIDE=on` works with a server whose tool call ids hold a double quote (#358).
- `AWL_KEEP_REASONING=N` takes the right amount from the count of the reasoning still held (#358).
- `awl log --here` lists a session whose first line is over 8 KB, as after hundreds of rewinds (#358).
- An `AWL_MCP` that names a missing file is said to be missing, and the error for a bad `AWL_CA_FILE` names the file (#358).
- `awl quota` waits longer than the 30 seconds it gives BigQuery, so a slow query gets the advice to use a shorter `--window` (#358).
- With `AWL_MODEL` (or `--model`) set, the prompt opens at once: awl asks the server for its model list meanwhile, where the prompt waited for
  the answer (three round trips to a server far away, 15 s for one out of reach, up to `AWL_TIMEOUT` for one that never answers). The first
  message still goes with the model's context length and on the same connection; it waits at most 3 s for a list that has not come. The
  session's `start` record then has `window` 0.
- In tmux, a window that changes width while awl draws no longer costs printed text when tmux reads half of a frame at
  the old width and half at the new one, and an extra copy of a reply's first rows no longer stays in the window
  ([#272](https://github.com/AstralDrift/awl/issues/272)). A copy that tmux has already moved into its history can stay there.
- The first command in a folder waits less for the record that `/undo` keeps: awl copies what the project's git packs hold already and does not
  compress it again (20,000 files: about 1.1 s, it was 3 s). With 100,000 files, and sometimes with 20,000 not read lately, that record
  went over its 5 s, and `/undo` of commands was off for a day; now it is more often in time.
- `/undo` of a turn whose command changed a `.gitignore` no longer takes seconds in a project with thousands of ignored files that lie
  beside tracked ones (`*.o`, `data/*`): with 40,000 of them the screen stood still for about 10 seconds.
- `/undo` holds a file that is edited in many turns once in memory, with what each turn changed, not as a whole copy for each
  turn: sixteen turns on a 4 MB file took 69 MB and take 6 MB, forty turns on ten files of 50 KB 6.2 MB and 2.7 MB.
- The agents view shows a session file that another program replaced while the view is open, also when the file before
  it was of another folder. It was passed over until the view was opened again.
- In full screen a picker (`/resume`, `/model`) that is open at a stop and `fg` is drawn again in its place, not further
  down over the prompt.
- Over HTTPS, a request of more than 16 KB could lose its last bytes, up to 44 of them, and awl then waited for an answer that never came: about
  one such request in 380. Zig's TLS client drops what does not fit when it is flushed; awl no longer gives it more than one record holds.
  This held for model requests, and for a `git push` with awl's login.

## v0.8.0

- Muse Glimmer 1.5 gets effort `xhigh` by default, the model's own default, where it got `high`; an effort it does not know becomes
  `xhigh` too. `--effort high` or `AWL_REASONING=high` brings the old level back.
- `/fork` goes on in a copy of the conversation; the original stays as it is. The copy has the conversation, not the
  files: both work on the same ones. The agents view, `/resume`, `awl -c` and `awl -r` say what a fork is from, and
  `awl log` counts what was copied once ([docs/using.md](docs/using.md#forks), #227).
- `/undo` and `/rewind` copy what they overwrite or remove: a text that awl's own write or edit did not leave there is
  copied first, and the answer names the copy, or the folder of the copies when there are many (kept at least 7 days). So is a text of yours that a write or a command of the turn replaced.
  The copy of a link is a text file with its target.
  Before, an edit you made after or during the turn was lost without a word.
- `/undo` puts a text back into the file it came from when that file, or its folder, was moved or replaced by a link since. It wrote
  through the new link, into another file.
- `/undo` has nothing to put back for a `write` or an `edit` that was refused or failed, and it never puts a file in the place of a
  device, a pipe, a socket or a folder: it leaves that alone, says so and names a copy of the text. For root, a refused `write` to a device and
  then `/undo` put an empty file in the device's place.
- `/undo` also removes the folders that a `write` made for its file, when nothing else is in them; they stayed, and a folder that a command had
  removed before kept the permissions of the new one.
- A `write` that fails, on a full disk for one, leaves none of the folders that it made.
- `/undo` names the files that it did not track because commands cannot read them, once, as it does for files over 16 MB. For root these are also
  another user's private files, which git in the sandbox cannot read: one that a command deleted was gone without a word.
- `/undo` names a file that a command turned into a pipe, socket or device, with a copy of what it was; it said nothing about it.
- `/undo` gives a file that awl wrote its owner, group and all its permission bits back, whatever the umask; it dropped setuid and setgid.
  Where awl may not give the owner or the group back, the file gets no setuid or setgid bit, a lost group's permissions go down to those of
  everybody, and the answer says what the file has now and what it had.
- What a command changed or deleted comes back with its owner, group and setuid and setgid bits too, its folders as well. An `/undo` by root made
  such files root's. What awl does not know, or may not give back, the answer says.
- `/rewind` says when the changes of the commands it goes back over were not tracked, as `/undo` does.
- `/rewind` on a full disk no longer loses the end of the conversation it says it keeps: awl writes what waited first, and stays where it is when
  there is no room. A conversation that was never saved is no longer called kept.
- `/undo` and `/rewind` put back only what the conversation you are in changed, and what a deleted one did. After `f` in the agents
  view, `/undo` in the fork took back the original's last turn; after `/new` or `/resume` it took back a turn of the conversation before.
- Escape pressed twice quickly, or held down, at a question stops the task, as one Escape does. The question stayed, and the next key could
  be lost (#275).
- `/fork` after `/compact` goes on with the compacted context.
- After a rewind, `/undo` works in the conversation that was kept too.
- `f` in the agents view no longer cuts a session of more than 256 MB, leaves no part of a copy on a full disk, and refuses
  a session that is still working in another awl or has no message yet.
- The built-in prompt has a short list of rules for finishing a task: copy what cannot be made again before a risky step, check
  the final state the way the task says it will be used, check again after a later change, clean up only what the model
  made, and say what was guessed or not verified. With `-p` and in background agents it also says that nobody will answer
  questions; a subagent gets the rules that fit it. `SYSTEM.md` and `AWL_SYSTEM` still replace all of it
  ([docs/using.md](docs/using.md#your-own-system-prompt)).
- In a session with a person the prompt has four more rules, from what went wrong most often in real sessions: finish the job (start the
  server the tests need, push, mark the pull request ready) and ask only where a step costs money, touches what others use, needs a login or
  gets around a rule; fetch before saying what the project has or pushing to a branch; answer first and briefly; claim nothing in the
  person's name that no source says. `-p`, background agents and subagents keep their prompt.
- The model is told that a command with `network: true` gets the network. In Full access it used to read that the user would be asked, and
  left `git push` to you.
- A long paste (over 10 lines or 1,000 characters) is one item in the prompt, `[pasted text 1 · 84 lines · 3,251 characters]`.
  The model gets the text byte for byte. The cursor steps over the item, one Backspace removes it, Tab opens it. The
  prompt stays as quick with a paste of 1 MB in it as without ([docs/paste.md](docs/paste.md), #239).
- Ctrl-F keeps a long paste as a file that the model reads in parts. The line under the prompt offers it when the paste
  would take a quarter of the context or more.
- A pasted `/name`, `!command` or `@file` is only text. A pasted `/diff` or `!ls` alone on the line ran when you pressed Enter, and
  a pasted `@file` was attached; now you type the `/`, `!` or `@` yourself. Tab completes a pasted word and it stays text. This holds after a restart too: ↑ knows what was pasted.
- Esc Esc and `/rewind` bring a prompt back as it was: what you typed counts as typed, what you pasted stays text, and a long
  paste is an item again. A pasted `!command` or `/quit` ran after a rewind once the text before it was deleted. The session file
  keeps this in a record after each prompt (`typed`), so a conversation that starts with a long prompt is found and
  named as before; a prompt from an older session comes back as pasted text ([docs/safety.md](docs/safety.md)).
- A key that you pasted into a prompt is masked too when Esc Esc or `/rewind` brings that prompt back in a session you opened
  again, and in the preview of the agents view. An AWS secret key or a private key with a `/` in it came back whole, and so did
  any key pasted right behind a `/`, `@` or `!`, or at the start of a long paste.
- A large paste in front of another large text takes no time that you notice; 128 KB before 128 KB took 6 to 11 seconds.
  A key beside 4 MB of opened plain ASCII text takes about 15 ms; it took about 80. Text with accents (about 130 ms) or in
  Chinese (200 to 250 ms) is as slow as it was.
- A file dropped on the terminal is attached as `@file` and Ctrl-V do: an image as `[image N]`, a small text file with its
  content, a larger one as its path; awl's own config and session files stay a path, with `AWL_SANDBOX=off` too. `@"a name with spaces"` works, and an `@file` in a message typed while awl works is
  attached too.
- A prompt of over 256 KB no longer empties what ↑ finds after a restart; it is left out of the history file.
- When the kernel gives no random bytes, awl opens no TLS connection, sends no DNS query and writes no file, and says so.
  It went on with whatever was in memory.
- A subagent, and the process that watches the sandbox, no longer outlive an awl that is killed just as it starts them.
- A command with the network that awl reported as not started (`spawn fork: IO`) no longer runs all the same, not even its first
  step, and no sandbox of it stays behind when awl ends.
- When a command cannot be started because the system has no process or memory left, the message names that reason (`spawn fork:
  AGAIN`). It named whatever had failed last, often `NOENT`.
- In the preview of the agents view a line of the model that starts with `›` shows `>` there: `›` is the mark of what you wrote (#275).
- A prompt is sent whole whatever waits before it: with notices waiting (background work, `!` output, `/undo`) the end of
  a long one was cut without a word. Notices too long for one message are cut with a note.
- The output of a `!command` reaches the model with its end; past 16 KB the last lines were dropped without a word.
- A refreshed token, a dropped image or a smaller reply limit no longer uses up one of the five retries.
- When a request is too long and the summary request fails too, the error shown is the first one.
- `AWL_SWITCH_REASONING=drop`: a resumed session with a large image no longer sends the old model's reasoning.
- `/usage` no longer hangs on a prompt that is not UTF-8, and wide characters keep its columns.
- A file with a name of more than 242 bytes can be written. A write refused for a longer name than 255, or for want of
  random bytes, leaves no new folder behind.
- Writing through a link that leads nowhere is refused by name. With the sandbox off awl said it worked and made the file
  `/nonexistent`; with it on the message named that path.
- A plan-mode or `network: true` command no longer ends with a note about a background process it did not leave.
- `fetch` follows a redirect to `HTTP://…` in capitals, by the same rules, and refuses one to another scheme (`ftp:`,
  `mailto:`) by its name; it was asked for as a path on the first site.
- The agents view no longer crashes on a session that names no folder and has a tool call with a path or a command.
- Deleting a session whose title has tabs or many accents no longer writes past the title's room in memory.
- The agents view opens beside a session file with a name over 72 bytes (`awl -r FILE`) without writing past its room.
- A zero byte in the model's text no longer shows what follows it as your words in the agents view's preview.
- An awl that was killed in the middle of a turn shows as ended unexpectedly in the agents view, not as running.
- A background job whose command starts with hundreds of spaces has a readable title in the agents view.
- A background job that ends just as awl looks is shown with the time it took; now and then the time was missing.
- An answer stands, with exit 0, when the model's replies after it are empty and the deadline's stop point, the token budget or a server error
  comes before awl has asked twice more; with `AWL_SANDBOX=off` a server the run started goes on.
- `awl -p` with `AWL_SANDBOX=off` leaves background jobs running when it ends normally: a server the task asked for was
  stopped with awl. awl says which jobs go on, with a pid and the command that stops each. A run that fails, is stopped
  with Ctrl-C or runs out of steps, time or tokens stops them as before, and so do sandboxed runs, `--bg` and the TUI (#232).
  Without a sandbox, a `-p` or `--bg` run that stops its jobs also ends what a command, a background job or one past its
  timeout started with `setsid` and left writing to its output; it stayed. Commands of such a `-p` run no longer get
  descriptors above 2 that awl's caller had open (`awl -p 9<file`), since any of them may outlive awl.
- A server a command starts with `&` is no longer cut off from its output when 16 others run, a command past its timeout
  is no longer killed because 16 jobs run, and what a finished background job left running takes no job's place. With more
  jobs than the agents view lists, it lists the newest.
- The log of a command or a background job over 64 MB keeps its first and last 32 MB; it stopped at 64 MB, so the end was
  lost. The file and the notice of the job's end say so, and also when a full disk took only a part or the log was deleted.
- What copies a job's output after awl's end is called `joblog`, no longer `awl`: `pkill awl` stopped the server a run had
  left, and a wait until no `awl` runs did not end.
- A message of yours, the first one too, that awl estimates at over a third of the context window (by the server's count
  that is between a quarter and a half) no longer fills each fresh context again: a context reset carries it by its start
  and end and names the lines of the session view that hold all of it. With a first prompt of 100 KB in a 32K window a run
  of 56 requests reset 52 times and now 5; with a second one of 76 KB in
  a 32K window a run of 41 requests reset 12 times and now 4; with 60 KB in a 20K window it reset at every request (#220).
  Where such a message has a line over 2,000 bytes, which `read` cuts, the note names the shell command that gives all of it.
- Under `NO_COLOR` the details in the agents view's list are dim again.
- Text pasted into the agents view keeps every character of what looks like the start of a paste's end.
- `/diff` shows what is staged in a repository with no commit yet.
- Arrow and other keys pressed while awl works are all kept for the prompt; past 256 bytes they were lost, and the last
  one could be cut in the middle.
- A stray first byte of a character at the prompt no longer takes the next Ctrl keys, Enter or Backspace as text.
- An editor (Ctrl-G) that a signal ended leaves the prompt as it was, and awl says so when it could not start one.
- The system prompt no longer says "Be concise: keep your reasoning short and act.": how much a model thinks is set by
  its effort alone. In 12 pairs of runs with Muse Glimmer 1.5 at `xhigh`, both prompts solved every task. Without the
  sentence 11 of the 12 cost more, 1.8 times as much by the geometric mean, while the average cost was the same, because
  one long task cost much less ([#230](https://github.com/AstralDrift/awl/issues/230)).
- The note after a reply that hit the output token limit no longer asks the model to think more briefly.
- A command that runs with the network can no longer connect to the host's abstract Unix sockets (an X server's, a D-Bus
  on an abstract address), which are not files and so were not hidden. It takes Linux 6.12 with Landlock; on an older
  kernel they stay reachable, and awl says so once ([docs/safety.md](docs/safety.md)).
- A command that sends its output elsewhere (`exec >log 2>&1`) or closes it and goes on running keeps its timeout, and Ctrl-C
  stops it. awl waited for it with neither, for ever if it never ended. When it goes on past its timeout, the result says that
  the log gets no more of its output; it sent the model to a file that stayed empty.
- A command that is quiet for over a second and prints as it ends is no longer said to have left a process running, and the
  end of its output is no longer missing from the result (what came after the first 16 KB was only in the log).
- awl started by a program that ignores SIGCHLD tells the exit codes of commands; each was told as a success.
- A lost connection to the model server no longer ends a run. A reset (a server that restarts, a proxy that is killed) or a
  TLS handshake broken off was "stream failed: Sys" at once; it is retried like a closed connection. Before such a
  retry awl looks the server's name up again, so a run finds a load balancer whose address changed.
- A reply that ends early without an error (a proxy whose own server went away ends it so) is asked for again. Half a
  sentence was the answer, with exit 0, and a tool call sent in part could run. A whole reply has a `finish_reason`,
  `[DONE]` or its token usage at the end, with no text or tool call after it; one of them is enough. `awl -p` without `--output-format json` cannot ask again
  once it has printed some of the reply: it ends with exit 1, as for every connection lost there.
- An empty reply (no text, no tool call) beside a running background job is no longer the end of an `awl -p` run. With a server
  running awl waited 30 s and ended as done, exit 0, with no answer. It still waits for the job, whose end wakes the model;
  if none ends in that time it asks again, and a third empty reply in a row fails the run (#297).
- An answer stands when a background job or agent ends after it and the model has nothing to add. awl told the model of that end,
  took its empty reply for a missing answer, asked twice more and failed the run (exit 1, no `response`, servers stopped). It
  still asks twice more, because the answer may have been waiting for that end.
- A reply whose `finish_reason` is `error`, `abort` or `insufficient_system_resource` is asked for again like one cut off by a
  lost connection, and none of its tool calls run. With `content_filter` the run fails and says so. Half a sentence was the
  answer, with exit 0 (#301).
- An answer that the model server gives before it has the whole request (a 401, a 413, a 429) is read, not lost.
- `AWL_TIMEOUT` and Ctrl-C work while awl sends a request. A server that stopped reading held awl for ever.
- Reading or editing a file that another program writes again at that moment (a job's log, a results file) no longer ends awl
  with a bus error, and the run with it. The call says that the file got shorter meanwhile; an edit changes nothing then
  (it could write NUL bytes in place of the lost end), and an image or a PDF is not sent.
- `write` and `edit` keep a file's owner, group and mode. The new text went into a new file of awl's user with the umask
  applied, so after an edit by root in a container a service could not read its own config.
- `write` refuses a device or a socket, which it replaced with a file (`/dev/null`, for root), and a path with a NUL byte or over 4095
  bytes, which named another file than the one awl checked and reported.
- When the folder awl was started in is removed and made again (`rm -rf app && git clone … app`), awl goes on in the new
  one. `write` made a folder named `app (deleted)` beside it and said it wrote the file.
- After a full disk has room again, the session file and the text log the model searches after a context reset have every
  message, if there is room before the conversation ends (`/clear` and `/new` end it too). What did not fit was gone, and the line numbers the model got for later results were wrong. While the log
  lacks messages, a reset makes a summary instead of naming it.
- An answer that stdout did not take (a full disk, a closed pipe) ends `awl -p` with exit 1 and a line on stderr, not with
  exit 0. Text that a full disk did not take is tried again with each later piece of the reply; if only text before the
  answer is missing, a line on stderr says so and the exit code is 0. A pipe set to not block gets the whole answer; one that nobody reads does not hold a run past its deadline.
- With `/tmp` full, a cut result says how much of the output is in its log; it said the log had all of it. When the disk had
  room again before the command ended, the result names the later part that is there too.
- `AWL_SUMMARY` is whole or not there. It was cut on a full disk, and past 4 MB of commands. A file size limit
  (`ulimit -f`) no longer kills awl.
- Ctrl-C stops a clipboard tool that hangs after Ctrl-V at the prompt; awl waited up to 5 s for it. Several MCP servers that hang at
  the start and ignore SIGTERM end within one second together; before, each took a second of its own, also when awl quit.
- Programs that awl starts get Ctrl-C's default action back when awl itself was started with SIGINT ignored (a background job
  of a script): git and the clipboard tool went on for seconds after Ctrl-C.
- Dead sockets in `/tmp`, which no process holds, no longer count towards the number of paths the sandbox can hide: some
  700 of them beside other files made it refuse to start ([docs/safety.md](docs/safety.md)).
- When more than eight background agents end or ask at the same time, each is told; the ninth and later ones were not.
- `awl -c` and `/resume` find a conversation in a folder whose path is very long or full of control characters.
- The key in use is withheld from a server's error messages when it is percent-encoded too ([docs/safety.md](docs/safety.md)).
- When `AWL_KEY_CMD` fails, a word of its error text that may be a key (16 bytes or more with a digit in it, or 32 letters or more and nothing else) is
  withheld, whatever its shape. A path under `/home`, `/usr`, `/etc` and the like and the host of a URL stay; a relative path or a
  bare host name can look like a key, and then goes too.
- `awl log` prints `?` for a raw byte that some terminals take for the start of an escape sequence (0x80 to 0x9F).
- `awl log SESSION --review` fits the window from 30 columns on; a long path is cut at its start. It shows which calls had the network and
  when `/network` changed, says `parent` for a prompt a subagent's parent gave it, and names the job of what `cmd &` left running
  ([docs/log.md](docs/log.md#a-review-of-one-session)).
- The end of a background job is recorded in the conversation that has its call, also when it ends after `/clear`, `/resume` or `/rewind`;
  it was recorded nowhere, or after `/rewind` in a conversation without the call.
- Esc and then Ctrl-C, just as a turn ends, no longer sends a queued message and stops it: it goes back to the prompt.
- An answer of the terminal about its colors that arrives late or in pieces is no longer typed into the prompt, unless its first
  four bytes come in pieces: those can be keys.
- A question shows its whole text and its long key names again when a window that was too small for it grows; a file name with a
  newline is one entry in the file picker.
- The Harbor adapter runs awl with `--output-format json`, so a trial goes on after a reply that was cut in the middle of its text; it
  ended with exit 1. The result is in `agent/answer.json`, which has the last answer only; `answer.md` is no longer written.
- A server that keeps sending without saying anything no longer holds a run for good. Once a reply has begun, or the run's deadline
  has passed, keep-alives and empty pieces do not count as data for `AWL_TIMEOUT`; `fetch` takes at most two minutes, or the time the
  run has left, and gives the model the part of the page that came; the model list and the quota requests have an end too.
- A reply that stops right after a usage count, with no end sent, is no longer taken as whole after `AWL_TIMEOUT`.
- A session of more than 16,384 messages is reset like any other, and `awl -c` can open it; the request went out whole and was refused.
- `AWL_KEEP_REASONING`, and a prompt right after images that were read, no longer cost time that grows with the square of a
  long session's length.
- `awl -c` opens the newer of two sessions begun in the same second: the process number in a session's file name has leading zeros.

## v0.7.0 (2026-12-24)

- A new owl, drawn as a picture in terminals that say they can show one (Ghostty, Kitty), above a prompt that is ready
  before it. awl sends the next picture only after the terminal has answered the last, so a slow or stopped terminal
  gets fewer pictures and never holds up a key. Other terminals get the text alone; `AWL_WELCOME=ascii` keeps the
  older owl. In full-screen mode a small still one sits above the status line while there is room.
- What you type while awl is still asking the server for its models counts as typed at the prompt, Enter included (#261).
- A burst of large tool results no longer overfills the context
  ([#246](https://github.com/AstralDrift/awl/issues/246)). awl counted new results only when the server answered
  the next request, so one reply with many reads could send a request far over the window; the server refused it, and
  the fresh context came without those results, or the run failed when awl did not know the refusal's words. Now
  awl estimates results as they arrive and makes room before it sends. The fresh context keeps the newest
  results; what does not fit is cut in the middle, and the result says where the rest is.
  The estimate counts words, digits and signs, not bytes, so deeply indented JSON, padded logs and tables do not
  start a fresh context early (docs/development.md at v0.7.0, Token estimates).
- The `context X of Y` after a tool result includes that result. It showed the count from before the step's calls.
- One notice to the model when the context gets tight, 10 points below `AWL_RESET_AT`, once per context.
- A resumed session starts from the server's last count, which its file has; it started from bytes / 4. A count that
  another model made is not used. After `/model` in a session the last count stands as an estimate until the new
  model answers, so a smaller window that it fills gets its fresh context before the first request.
- A count under half of the one before is not used while the conversation grew. A server that leaves cached tokens out of
  its count may refuse one request in each context; awl makes room and goes on.
- A window that the server names only when it refuses a request is kept to, for the model that named it, until a longer
  request goes through.
- When images alone make a request too long for the server, they are left out with a note and the run goes on.
- The final report (`AWL_MAX_STEPS`, `AWL_DEADLINE`) makes room for its request too, and again when the server refuses
  it as too long.
- `max_tokens` is the room that is really left in the window ([#249](https://github.com/AstralDrift/awl/issues/249)).
  It was worked out from bytes / 3, so a reply got 1,024 tokens at most while a quarter of the window was free. It
  now starts from the server's last count, and when there is too little room for a useful reply a fresh context
  comes first.
- awl is now under the [Open Together License 1.0](LICENSE) in place of the AstralDrift License v1.0: free for everyone,
  built for open models. Nobody has to credit AstralDrift in a product any more, and no closed lab is named. AI labs whose
  models are all open are welcome; one that keeps any model closed needs written permission. An open lab may train on
  awl if the model stays open, also after the lab is sold, turns for-profit or closes. You can still use awl with any lab's models. v0.6.0 stays under the license it came with.
- A skill works anywhere in the prompt: `fix this and /tdd it`. `/NAME` or `/skill:NAME` at the start, in the
  middle, at the end or on any line sends that skill with your text; the name is highlighted before you send, `/`
  in the middle of a prompt offers your skills, and a line names the skills used. Also in `-p`, `--bg -p`, `/bg`, a
  message typed while awl works and a message to a background agent. Paths, URLs, code in backticks and pasted text
  stay text; so does a whole prompt with a pasted `/` in it that you change in the editor (Ctrl-G). An unknown
  `/skill:NAME` is not sent. Conversations that begin with a skill are now listed by what you wrote
  ([docs/using.md](docs/using.md)).
- Everything typed while awl works is kept and happens in the order typed. A second command no longer replaces the
  first, and text typed after a command waits for it. A held `/review` no longer drops a half-typed prompt, an image in
  a waiting message stays with it, and a message to a background agent that cannot be delivered stays in the input
  line. What `/quit` leaves unsent, a half-typed prompt too, is named and is in the history next time. `/bg`
  takes a task of any length and of several lines, also while awl works.
- A paste is text to its last byte, a Ctrl-C or Ctrl-Z in it too, wherever it lands: at the prompt, while the model or
  a `!command` works, at a question, in a picker and in the agents view. If a paste's end never arrives, Ctrl-C twice
  ends it ([docs/paste.md](docs/paste.md)). A paste of 1 MB at the prompt is there at once; it took 6 seconds.
  Ctrl-C with an Esc or a paste right behind it no longer clears what you had typed.
- Skills are listed in the order of their folder names, the same on every machine: in `/`, on Tab and in the system
  prompt. A saved prompt names the skills it used once.
- A new look for what awl prints. Every call is one row: a mark, what it did, to what, what came of it, its time.
  A failure adds the lines that say why, a change its diff with the file's line numbers, the changed words marked and
  tints that fit your terminal's background (asked once; without an answer, or with 16 colors, signs and the
  terminal's own colors; with `NO_COLOR` signs only). Code in diffs and replies is colored. A command that worked no
  longer shows the end of its output: `/expand` does, and `/expand N` an earlier one.
- While the model works, the prompt stays where it is and never jumps. Over it a state line says WORKING, NEEDS YOU or
  RETRYING, with the step and the time, and over that stands what runs now. A question is a block with a yellow edge: the whole
  command, broken at words and between its parts, then `y` `n` `Esc` in one row, saying what follows, and each wider permission on its own; Enter no longer allows. Answered, it leaves the call's own row. A failed request says why,
  which try comes and when. The mark `●` is for the answer alone, not for text before a call. The status line keeps the model, mode, branch and context (`AWL_STATUS` has the rest).
- A question can be read whole whatever the window does: made smaller, its rows go above its keys, which say how many;
  `s` shows a change that was cut; without room for the keys `y` does nothing. Characters nobody sees are spelled out
  in changes too, and a change of line endings shows as one.
- A change that swaps one key for another is counted and said, the key still masked; so is one of only spaces and tabs or line ends.
- What awl says of a call and of a background job comes from what awl knows, never from text in an output.
- A window that changes size while awl works keeps what was printed; in tmux at most one old copy of a question or of the live rows can stay above the new one.
  Two cases are left, both when the size changes just as awl draws: the last printed lines can go when the window gets
  narrower, or so short that the live rows do not fit; and an old state line can stay in the scrollback then.
- A question's title says "this command line" or "this script of N lines", and counts no commands. A result shows the output's
  last line as it is (`-5`, not `5`), and awl's own notes are not counted as output. `&` marks a command that ran into its time limit and goes on.
- A background command leaves a row when it starts and one when it ends, a subagent one row with its answer
  behind `/expand`; the sentences meant for the model no longer show.
- A question about a new file or an overwrite shows the file's diff, not only its number of lines.
  So does one about a guarded file (`AGENTS.md`, git hooks), in every mode, and one yes is enough for it. An edit
  whose text is not in the file goes back to the model without a question.
- Muse Glimmer 1.5 gets a profile after Meta's documented advice: effort `high`, `low`
  where awl asks for no thinking. An effort it does not know (`minimal`, `none`) becomes `high`, said in one line;
  awl never stops for one. `AWL_PROFILE=off` turns the profile off; other models get what they had
  ([using.md](docs/using.md#muse-glimmer-15), #259).
- `/model` and Ctrl-P change only the `Model:` line awl wrote. One in your `SYSTEM.md` or `AGENTS.md`, or in an MCP
  tool's description, was renamed instead when it named the same model.
- `awl log SESSION --review`: a page that answers "what did my agent do?" from the session file: the prompts, every call
  with the result recorded for it, background jobs with their own end, `/undo`, the paths `write` and `edit` wrote and by
  which call, the instructions the model was given. It shows what is recorded, in the order it was recorded, and works
  nothing out; [docs/log.md](docs/log.md#a-review-of-one-session) names the record behind each line. `--calls`,
  `--files`, `--instructions` and `--thoughts` print one part. All take `--json` (#237).
- The session file records which `AGENTS.md`, prompt files and skills the model was given, and which were left out and
  why. An `AGENTS.md` that is left out because all of them together pass 24 KB, or that cannot be read, is now said at
  start; only the model was told. What the model is sent is unchanged (#237).
- The session file records the end of each background job and agent, files put back by `/undo` or `/rewind`, and that you
  ran a `!` command (never its text), when they happen, and `awl log` counts a background job that failed.
  A job that ends after `/rewind` is recorded in the file the conversation goes on in. Each `start`
  record names its folder (`cwd`), each `tool` record its call (`id`), a `prompt`
  record how many lines of the message are awl's own note (`note_lines`) (#237).
- `awl log`: a prompt that is the last line of a session file, its text not written, is shown (#237).
- Where awl takes git trees around a command (the full-screen interface, or `AWL_CHANGES=on`), the session file names them (#237).
- When `AWL_KEY_CMD` fails to renew the key, the key in use stays as it was.
- What `AWL_KEY_CMD` or `agy` says when it fails is shown without keys of a known shape; for `AWL_KEY_CMD` also without the key in use and the one it just printed.
- A sandbox that had to be started again, as a file changed meanwhile, leaves no process and no open file behind.
- Credentials are withheld in the short command or prompt that a notice about a background job or agent quotes.
- An MCP server's error messages, and the names and addresses in its results, have a size limit too, not only its text.
- A clipboard or PDF tool that closes its output and goes on is stopped at its time limit.
- Ctrl-C ends the command of `AWL_KEY_CMD` also when it comes as that command starts.
- `AWL_KEY_CMD`: the limit of a minute and Ctrl-C hold until the command has ended, also when it closed its output.
- A table of mounts too large to read no longer holds awl up: the sandbox is refused.
- A malformed list in an MCP server's answer no longer ends awl.
- A subagent that could not start leaves no empty session file.
- An MCP server stopped as it starts gets SIGTERM like any other, not SIGKILL a second later.
- A DNS reply counts only when it comes from the server that was asked and answers the question.
- A CA file whose certificates have all expired is said to be no CA bundle.
- A model listing with a broken list in it is refused as broken JSON.
- A session's first line stays readable JSON for a very long model name or folder.
- The session view a resume writes is the same as the one written live.
- A title made from a prompt that starts with spaces keeps its end.
- What an agent is doing, and a title, never end in half a character.
- Sessions of a folder with a path over 300 bytes are listed for it.
- A message for a background agent whose inbox is full is refused, not cut; one that finished is told once, past 256 too.
- Token counts and windows too large to be real no longer wrap a limit or a budget.
- `/quota` and `awl quota` show zeros when nothing was used in the period; awl crashed.
- More error messages withhold your key: those of the model server, and those of `/quota` and `awl quota`.
- `/undo` and `/rewind` give a file or folder that a command deleted its permissions back. If they are not known, only you can read the file, and `/undo` says so.
- The first command of a session in a large folder starts sooner: what the last session recorded there for `/undo` is used again (50,000 files: 0.5 s, it was 2.2 s).
- Names and text from elsewhere (paths, branches, models, tools, server errors, file names) print as plain text in every
  notice, list and status row, in the prompt and the pickers, in `awl quota` and `/quota`, and in what awl says before it
  exits. A byte that is not UTF-8 shows as `?`. What is sent, and the JSON's values, stay as they are; only `error` in
  `--output-format json` and `AWL_SUMMARY` is the message as awl prints it.
- Fixes for very small windows, very long names and words, and tables with broken text.
- A `*` before a `[` in a reply keeps its place.
- Full screen: a click or drag just after lines were cut away selects nothing.
- Diffs: "only spaces and tabs differ" is no longer said of a line in another change.
- `awl log --approvals`: approvals of calls that name nothing are one row.
- In tmux, a window that changes width at the moment awl draws no longer costs the last printed line
  ([#272](https://github.com/AstralDrift/awl/issues/272)). tmux can read a frame at another width than the one it was
  drawn for; awl then moved up too far. It now moves over a wrapped row only where tmux did wrap it. An old copy of the
  live rows may stay.
- A key pressed before you can have read a question does not answer it. For half a second after a question is drawn, a
  key is ignored and the question says so; typing on into one answers nothing. Esc and Ctrl-C stop at once, as before.
- Files in which other tools name programs to start are guarded as git hooks are: `.mcp.json`, `.vscode/tasks.json`, `.envrc`,
  `.cursor/mcp.json`, `.cursor/hooks.json` and the settings of another coding agent. The model's commands cannot create or change them, and `write` or `edit` asks you first, in every
  mode ([docs/safety.md](docs/safety.md)).

## v0.6.0 (2026-12-23)

A new license. The program itself works as v0.5.1.

- awl is now under the [AstralDrift License v1.0](https://github.com/AstralDrift/awl/blob/v0.6.0/LICENSE) in place of MIT. Everyone may use, change and share
  awl for free, companies too, and credits AstralDrift. AI labs that keep models closed, Anthropic among them,
  may not use it or train on it without explicit written permission; labs whose models are all open may. You can
  still use awl with any lab's models. Copies of versions up to 0.5.1 stay under MIT; commits on `main` between
  v0.5.1 and v0.6.0 were under the No Anthropic License v1.0.
- The `skills/` folder is gone: the three playbooks, and the principles adapted from pstack. awl never loaded it by
  itself. Skills of your own in `~/.agents/skills/` work as before; links from there into awl's `skills/` do not.

## v0.5.1 (2026-12-23)

Two faults of the sandbox under a low `ulimit -n` or with many open files. Update if you use `AWL_SANDBOX_HIDE`.

- The sandbox starts however many descriptors awl inherits. Started with about 90 open, awl gave bubblewrap two
  things under the same number, and every command was refused with `Bad file descriptor`. It also starts with a
  `ulimit -n` of 100 or less (#248).
- A hidden file (`AWL_SANDBOX_HIDE`) that is replaced while a command runs ends the sandbox under any `ulimit -n`.
  With 201 or fewer descriptors allowed, the process that watches those files could not end it, and the command could
  read the new file.
- A subagent that is running is no longer shown as ended when its status file is read in the middle of a write.

## v0.5.0 (2026-12-23)

A calmer interface, budgets and your own system prompt, and Ubuntu 24.04 without turning its protection off.

- Ubuntu 24.04: awl's sandbox is tested with Ubuntu's protection left on. It needs one set-up step, in the new
  [docs/ubuntu.md](docs/ubuntu.md). The docs no longer say to turn the protection off for the whole machine. If
  you did, load that page's profile, then turn the protection on again: remove `/etc/sysctl.d/60-awl-userns.conf`
  and restart. Where
  Ubuntu blocks the sandbox, awl's message names the page.
- Tell the model that background jobs end when awl exits, in the bash tool's `background` description
  and in the result that starts a job, and what to do when a process must keep running: detach it, or,
  in a sandbox, where nothing outlives awl, report how to start it. Cleanup is unchanged (#206).
- `AWL_SANDBOX=docker` refuses an image of another architecture than the machine's, which
  would run under slow emulation; the message names both and the `docker pull --platform`
  to use. `AWL_DOCKER_PLATFORM_OK=1` runs it anyway (#120).
- Your own system prompt in files: `~/.config/awl/SYSTEM.md` replaces the built-in prompt and
  `APPEND_SYSTEM.md` adds to it, when `AWL_SYSTEM` and `AWL_PROFILE` are unset. With neither, the
  request is unchanged. They are not used where the model's commands could write them, and they
  and the `AGENTS.md` beside them are locked as awl's own settings are: a `git checkout` in a project that holds
  them and changes one stops with a note (#213).
- `AWL_SYSTEM` naming a file that cannot be read or is over 16 KB now stops awl with exit 2 before any
  request; it ran with the built-in prompt, or with the first 16 KB. An `AWL_PROFILE` file over 16 KB is
  left out with a note; it was cut (#213).
- `/context` names the system prompt in use (#213).
- The agy tool keeps to the model you set ([#117](https://github.com/AstralDrift/awl/issues/117)). Only the
  tool's description said to use a model you named, so a call could pick any model on your seat. Once
  `/agy model` or `AWL_AGY_MODEL` sets one, a call naming another is refused before agy starts. The new
  `AWL_AGY_MODELS` lists more models a call may name. `AWL_AGY_MODEL` set but empty holds calls to agy's own
  default model. With none of them set a call may still name any model; the tool's description, which the
  model gets when agy is installed, now says that a set model holds.
- When a file the model read changes outside awl's own tools (your editor, a watcher, a background job, a
  script), the next tool result says so once: `[changed since you read it: app.py]`. A command that names the
  file it changes gets no note ([docs/using.md](docs/using.md#files-changed-since-the-model-read-them), #152).
- A run can have a token budget, `AWL_BUDGET_TOKENS` or `--budget-tokens`
  ([#138](https://github.com/AstralDrift/awl/issues/138)): prompts and replies of every request, subagents
  included. The line after each tool result shows `tokens 1.2M of 3M`, the model gets one wrap-up note (with
  the deadline's `AWL_DEADLINE_WRAP`), and each request's `max_tokens` is lowered so that it and a final report
  still fit. The run then ends as `budget`: exit 1, in the run summary and the session's `end` record, and an
  error in `--output-format json`, which also gets a `budget` object (limit and tokens used). Unset, requests
  are unchanged.
- `AWL_METER=full` shows the model the run's tokens (in, cached, out) after each tool result without a budget
  too, and with `AWL_PRICE=IN,CACHED,OUT` (dollars per million tokens) the run's cost. There is no built-in
  price table ([#141](https://github.com/AstralDrift/awl/issues/141)).
- A subagent's cached input counts as cached in its parent's `/usage` totals; it was shown as new. The `usage` of
  `-p` counts background subagents that were still running at its end, too.
- Full screen: scrolled up, the text you read stays in place. A new line that wrapped, a resize or a taller
  input moved it. End returns to the newest output.
- The ← view says how a subagent ended: done, failed, stopped or timed out, with the reason. Every finished
  one read "saved", a failed one too. A failed background agent shows its reason and its log's path; it said
  "see its log" and not where. An agent that ends at `AWL_DEADLINE` reads "timed out", not "failed".
- During a turn each running subagent and background agent has a row above the timer line: task, step, current
  action, time, and how long it has been quiet. The ← view shows the running time and the quiet time too, and
  the state also when the list is narrow (windows of 110 to 148 columns hid it).
- The ← view lists background shell jobs: command, running time, exit code, and the end of the output,
  without the credentials that the finished output withholds. `x` stops one, after a question, with its whole process group. The model is told that the
  user stopped it, with its next tool result or your next prompt; that starts no turn. The status and timer lines
  count the jobs that run.
- A row too long for the window ends in "…" at every width: a tool's command stopped after 160 bytes without a
  sign, and output lines at the window's edge. Tabs, wide characters (Chinese, emoji) and Cyrillic are counted as
  the terminal draws them, and colour codes in a command's output no longer leave `[31m` behind. The ← preview
  keeps the indentation of code.
- The message that brings a background agent's result says "has failed; it said:" when the agent failed. It said
  "is done; its answer:" then too.
- Thinking is calm to watch. `peek` shows whole sentences, a new one every 2 seconds at most, in place
  of the newest six rows redrawn 30 times a second, where a word stayed about a second. The number of
  rows follows the window's height unless `AWL_THINK_ROWS` sets it, and the timer line counts the
  tokens thought so far. `/think last` still prints everything.
- Resizing the window while the model works leaves no old rows of the live area behind. Narrowing it left
  up to eight, and a window of six rows filled tmux's scrollback with hundreds.
- A command that runs for a second or more shows its newest lines while it works, with the number of
  lines and the time since the last output. Only a timer showed. They go through the credential scan
  of the finished output, and what later output could still make part of a key waits: the last letters and digits of an unfinished line, and
  lines of base64 until another line follows. Escape sequences are left out.
- Four views, on Ctrl-O, `/view` and `AWL_VIEW`: `compact` (one line a step, failures in full), `normal`,
  `detailed` (all thinking, commands, output and diffs) and `behind` the scenes (also tokens, cached
  share, context use and times of each request and call). Ctrl-O cycled the thinking view; it still
  reaches `off`, `peek` and `full`, each with its view, and `/think` and `AWL_THINK_VIEW` still set it
  alone. The status line shows `view` in place of `think`, which `AWL_STATUS` still takes. What the
  model is sent does not change.
- Full-screen mode: all of a command's output is dim, not only its first line, and any color that goes on over a line
  end stays.
- Wide and tall windows are used: tool lines, command output, diffs and the pinned checklist take their size
  from the window, not from fixed counts. A cut row ends in “…”, widths count columns and not bytes, tabs
  line up, and a color code no longer leaves `[31m` behind. In full screen, replies and thinking wrap at 100 columns;
  code, tables and tool output keep the full width.
- Replies, drafts and awl's own notes break between words, at 100 columns in a wider window, and a list item's or a
  quote's later rows keep its indent. They broke inside words at the window's edge. Prose copied with the mouse now has
  these line breaks; `/copy` gives the reply as written.
- The prompt is ready at once: the owl plays above it while you type, and stays in the scrollback. It held the first
  prompt back 1.6 s, or until a key.
- Chinese, Japanese, Korean and emoji: a draft that passes the end of a row is no longer printed again for every key,
  and table columns line up under them. `---:` aligns a column right.
- A resize redraws a draft of several rows at once; it stayed broken until the next key.
- A long table that streams counts its rows on the timer line; nothing showed until it was whole.
- `/resume`, `-c` and `-r` show the last prompt and the reply to it.
- Messages say what happened and what to do: no server and a server without a model are told apart, with an `AWL_URL`
  or `AWL_MODEL` example, and Omarchy Local AI is named only on Omarchy; a server's error is its message, not JSON; a
  retry names the server; a server that is slow to answer at start is named after a second; `/diff` outside a git
  repository is one line, not git's help. `awl -h` starts with what awl is.
- Full screen: a tab is as wide as a tab. A subagent's result ends with what it used, not with a note to the model.

## v0.4.5 (2026-12-23)

- Security: a command of the model's could reach the control socket of tmux or Herdr, and so run programs in your
  terminals, outside the sandbox. Every earlier version is affected when tmux was first started after awl's first
  command (with no tmux used since the last boot); when Herdr ran and awl's project was your home folder, `~/.config`
  or a dotfiles repository that `~/.config/herdr` links into, or `AWL_SANDBOX_WRITE` named `~/.config`; or when
  such a socket was in the project or more than two folders deep in `/tmp`. awl started inside tmux or
  Herdr in an ordinary project was not. What to do: update, and start awl again. If you ran awl in one of these ways
  with a repository or a model you do not trust, look at what your terminals ran and at your shell's startup files.
  Now these sockets are hidden, and when tmux or Herdr makes a new one that commands could reach, awl stops the sandbox
  (the running command and background jobs) and the next command has it hidden too. With your home folder or
  `~/.config` as the project, every other program's sockets there are hidden as well; `AWL_SANDBOX_SOCKETS` keeps
  the ones you name. What stays open is in [docs/safety.md](docs/safety.md).
- Security: `p` at a command's question allowed more than it said. It went on after `/new` and `/resume`, and it
  covered commands that run something else than they show: `p` for `find` let `find . -delete` run without a
  question, `p` for `echo`, `printf` or `test` a command hidden in a string. Now `p` ends with the conversation, is
  offered only for a list of everyday commands and build and test tools, and a command with `${…}` always asks.
  `python3`, `node`, `find`, `sort`, `sed`, `rm`, `git push` and others not on the list ask each time.
- A socket of another program that went away while awl started its sandbox (a display that closed) refused the
  command: `the sandbox did not start: bwrap: Can't create file ...`. awl now lists the sockets again and tries once more.
- Credentials are withheld in four more places: a background agent's answer and other notices awl adds to a
  message, the agents view's preview of a session written with `AWL_REDACT=off` or before redaction, session titles
  (the agents view, `/resume`, desktop notices), and the error of an MCP server that does not start.
- A guarded path that is a link (`AGENTS.md`, `.agents`, hooks) and that you replaced or removed while a background job ran stays
  as you left it. Until now awl moved yours to `<name>.awl-refused`, or put the link you removed back. Commands can no longer replace
  such a link at all; with `AWL_SANDBOX=docker` awl keeps what is there and tells you.

## v0.4.4 (2026-12-23)

- Security: `.git/config`, `.git/hooks`, `AGENTS.md`, skills, mise configs and the other files awl keeps read-only to
  the model's commands lost that when something outside the sandbox replaced them during a session: `git config`,
  `git push -u` or `git branch` with `-D` or `--set-upstream-to` in another terminal, an editor that saves by renaming, a write you
  approved. Until awl was started again, a later command could change the file, and git, mise and later sessions act on what these
  files say. Every earlier version is affected, with bubblewrap and with Docker. If you ran awl that way, look at
  `.git/config` and `.git/hooks` (also with `git config --local --list`), and at `AGENTS.md`, `.agents` and mise configs in
  `git diff`, for anything you did not write. Now awl ends the sandbox when such a file is replaced, with
  the command and background jobs running in it, and the next command has the new file read-only. **This does not
  close it whole:** a process already running and waiting for that can still write to the file once, sometimes more,
  before awl ends it. What it wrote stays, and git runs the programs `.git/config` and hooks name. awl then names the
  file: look at it before you use git there again. More in [docs/safety.md](docs/safety.md).
- A guarded file of yours (`AGENTS.md`, `.agents`, git's and mise's configs) that is away for a while during a session (another
  branch, a stash, a rebase), or that you make while no command runs, stays where it is and is read-only
  to the next command (not yet a link you change while a background job runs). Until now awl moved one that was not there when it started to `<name>.awl-refused` and said a command
  had made it.
- When other programs use up the system's inotify instances or watches, commands run all the same: awl then looks 20
  times a second whether a file it keeps read-only was replaced, and says once which setting to raise.
- Security: the model's commands could change awl's own `mcp.json`, `accounts.json` or `trusted` in a session run in
  `~/.config` or `~/.config/awl`, in a dotfiles repository that links from there lead into, or with `XDG_CONFIG_HOME`,
  `AWL_MCP` or `AWL_ACCOUNTS` naming a place in the project, or in any project when the way to them led through `/tmp`
  or `~/.cache`. A later awl in any project used them: they name programs
  it starts outside the sandbox and folders it trusts. If you ran awl that way, look at the three files in
  `~/.config/awl` (and where those variables point) for anything you did not write. Now they are read-only to commands,
  `write` and `edit` there, and the rest of the project stays writable. Where that cannot be made certain (awl started
  in the home folder with `~/.config` a link, a link in the project on the way to them, a missing or hard-linked file), commands
  do not run and awl says which path and what to do; `awl -p` exits 2. Other projects see no change. `awl quota`
  no longer reads an accounts file that a session in the same folder would not (in your home folder, say). A relative
  `XDG_CONFIG_HOME` is ignored. What is not covered is in [docs/safety.md](docs/safety.md).
- Every context reset keeps the user's newest message and the checklist. From the second reset
  on both were lost, so a resumed or interactive session went on with only its first prompt.
  A message that starts with `[Context reset:` is kept too, notes awl writes itself no longer
  take the user's message's place, and `AWL_CTX_MODE=compact` carries the message as well.
- A context reset keeps the user's earlier messages too, not only the first and the newest: after a
  short follow-up ("yes") the request it followed was gone. The newest one the reset would drop is
  kept whole; the others share 16 KB, less in a small window, a long one by its start and end. A run with one prompt sends what it sent before.
- A call to any tool whose arguments are stuck repeating is stopped as it streams, once 256 KB in a row are one
  block of at most 8 KB repeated exactly; until now only a `bash` command too long to start was. No call of that reply runs, the
  model is told, and a third stopped reply in a row fails the run. `AWL_REPEAT=off` turns it off (#202).
- With no sandbox (`AWL_SANDBOX=off`, a benchmark container), a model's `pkill -f NAME` no longer ends awl when the
  prompt names NAME: awl blanks the prompt on its command line (`-p`, `--bg`) once it has read it, and the Harbor
  adapter passes the task in a file, not on the command line of the shell that starts awl.

## v0.4.3 (2026-12-22)

- A private key is withheld when each of its lines has something before it, such as the line numbers of awl's own
  `read`, `cat -n`, `nl` or `grep -n`, a path, a diff's marks or indentation. `read` with an offset inside a key shows
  none of it, nor do `edit`'s messages while its BEGIN line stands, and `tail key.pem` is recognized by its END line. What is still not known is
  in [docs/safety.md](docs/safety.md).
- More credentials in colored output are withheld: a key or an AWS secret key's name with a color code inside it
  (`grep --color` with a partial match), a private key printed with a code on each line (`bat`, `grep`), and a key
  after a color code that awl's own cut of a long output went through. Two private keys cut off one after the
  other are both withheld. Text like `sk-sk-sk-…` no longer takes time that grows with the square
  of its length (0.5 s for 64 KB).

## v0.4.2 (2026-12-22)

- Withhold a credential printed right after a color code (`jq -C`, colored logs) like any other. The code's last
  letter counted as part of the word, so the key reached the model and the session file. A key with a
  color code inside it, as `grep --color` prints one it matched in part, is still not recognized.

## v0.4.1 (2026-12-21)

- Clean up the original process group when a descendant keeps the output pipe open (#209).
- Stop repeated streamed Bash commands that already exceed Linux's single-argument
  limit. Discard the interrupted tool batch before execution and stop on the third
  consecutive repeat. Set `AWL_REPEAT=off` to disable this guard (#210).
- At the end of a normal reply, report checklist items left open during the run.
  Headless runs also report background jobs still unfinished after waiting.
  These notices add no model calls (#211).

## v0.4.0 (2026-12-21)

For transformations and optimizations, awl now asks the model to check a boundary case
and compare preserved output with the original in one command. This adds no mandatory
model turn. See the local comparisons in the README.


**A run can have a deadline, `AWL_DEADLINE` or `--deadline`** ([#115](https://github.com/AstralDrift/awl/issues/115)).
awl had only a step limit, so a benchmark's agent timeout killed it mid-task, often before the answer was written
(most failures in awl's Terminal-Bench runs were 900-second timeouts). With `AWL_DEADLINE=S` (seconds for a run, for
`awl -p` counted from awl's start, or `@` and a Unix time), the time after each tool result reads
`[time 3m12s of 15m, …]`; at 80% of it (`AWL_DEADLINE_WRAP`) the model is told once how long is left and to finish
the essential work and leave the deliverable in place; a bash call's timeout is cut to the time left, and a command
still running then goes on as a background job as at its own timeout. A tenth of the time, at most 60 s, is kept for
the report: from then no more tools run (a reply's calls still waiting are answered `not run`), and awl asks for the
final report as at the step limit, without thinking, then ends the run as `deadline`: exit 1 under `-p`, `deadline` in
the run summary and the session's `end` record, an error in `--output-format json`. A subagent gets its parent's stop
point as an absolute deadline, so it ends first, and comes back with its report. Unset, nothing changes. The arena
passes it on request: `arena/run.py --deadline M` gives awl the timeout less M seconds, and the Harbor adapter with
`AWL_TB_DEADLINE=on` gives it Harbor's agent timeout less 30 s for Harbor's teardown, for the A/B the issue asks for. A
failing request is not retried past the stop point (the run goes on to the report) and the report is not retried or
waited on past the deadline itself, so a server that is down near the end cannot hold awl past it; `@0` is refused;
the meter's time counts from where the deadline does; a typo in `AWL_TB_DEADLINE` only loses the deadline.
**Evolve lessons are per-edit records with a verdict** ([#128](https://github.com/AstralDrift/awl/issues/128)).
`arena/evolve.py` writes `lessons.jsonl` instead of appending to `lessons.md`. Each probed edit records the prompt diff, paired pass and wall per task, recoveries and regressions, and a verdict: `helped`, `hurt`, `no effect`, or `confounded`. The verdict is `confounded` when only one run backs the difference or the rerun does not repeat it. The proposer sees every distilled entry plus the last 10 records. An old `lessons.md` is migrated once. The 10-step measure of repeated hurt or no-effect edits is local work ([#168](https://github.com/AstralDrift/awl/issues/168)).
**Arena session mining (`arena/mine.py`)** ([#112](https://github.com/AstralDrift/awl/issues/112)).
`arena/mine.py` reads awl session files and prints, per detector, hits, hit rate per run, pass rate with and
without a hit when a results file gives a verdict, and sample `file:step` citations. The detectors cover a
re-read after edit, `status: invalid` by tool and missing key, a background `&` with no redirect followed by
`curl` 000, a cut bash result followed by "not found" without reading the log, a repeated edit-miss, loop-detector
notes, max-steps endings, and a final question under `-p`. `arena/README.md` holds the rules for using a
detector. `evolve.py` writes paired recoveries and regressions to `lessons.md` and rejects a proposal whose
detector fires on most passing runs. The last month of arena sessions is not mined here
([#162](https://github.com/AstralDrift/awl/issues/162)).
**A mid-session model switch can drop the old model's reasoning** ([#116](https://github.com/AstralDrift/awl/issues/116)).
`/model` and Ctrl-P keep the conversation. With the default `AWL_KEEP_REASONING`, each earlier turn still
went back with `reasoning_content` written by the old model. `AWL_SWITCH_REASONING=keep|drop` chooses:
`keep` (the default) leaves that as it is; `drop` strips `reasoning_content` from turns written before
the switch. The session file gets a `model` record with `from`, `to` and `step`. The default stays
`keep` until the live switch A/B in [#166](https://github.com/AstralDrift/awl/issues/166).

**`awl -p` stops before its first request when the sandbox cannot run commands** ([#159](https://github.com/AstralDrift/awl/pull/159)).
In a container without bubblewrap, or where it cannot start (a benchmark's task container, a CI job), `awl -p`
went on with every command refused, so a run spent its whole time limit failing with nothing that pointed at the
cause. Now, with `AWL_SANDBOX` unset, `-p` in Auto, Full access or Plan mode tries bubblewrap alone (its namespaces,
`/proc` and `/dev`, a shell that does nothing) before its first request, and when bubblewrap is missing or does not
start it exits 2 with one line on stderr: why (bubblewrap's own
error when it did not start), and the ways on: `AWL_SANDBOX=off` in a throwaway container or VM made only for the
run, `AWL_SANDBOX=docker`, or `AWL_SANDBOX=on`. `--output-format json` prints the same line as its `error`, and so
does `AWL_SUMMARY`. awl still never runs commands unsandboxed on its own. Supervised and Auto-accept edits, which
refuse every command under `-p` anyway, the TUI, background agents and subagents go on as before; the TUI now also
says once, on a note, when the sandbox does not start. [docs/safety.md](docs/safety.md#running-awl-in-a-benchmark-or-ci-container)
has what to set in a benchmark or CI container and what `AWL_SANDBOX=off` leaves unprotected there. The Harbor
adapter sets `AWL_SANDBOX=off` after the host's settings, so a host's own `AWL_SANDBOX` no longer reaches the task
container. Breaking for an embedder that runs `awl -p` where bubblewrap cannot start and wants the run with every
command refused (read, write and edit only, as inside an outer sandbox that cannot nest it): set `AWL_SANDBOX=on`.
**CI reports binary size and no longer fails the build for it. WSL and macOS are not maintained** ([#193](https://github.com/AstralDrift/awl/pull/193)).
A small static binary is still the aim. `tests/check.sh` still prints the size, and a source
commit still names a size, RSS, or startup figure. A larger binary does not fail `zig build check`
or CI. Pull-request CI runs the end-to-end suite and the sandbox suite as separate jobs, so they
run at the same time. On a pull request the release job builds the shipped bytes and runs
`tests/check.sh`; the full suites on those bytes run on `main`, nightly, and by hand. CI is native
Linux only (x86_64 and aarch64). The WSL workflow is removed. macOS was never in CI.
**`arena/evolve.py step --k` proposes several candidates, then composes one prompt** ([#129](https://github.com/AstralDrift/awl/issues/129)).
`--k K` asks for K edits from the same evidence and probes each once. It then asks for one composition. The general role edits how awl works. The model role edits only a profile suffix. The composer may answer `KEEP`. A composed prompt uses the same pooled adopt rule as a single edit. A step without `--k` still proposes one edit. The K=1 vs K=2 GPU comparison is [#169](https://github.com/AstralDrift/awl/issues/169).


**Arena runs keep task answers away from the proposer and from Terminal-Bench trials** ([#132](https://github.com/AstralDrift/awl/issues/132)).
`evolve.py` refuses a step when the evidence holds a checker string, expected output or the arena canary.
Task containers map GitHub and Hugging Face hosts to `127.0.0.1`. terminus-2 and arena harnesses run on the host with those names mapped to `127.0.0.1` for that run only. A raw IP is not blocked by that map. Each arena run keeps its own home and harness state.
**After a command, list the files it changed (`AWL_CHANGES=on`, opt-in)**. The model is not told
which files a command created, modified or deleted, so after a test run or a code generator it
runs `git status` or `ls` to find out. With `AWL_CHANGES=on`, awl diffs the working directory
before and after the command (`git diff-tree --name-status` in `/undo`'s repository) and appends
`[changed while it ran: +new.txt, ~src/a.py (you read it), -old.log]`, at most 20 paths, with a
count for the rest. A path the model read is marked. Plan-mode commands and background jobs are
skipped. Under `-p` the trees are taken only when the setting is on; `/undo` still tracks
commands only in the TUI. Off by default until a local A/B on a real model shows it saves
requests without losing tasks. After Pikachu's change report
([govijr/Pikachu](https://github.com/govijr/Pikachu)).
**Background agents and the agents view wake on file events** ([#122](https://github.com/AstralDrift/awl/issues/122)).
A background agent waiting for approval checked `<session>.answer` every 300 ms, so a yes sat idle for up to that long.
The agents view re-read live states every 250 ms and the session list every 2 s, and both woke while nothing changed.
The agent now watches the session directory for the answer file and the view watches it for new, moved and deleted
files and for writes to the `.live` files. Without inotify the agent checks every 5 s and the view keeps the old intervals
as a fallback (a crash releases a lock without writing).
**Sessions export as ATIF trajectories** ([#111](https://github.com/AstralDrift/awl/issues/111)).
`python3 arena/atif.py SESSION.jsonl` maps one session file to one ATIF-v1.7 trajectory: agent
`awl` with version, commit, model and tool schemas; user and agent steps; tool calls matched to
results by the first unused message with the same id; per-step prompt, completion, cached and
reasoning tokens and duration; totals; subagents embedded with their own `trajectory_id`. Records
ATIF has no field for (tool status, exit, job, approval, context reset or summary, end outcome)
go in `extra`. A compacted, reset or rewound run keeps every message line. The converter is
`arena/atif.py`, not the awl binary: the release size budget has little room, and Harbor converts
on the host after the trial. The Harbor adapter writes `trajectory.json`, declares `atif=True`, and fills token counts.
Cost is filled when a proxy log with a `cost` field sits beside the trial.

**The default step limit is 10000 model calls, a guard rather than a budget** ([#157](https://github.com/AstralDrift/awl/pull/157)).
`AWL_MAX_STEPS` defaulted to 200 model calls per prompt, so a long task that was still making progress was cut off
and scored as a failure on a benchmark run with awl's defaults, such as Harness Hub's leaderboard (no step limit;
Terminal-Bench 2.1 gives some tasks an hour or more, up to 12000 s, and awl has taken a step every 1.6 to 15 s).
The default is now 10000, in the TUI, `-p` and each subagent alike, so the benchmark's own time limit comes first and
the limit only stops a run that never ends; awl's loop detector notes a repeated call but stops nothing. The wrap-up
note now comes a twentieth of the limit before the end when that is more than ten steps (500 steps before the
default), so a long run has room to finish. `arena/board.sh` no longer sets `AWL_MAX_STEPS`. For embedders who relied
on the old cap: set `AWL_MAX_STEPS=200`. Other harnesses checked: mini-swe-agent (no limit by default, 250 in its
SWE-bench config), OpenHands (500 per run), pi (no limit).

**A reply stuck repeating itself is stopped, and the model told to go on** ([#133](https://github.com/AstralDrift/awl/issues/133)).
A model in a loop (local models such as Qwen and DeepSeek loop most in their reasoning) said the same passage
over and over until the token cap: one Qwen reply ran 69K tokens and used up a task's time limit. Now, as a reply
streams, awl looks at the end of its reasoning and of its text (never at a tool call's arguments, and not once a
call has started): when it is the same block of 200 bytes or more said at least 4 times back to back, over 4 KB
or more, awl closes the connection so the server stops generating, keeps the reply up to the block's first copy,
and adds a short note that it was repeating itself and should go on. After a loop in the reasoning the next request
asks for no thinking, as after `AWL_THINK_MAX`. A third such reply in a row fails the run (`-p` exits 1). Each stop
is a `repeat` record in the session file (`in`, `block`; docs/embedding.md). Tables, similar lines of code and a log
quoted once repeat lines, not a whole passage word for word, and text made of a unit under 200 bytes said over
and over (one line or one byte, a JSON array of one object, a blank grid) counts only past 16 KB. A tool call
written as text over and over gets the note for a call written as text, which says it did not run; it still
counts toward the three in a row. On by default, so benchmark runs with default settings get it; `AWL_REPEAT=off` turns it off. After Stencil's
harness playbook ([stencil.so/blog/harness-playbook](https://stencil.so/blog/harness-playbook)), which detects
repetition loops.

**A repository's own `AGENTS.md` loads only in a trusted folder** ([#139](https://github.com/AstralDrift/awl/issues/139)).
Its skills and prompt files already waited for trust; its `AGENTS.md` and `GEMINI.md` files went into the system
prompt in every folder, so a cloned repository could put text in front of the model that awl refused from the same
repository's `.agents/skills/`. They now follow the same decision: the TUI's question at the start names them
(`y` this time, `a` always), `-p` and `--bg` load them only with `--trust` or the folder's line in
`~/.config/awl/trusted`, `-p` says on stderr how many were left off, and the welcome counts them as off. Your own
`~/.config/awl/AGENTS.md` loads as before. A subagent or advisor is now started with `--trust` when its parent was
trusted, so it gets the project's `AGENTS.md` and skills as its parent does, and a prompt it is given that starts with
`/NAME` expands the project's prompt files. agy reads the folder's own `GEMINI.md` and `AGENTS.md` itself, whatever
awl decided ([docs/agy.md](docs/agy.md)). Breaking for scripts that relied on a repository's
`AGENTS.md` under `-p`: add `--trust`, or the folder's line to the trust file. The arena's adapters, the Harbor adapter,
`dogfood.sh` and `qa.sh` pass `--trust`, since other harnesses read a task's `AGENTS.md` unasked. After Freehand
([microsoft/FreeHand](https://github.com/microsoft/FreeHand)), which loads `AGENTS.md` only in a trusted folder.

**An empty reply is asked for again, and three in a row fail the run** ([#143](https://github.com/AstralDrift/awl/issues/143)).
A reply with no text and no tool call (an engine hiccup, or an answer left in the reasoning) used to end the run as
done, so `awl -p` exited 0 with an empty answer. The same request now goes again a second later with nothing added
to the conversation, twice at most, and a `retry` record (`reason: empty`) goes in the session file; a third ends the
run as failed with "no answer was received" (`-p` exits 1, the summary's status is `error`). A subagent behaves the
same, so its result now says no answer was received instead of "the subagent ended without an answer". Cut replies
keep their own notes, and with background work running an empty reply waits for it as before. After Freehand
([microsoft/FreeHand](https://github.com/microsoft/FreeHand)), which retries such a reply up to 3 times.

**A tool call written as text is asked for again, not taken as the answer**
([#133](https://github.com/AstralDrift/awl/issues/133)). When a server's tool-call parser misses a call (a
parser flag that does not match the model, a call after a long reasoning block, a slightly different format),
the call arrives in the reply's text, and awl took that reply as the final answer: the run ended looking
finished, with nothing run, silently under `-p`. Now a reply with no tool calls whose text ends with a call to a
tool awl offers or an MCP server's gets a short note: make the call through the tools interface, or give the
answer again if the text was only an example. Formats: `<tool_call>{"name": …}</tool_call>`, GLM's
`<tool_call>NAME<arg_key>…`, Qwen3-Coder's `<function=NAME>…</function>`, Mistral's `[TOOL_CALLS]NAME[ARGS]{…}`,
and a JSON object (or an array of them, after `[TOOL_CALLS]` or Llama's `<|python_tag|>` too) alone on its lines
with `name` and `arguments` (or `parameters`), fenced or not. A thinking model's call written into its reasoning, with no text, counts too, as does `Bash` for `bash`. The text itself never runs.
After two such notes in a row a third such reply fails the run and names the server's tool-call parser as the
likely cause. Each one is a `text_call` record in the session file (docs/embedding.md). Only a call that ends the
reply counts: an example followed by prose, a `<tool_call>` example in a code fence, a tool's schema or a JSON
answer without `arguments` is still an answer (an answer that must end with call-shaped JSON should end with a
line of prose after it). Harness Hub's leaderboard says its Qwen4 servers pass a call they cannot parse on as
the model's text.

**Planned steps without a request in between (`AWL_PLAN=on`, opt-in)**. The bash tool takes `then`: the
commands the model already knows it will run next (build, then test, then lint), each with a guard on the
result before it (`exit`, default 0; `contains`). awl runs them after the call while the guards hold and stops
at the first that does not, so the model is asked again only where it has something to decide. Each step goes
through the same approvals, sandbox and redaction as any bash call (a step cannot ask for the network), comes back under
`[then N: COMMAND]`, and gets its own `tool` record and run-summary entry (`"then": N`). A step with an unknown
key is refused, so a misnamed guard never runs a step unguarded. After HarnessMinusMinus's guarded decision reuse
([arXiv 2610.32813](https://arxiv.org/abs/2610.32813)). Off by default until an A/B on a local model shows it
saves tokens without losing tasks ([docs/using.md](docs/using.md#planned-steps-awl_plan)).

**A server started with `&` keeps working** ([#107](https://github.com/AstralDrift/awl/issues/107)). awl stopped
reading a command's output once the command exited, so a process it left running in the background that still
wrote to that output (`python3 -m http.server 8000 &`, `nohup … &`) stalled or died at its next write, and every
request to it hung. awl now keeps reading that output into the command's log file, says so in the result
(`[a process it started in the background still has this output open: …]`), counts it as a background job and
stops it when awl ends. `-p` does not wait for it. Up to 16 such processes are kept, apart from the 16 background
jobs; past that, awl closes the output as before.

**Long bash output is cut on whole lines, and progress bars show only their last frame**
([#110](https://github.com/AstralDrift/awl/issues/110)). The marker between the first and last part now gives
the omitted line numbers in the log file and the `sed -n` and `grep -n` commands to read them, instead of a byte
count; a cut falls between lines, or, inside a line too long to keep whole, between UTF-8 characters. Text that a
`\r` overwrites on the same line is dropped as it comes, so a progress bar no longer fills the first 8 KB or the
last 12 KB. The log file keeps the bytes as written. Embedders that parsed
`[… N bytes omitted; full output (M bytes) in LOG …]` should read the new marker
([docs/embedding.md](docs/embedding.md#tool-results)).

**An edit's result shows the changed lines** ([#108](https://github.com/AstralDrift/awl/issues/108)). After
`edited PATH at line L (-A +B lines)` comes each change as the file now reads, with a line before and after,
numbered as `read` numbers lines (about 3 KB at most; `replace_all` shows its first three places). A model can
check its edit and anchor the next one without reading the file again.

**Argument names from other harnesses work** ([#109](https://github.com/AstralDrift/awl/issues/109)): `file_path`,
`cmd`, `old_str`/`new_str`, `oldText`/`newText`, `contents`, `start_line` and the others in
[docs/embedding.md](docs/embedding.md#tool-results) are taken as awl's own names, unless the call also sends
those. A call that is still invalid is told every parameter the tool takes and which names it sent that the tool
does not take, instead of only what is missing.

**A second "context too long" in one run no longer ends it.** awl reset (or, with `AWL_CTX_MODE=compact`,
summarized) the context once per run after the server said the request was too long; a second such answer
failed the run. It now does so again each time, while each one shrinks the context, up to 3 a run. A 413, a
422 whose message says the request is too long, and a "context length" error event in the stream now do it
too, where they were retried as plain errors or failed the run.

**A reply cut off mid-stream is asked for again.** A connection lost (or an error event) after some of the
reply had arrived ended the run, though nothing of the reply had been kept or run. It is now retried like a
failure before the first token, with the same backoff, and the note says the text shown so far is dropped;
`awl -p` that already printed some of the text still fails, so its output is never the cut text and then the reply.

**SIGTERM, SIGHUP and SIGQUIT put the terminal back before awl exits**, and `Ctrl-\` no longer ends awl
during a turn. A closed terminal window, a `kill` or `Ctrl-\` left the shell raw, with no echo and on the
alternate screen; now awl leaves the full screen and the agents view, turns paste and mouse reports off and
exits 128 plus the signal's number. `awl -p` is unchanged: those signals still end it at once.

**More keys are withheld from the model** ([docs/safety.md](docs/safety.md)): AWS secret keys (after a name
such as `aws_secret_access_key=` or `"SecretAccessKey":`, or within 160 bytes after an access key id),
Stripe (`sk_live_`, `rk_live_` and their test keys) and Google (`AIza`) API keys, and GitLab (`glpat-`),
Hugging Face (`hf_`) and npm (`npm_`) tokens. A key cut in two where long output is cut short (a command's
first 8 KB and last 12 KB, a line over 2000 bytes, an MCP result over 48 KB, an agy answer at its cap) no longer gets through in pieces: the key bytes on each
side of the cut go with it. The files the model attaches for the advisor are redacted too; they went to the
other model as they were.

**An edit keeps a CRLF file's line endings** when the text it replaces is one line: the new text's lines
ended in a bare `\n` and the file had both endings. The new text takes the ending of the line it lands on.

**Commands no longer reach the host's sockets outside `/tmp` and `/run`** ([docs/safety.md](docs/safety.md)).
lxd's `/var/snap/lxd/common/lxd/unix.socket` and incus's `/var/lib/incus/unix.socket` were reachable, and give
root to anyone in their group. Every socket the kernel lists with a path (`/proc/net/unix`) that you could
connect to is now hidden when the sandbox starts, at any depth, except the project's own and SSSD's
name lookups; `AWL_SANDBOX_SOCKETS` keeps named ones (the Nix daemon's, for `nix` in a command).

**Commands can no longer plant code in the caches your own builds and hooks run.** `~/.cache/pre-commit`,
`~/.cargo/registry/src` and `~/go/pkg/mod` are read-only to them and to write and edit: pre-commit, cargo and Go
use what is there, and a new hook, crate or module needs your own run first. zig builds in a cache of its own,
`~/.cache/awl-sandbox/zig`, so its first build in the sandbox compiles what your cache already had, and a
package your cache holds is fetched again (with the network).

**mise's project configs are guarded** like `AGENTS.md`: `mise.toml`, `.mise.toml`, their `.local` twins,
`.mise/`, `.config/mise/` and `.config/mise.toml` are read-only to commands, one a command creates is moved
aside, and write and edit ask. mise runs a trusted config's hooks and `[env]` in your shell at every prompt.

**A server's empty error no longer crashes awl.** An event-stream line that is only `data:`, or an error with an
empty message, ended awl with `awl: panic: mmap`; it is now reported and retried like any other server error.

**`/undo` puts back a file the turn named two ways.** A turn that edited `src/a.zig` and then its absolute path,
`./src/a.zig` or a link to it saved the file twice, and `/undo` left it as it was after the turn's first edit.
It is now saved once, as the turn found it.

**A fetch you allowed no longer follows a redirect to another site** ([docs/safety.md](docs/safety.md)).
The yes was for one URL, but up to 5 redirects went on to any host, the host's localhost and 169.254.169.254
included, outside the sandbox. Now a redirect to another scheme, host or port stops and the model is told
where it leads; fetching that URL asks again. Where fetch does not ask (Full access, or Auto with the network on or
`AWL_SANDBOX=off`) it is still followed. A `Location: //host/path` redirect now goes to that host, not to a path on
the first one.

**`awl -p` filters the reply on a terminal** as the TUI does: control bytes and C1 controls from a file the
model read no longer reach the terminal (OSC 52 clipboard writes, titles). A pipe or a file still gets the
bytes as sent.

**Commands no longer see `__MISE_DIFF`**, mise's encoded record of what it set, which holds the values of
tokens loaded through mise's `[env]` even though those variables themselves are withheld.

**`AWL_SANDBOX=docker` runs the model's commands in a Docker container** ([docs/safety.md](docs/safety.md#the-docker-sandbox)),
for machines where bubblewrap cannot start and you cannot change that without sudo (stock Ubuntu 24.04) but
may run containers. One container per session, with the same mounts as the bubblewrap sandbox and the
settings of Berry's Docker sandbox: no network (Docker's bridge when allowed), a read-only root, no
capabilities, `no-new-privileges`, limits on memory, processes and file size (`AWL_SANDBOX_MEMORY`, `_PIDS`,
`_FILE_SIZE`, and `_CPUS`), your uid, an installed image (`AWL_SANDBOX_IMAGE`, default `ubuntu:24.04`) run by
its ID and never pulled, and only a local Docker engine. The container ends with awl. bubblewrap stays the default.

**`AWL_SANDBOX_HIDE=path:path` hides files and folders of the project from the model**
([docs/safety.md](docs/safety.md#hiding-files-from-the-model)). Commands find a device they cannot open
or an empty read-only folder there, and cannot change, remove or move it or a folder above it; `read`,
`write`, `edit`, `@file`, `/undo` and the AGENTS.md and skill loaders skip it, through links too. Your own links
from before awl started are followed, and where they lead hidden too; a link made, changed or removed at a hidden path while awl
runs (or a second name of a hidden file, or a hidden path gone) stops every command until you undo it or start awl again.
Every hidden path must be there at the start (create it first, even empty), and a hidden folder may hold no link
and no file with a second name: else awl exits 2 and names them. A hidden path
replaced while awl runs stops the sandbox and the model is told why; a command already running then can read
the new contents first, so save secrets while the agent is idle. An entry awl cannot
use stops it (exit 2), and so does a path outside the project; the welcome lists the hidden paths, and says when git tracks one. With
`AWL_SANDBOX=off` only the file tools refuse, and awl says so at the start.

**The note after a context reset carries progress** ([docs/using.md](docs/using.md#long-sessions)). It
listed only the files changed by write and edit, so a run that edits with bash heredocs showed none, and in
the arena the model spent most turns after each reset rereading (rollout: 74% of its turns, `docs/MIGRATION.md`
reread 6–29 times a run). Now `<modified-files>` also lists each file read in the project whose time stamp
is after awl started (a command changed it), and `<last-progress>` holds the model's newest words before the
reset (its text, else its reasoning; 400 bytes at most, the note's own markers defused). Both come from the
session itself, with no model request.

**A request without thinking no longer fails on llama.cpp's Qwen4 template.** After a reply cut off
mid-thought, past `AWL_THINK_MAX`, or under `AWL_THINKING=off`, awl sent `enable_thinking: false` with its
`reasoning_effort`; that template raises on the pair (HTTP 500), awl retried it five times and the run failed
(12 arena sessions on 12-16). Now that 500 sends the request once more without the effort, and later no-think
requests leave it out until `/model`; servers that take the pair (vLLM, OpenAI-shaped) still get the effort. A 500
from any other chat template exception (`Jinja Exception`) is not retried, and an effort with a quote or
backslash is not sent.

**A background job or agent that finishes while the prompt sits empty wakes the model.** Before, the TUI
told the model only with your next prompt. Now its notice starts a turn of its own, as awl's message, and
the model goes on, as under `-p`. While you are typing a draft it still waits for that prompt.

**Background work tells the model when it is done** ([docs/using.md](docs/using.md#subagents)). A background bash job's exit reaches the model with no polling: when the model's reply has ended,
the exit comes as a message and the model goes on (before, it heard only if it called another tool, and
`-p` killed the job as it exited). `-p` waits for one still running when the reply ends (up to 10 minutes for a background agent, 30 s for bash jobs alone: a server never exits). The agent tool takes `background: true` (an id at once, the answer later as a message, several
at a time) and `stop: N`.

**Subagents show while they run** ([docs/using.md](docs/using.md#subagents)). While the agent tool's subagents
work, the timer line says `◆ 2 subagents running · ←`, and the ← view lists each one indented under its parent
session (`└ agent: <its prompt>`), finished ones of past turns too. `⏎` on one shows its live transcript, `x` stops it.
A subagent keeps a `.live` status file while it runs, as a background agent does.

**Old tool outputs are no longer trimmed by default, and the context reset moves from 80% to 85%.** Each
trim edited an old message, so the server reread the prompt from there. Kept whole, the cached prefix
holds until the one reset. In the arena (Qwen4-35B-A3B, 18 runs an arm on recall, migrate, issues, logapi,
calc and rollout) passes were equal (10/18 each), uncached prefill fell 69%, the prompt cache hit rose
from 47% to 64% and model time fell 41% (arena/LOG.md, 2026-12-16). `AWL_ELIDE=on` and `AWL_RESET_AT=80`
bring back the old behavior; images read earlier are kept until the reset too, unless `AWL_ELIDE=on`.

**Ctrl-O cycles the thinking view everywhere, and the status line shows it.** At the prompt Ctrl-O printed the
last tool output again on every press; now it cycles `off`, `peek`, `full` there too (for the next turn), and
the status line under the prompt names the view (`think`, a new `AWL_STATUS` item, on by default).
`/expand` prints the last tool output or the prompt a `/command` sent, and Ctrl-G opens a draft taller than
the screen in `$EDITOR`.

**MCP servers.** awl uses the tools of Model Context Protocol servers over stdio (JSON-RPC 2.0, one message a
line: initialize, initialized, tools/list with its pages, tools/call; a ping from the server is answered). The
config is the `mcpServers` shape Cursor uses (`command`, `args`, `env`, `disabled`), in
`~/.config/awl/mcp.json` (a project's `.agents/mcp.json` is not read: its servers would run the project's
code); `AWL_MCP=FILE` reads another file, `AWL_MCP=off` none, and `AWL_MCP_TIMEOUT` (60 s) bounds a start and a
call, a server that writes forever included. Servers start with awl and the first request waits for them; their
tools join it as `server__tool` with the server's description and input schema, up to 32 KB of schemas a
request (`/mcp` names what was left out). Results come back as text (48 KB at most), images attached as `read`
attaches them. A server that hangs, exits or answers nonsense is stopped and noted once, and so is one whose
call times out; Esc cancels a call; stderr goes to `~/.local/state/awl/sessions/mcp-NAME.log`; servers end with
awl. The servers run as you, outside the sandbox, so every call asks y/n in every mode but Full access, `awl
-p` starts none unless in Full access, and `AWL_NETWORK=off` starts none. Nothing the model's commands write is
run: a config or program they can write is refused; a server runs in its config's folder with a `PATH` without
their folders, without code-loading variables (`PYTHONPATH`, `NODE_OPTIONS`, `VIRTUAL_ENV`, `GIT_*`, ...) or
variables naming a place they write, and with its own temporary folder and caches; none starts while awl's
session folder is in a folder commands can write, and the config, which holds tokens, is hidden from them in
every mode, awl's own config folder whole (from `read` too, and made where commands would see it), so a config saved there by a rename or made while awl runs stays hidden; no command can
write the config or swap its folder for a later session, and no server starts through a link in a folder of
yours on the way to the config or awl's state (docs/safety.md). `/mcp` lists the servers, their state and
tools. No HTTP transport yet.

**`/undo` and rewind put back what commands changed.** Before and after each of a turn's commands, awl
records the working directory as a tree in a git repository of its own (`~/.local/state/awl/sessions/undo/`,
hidden from commands; the project's `.git` is left as it is; `.gitignore`d files are left out; bytes stored as
they are, whatever `.gitattributes` says). In the sandbox that git runs in a sandbox of its own that sees what
commands see (no network; started once, and again when the commands' sandbox restarts; 1-2 ms a
command over plain git), so a folder swapped for a link while it
reads leads nowhere. Undo puts back every file the turn's
commands changed and removes the ones they created, listed like the write and edit changes; a file the edit
tool and then a command changed is put back once, as it was before both. It leaves alone a file that changed
between the turn's commands or since the turn without them (your editor, a background job; a change made while
a command runs counts as the command's), a file unreadable during the session, a guarded file and what the guard
moved aside, names the files a `.gitignore` the turn changed hides, and never removes one that was there untracked (ignored, unreadable, a nested
repository's). What it undid, as it was at `/undo`, and what it wrote back stay in that repository for 7 days; if git fails, nothing changes, and rewind goes
on with the older turns. The git awl runs there can run no other git, so it never looks inside a nested
repository (whose fsmonitor or filters would run outside the sandbox). Not tracked: without `git`, in your home
folder, `/` or a folder holding awl's state, files over 16 MB, unreadable files, files inside a nested
repository, for the rest of the session once a snapshot takes over 5 s (the session's first, before any command:
the folder is then skipped for a day; the first time in a folder, 1.8-3.2 s for 22k files / 500 MB) or 2 s (later ones: 20-45 ms there), and in `-p` runs. One undo puts
back at most 256 MB. `/undo` says once when the session does not track
them. A shadow repository no session used for 30 days is deleted; old versions are pruned when a session
starts alone.

**The model can look at images and PDFs through `read`.** `read` on a PNG, JPEG, GIF or WebP file returns a
line (path, type, bytes) and attaches the image in a user message after that step's tool results, since
OpenAI-compatible servers take image parts in user messages, not in tool results (up to 8 a step, 10 MB
each). `read` on a PDF returns its text by `pdftotext -layout` (poppler, run in the sandbox on the PDF's
bytes, 30 s at most), with a `--- page N ---` line where each page starts and the same 16 KB, offset and
limit as a text file; a PDF with no text layer comes back as page images (`pdftoppm -r 100`), pages
offset..offset+2 per call; Ctrl-C stops poppler. Without poppler, read says what to install. `fetch` of
an image or a PDF shows it the same way. A message typed while the model works goes in the same user
message as the step's images.

Images are turned off until the next `/model` when the server's model list says the model takes none
(llama.cpp's `capabilities`, OpenRouter's `input_modalities`), or when the first image is refused in
words that mean no vision ("image input is not supported", "only supported by certain models", "not a
multimodal model", mmproj, DeepSeek's "unknown variant `image_url`"), also as the 500 llama.cpp without
`--mmproj` answers (it was retried five times, as a transient error), and when that wording comes again
after the newest image was dropped (the server swapped to a model without vision). A count limit ("At
most N image(s)") drops the oldest images until N are left. Any other image error (400, 413 or 422 that
names an image: a format, a size; or a second image-status failure of a request with images) drops the
newest image and retries once, instead of failing every later request. A 429 or 503 never touches images, whatever model it names.
`AWL_VISION=0` turns images off from the start. Where the model list does not say (most servers; one
without vision answered 200 and dropped the image), read's result adds "if you see no image, the server
dropped it: say so". Old images become text markers when old tool outputs are elided, the first
message's at a context reset, and over 20 MB of images in a request the oldest go, down to 12 MB, so the
next image does not rewrite an early message; one step's images stop at 20 MB ("read it in the next
step"). A user message right after read's images (a steer, the step limit's note, the prompt after an
interrupt or a resume) joins their message: two user messages in a row break some chat templates. A
session saves and resumes them.

**The advisor** ([docs/advisor.md](docs/advisor.md)). With `AWL_ADVISOR=MODEL` (and `AWL_ADVISOR_URL` for
another server) the model gets an `advisor` tool. It asks a stronger model for a second
opinion before it calls non-trivial work done, when the work touches security or widely used code, after two
failed attempts, or before a design choice that is hard to undo. The advisor is a read-only child awl with
its own key (this awl's key never goes to its server), or any headless command (`AWL_ADVISOR_CMD`, prompt on
stdin). Calls are capped per prompt (`AWL_ADVISOR_MAX`, default 3). `/advisor` shows it, switches its model,
or turns it off. With an advisor set, the system prompt gets one line about it: on a security task a local
Qwen then asked in 5 of 5 runs (0 of 1 with the tool description alone). Without an advisor set,
requests are unchanged.

**The agy tool: Antigravity's CLI as a subagent** ([docs/agy.md](docs/agy.md)). When Google's `agy` is
installed and signed in, the model can hand it a task: awl runs the real agy headless
(`agy -p … --output-format json --sandbox`), in plan mode when awl is, and gives the model agy's answer
and its conversation ID for a follow-up. The work runs on your Antigravity sign-in, such as a Gemini
Enterprise seat's credits, which awl's own requests cannot use under Google's terms. awl finds agy through
`AWL_AGY`, `~/.local/bin`, `/usr/local/bin` or `/usr/bin`, never `PATH`, and skips one the model's commands
could write. The call is gated like a command. `/agy` shows which agy, its model, whether it is signed in,
and its quota. A call can name its own agy model (`model`), so the model can send one task to a stronger or
faster agy model without a restart; `/agy model NAME` sets the session's (background agents too), over
`AWL_AGY_MODEL`. A model name a call or `/agy model` gives that could be a flag is refused. An agy run that ends `SUCCESS` with no
answer (headless agy declined a tool call its permissions do not allow) is a failed call, and the model is
told why and how to go on.

**Removed: the Gemini Enterprise backend and awl as `agy`** (added in v0.2.0). `AWL_URL=gemini`,
`GOOGLE_CLOUD_PROJECT` / `GOOGLE_CLOUD_LOCATION` and the `us` / `eu` hosts, `AWL_AUTH=google`, tokens from
Application Default Credentials and gcloud, picking up `GEMINI_API_KEY` / `GOOGLE_API_KEY`, the `google/`
model prefix, agy's effort-suffixed model slugs, the 1M-token default window for Google hosts, running as
`agy` by its name, and the ignored `--sandbox` flag are gone. They billed per token and never reached a seat.
A Google endpoint still works as any OpenAI-compatible server (`AWL_URL` with `AWL_KEY` or `AWL_KEY_CMD`),
and thought signatures still go back with their calls.

**Per-model profiles (`AWL_PROFILE`).** A table in `src/prompts.zig` can give a model, matched by a part of its
id, text added to the end of the system prompt and its own tool descriptions, so a prompt edit that helps one
model need not cost the others. The table is empty: each entry will be its own A/B (#75). `AWL_PROFILE=FILE` adds
a file's text instead, `off` turns it off; `arena/evolve.py profile NAME` writes an adopted edit as such a file.
The `start` record and `/context` name the profile.
**`AWL_ELIDE` and `AWL_RESET_AT`** ([docs/settings.md](docs/settings.md)). `AWL_ELIDE=off` stops trimming old
tool outputs at 60% of the window, so no old message changes and the server's cached prompt prefix holds until
the one context reset; `AWL_RESET_AT=N` moves that reset from 80% to N% (50 to 95; another value is exit 2, like the other numeric settings). The defaults are unchanged
until an A/B on the local model settles them (#73). The session's `start` record names both.

**The system prompt asks for short reasoning.** It now ends "Be concise: keep your reasoning short and act."
A/B on the local model (qwen4-35b-a3b), t3 x2 + t4 x2 + t6 x1: model time 993 -> 653 s, reasoning 861k -> 518k
characters, prompt tokens 6.41M -> 4.53M, 35/36 -> 36/36 passed; t5 x2 6/6.

**`read` without a limit shows about 16 KB.** A larger file stops at the last whole line that fits and ends
with `[lines 1-N of M (B bytes); grep for what you need, or read on with offset=N+1 limit=2000]`; an explicit
`limit` still returns up to 2000 lines (64 KiB). On the local model (arena `needle`, a value in a 58 KB
config), runs that read the whole file sent ~43k tokens on every later turn: median prompt tokens over 10 runs
89.6k -> 25.8-41.6k, with t1-t4 all passing. Lines that do not fit are no longer skipped while later ones
print, so the range a note names is always the range shown.

## v0.3.0 (2026-12-14)

**Release debug files.** Each release also attaches `awl-linux-<arch>.debug`, the same link as the binary with its
symbols and DWARF, so `gdb awl-linux-x86_64.debug core` names the frames of a crash. Both carry one GNU build-id, the
hash of the shipped bytes, and gdb warns when a `.debug` from another build is paired with a core. Release binaries no
longer carry unwind tables nothing read: x86_64 898968 -> 844104 B, aarch64 828224 -> 726688 B.

**The sandbox shuts the kernel keyring, io_uring and vsock** ([docs/safety.md](docs/safety.md)). A seccomp
filter in every sandboxed command and in the sandbox's own processes makes `add_key`, `keyctl`,
`request_key`, `io_uring_*` and `socket(AF_VSOCK)` fail with EPERM, for 32-bit and x32 programs too, and
`/proc/keys` and `/proc/key-users` are unreadable. The keyring is not namespaced: a command could list
your other sessions' keys, plant keys that outlived awl, and make the kernel run the host's root
`request-key` helper; and with `vsock_loopback` loaded an offline command reached host vsock listeners.
Other 32-bit calls work; a 32-bit program whose libc makes sockets through `socketcall` makes none.

**Copy on select, inline** ([docs/using.md](docs/using.md)). Text you highlight in awl's terminal now
goes on the clipboard too, and the status line says “copied N lines”, without taking the mouse: the
wheel still scrolls the terminal's scrollback and its selection works as before. On Wayland a
`wl-paste --primary --watch` child reports each PRIMARY change (its size only); awl reads and copies
(OSC 52, up to 256 KiB) only a selection seen after its terminal reported focus in, with every waiting key and focus report read first; with no report yet, after Ctrl-Z and `fg`, or under tmux, nothing. `AWL_COPY_SELECT=off` turns it off.

**Four permission modes** ([docs/safety.md](docs/safety.md)). Supervised (`ask`), Auto-accept edits (`edits`,
new: edits run, commands ask), Auto (`auto`, the default) and Full access (`full`, new: commands, edits,
`network: true` and `fetch` without asking, so the host network and its localhost are reachable unasked;
bubblewrap still confines files, a write outside the project is still refused and a guarded file still
asks; only `/mode full` or `AWL_MODE=full` enters it). Plan stays a mode of its own. Shift-Tab goes
Supervised → Auto-accept edits → Auto → Plan, and from Full access to Supervised;
`/mode` and `AWL_MODE` take the value or the name (`supervised`, `auto-accept-edits`, `full-access`), and the
status line shows the name. Under `-p` a mode refuses what it would ask about.

**Resume after a crash mid-command** ([docs/log.md](docs/log.md)). `awl -c` on a session whose awl was
killed while a command ran gives each call that has no result one saying it may have run in part, so the
provider accepts the request, and says how many. Resuming a session another awl still writes is refused
with that awl's pid.

**A quieter welcome.** A fresh start in a terminal with room for it (28 rows by 29 columns) draws an
owl, shaded in the ramp ` .:-=+*#%@`: its eyes are two punched holes and its beak an awl point. It
climbs the ramp and a shimmer runs down it for about 1.6 s; a key press ends that at once and goes to
the editor. Under it are the name, version and model and one hint (`/resume 1` and the last prompt
when there is one). The folder, branch, AGENTS.md and skill counts, mode, sandbox and key list are
gone from the welcome; the status line keeps the ones it had. A missing bwrap, `AWL_SANDBOX=off`
("no sandbox: commands run unconfined") and a project AGENTS.md ("AGENTS.md loaded") are still said. `NO_COLOR`
and `--full` draw the owl still; resume, a short terminal and `AWL_WELCOME=off` leave it out. The
emblem's data is 98 bytes (half the symmetric art, two cells to a byte). A resize too small mid-animation
clears it, and focus reports are turned on after it, so one does not end it.

**Images in the prompt** ([docs/using.md](docs/using.md)). Ctrl-V attaches the clipboard's image (a
screenshot; `wl-paste` or `xclip`) and `@shot.png` attaches an image file, each as `[image N]`. They go
as OpenAI-style `image_url` parts, so a vision model sees them; a server without vision refuses, and awl
sends the message again without them and says so. Sessions keep them, so resume sends them again, and
the context estimate counts an image as about 1,500 tokens, not its base64 size.

**An unknown tool's result names the tools** ([docs/embedding.md](docs/embedding.md)): `unknown tool: NAME. The
tools are read, write, edit, bash, fetch and todo.`, so a model that guessed a name can pick a real one.

**Time to first token** ([docs/log.md](docs/log.md)). Each `request` record has `ttft_ms`, the wait until the
first thinking, text or call arrived (connecting, the server's queue, reading the prompt), and `awl log` shows
it with the generating speed after it: `m · 1.1s (first token 650ms, 35 tok/s) · ↑101 ↓10`. A slow reply
now says whether the server was slow to start or slow to generate. The speed is the tokens after the first over
the time to the last (`last_ms`), not to the end of the body; it is over the whole request instead when the window
cannot hold them: above 3000 tok/s (a burst from a buffering proxy, a call sent whole) or when the server counted
reasoning it did not stream (`reasoning_hidden`, shown as `first visible token`). The summary under `awl log SESSION` says
where the runs' time went; after two 429s and a reply: `time: model 341ms (220ms to first tokens) · tools 0ms (0ms
waiting for you) · retry waits 3.0s · other 0ms`. What was not recorded shows as unknown, not 0: first tokens
in a session from before `ttft_ms`, and the rest of the time when a run was killed before its end record. A
`/compact` typed between runs is in no run, so its summary request has its own line (`outside runs: /compact
summaries 3.0s`, `compact_ms` in `--json`) instead of counting as model time a run never spent.

**A skill runs as `/skill:NAME`** ([docs/using.md](docs/using.md)). `/skill:tdd args` sends the skill
named `tdd` in its front matter (the project's, else the home one) as written, without its front
matter (CRLF too), in a `<skill>` block naming its file, the words after it; in the TUI and with `-p`,
where `/review`, `/init` and prompt files now expand too, and in background agents (`--bg -p`,
`/bg`). An unknown skill with `-p` exits 2 before any request. No skill name can clash with a TUI
command. The picker and `/help` list skills from the index read at startup. A skill marked
`disable-model-invocation: true` was never shown to the model and could not be run either.

**A repository's own skills and prompt files load only in a trusted folder.** `.agents/skills` in a
cloned repository went to the model unasked, and `.agents/prompts/review.md` replaced `/review`. Now
the TUI asks once (y, a: always, kept in `~/.config/awl/trusted`, one folder a line (a last line without a newline is kept apart), read whole up to 64 MiB; a path with a line break is asked about each time, never kept), and `-p`
loads them only with `--trust` or that line, saying on stderr how many skills and prompt files it
skipped (those that would load, not every folder). A skill without `name:` takes its folder's name;
a bad name, or two skills of one name, is noted with both files. awl loads 512 skills (it loaded 32
and dropped the rest without a word); past 512, which ones are left depends on directory order, and the
note at start names the first of them by path, as many as fit in 4 KB, and counts the rest. The system
prompt lists 32 and now says how many more there are. Control bytes in a skill's or a project prompt's name or description show as `?` in `/help`
and notes (a description could set the window title or clear the screen through `/help`).

**Subagents** ([docs/using.md](docs/using.md#subagents)). A new `agent` tool lets the model hand a
question to a fresh awl (`awl --sub`, the prompt on stdin) in plan mode with no agent tool of its own:
its commands cannot write the project or the session files, though `/tmp`, the build caches and
`AWL_SANDBOX_WRITE` stay writable, as for any plan-mode command; only its final reply (or its error) comes back, so what it read stays out of the main context.
Esc, or the parent dying, stops it and its command. Its session file names the parent's, so `-c`,
`/resume` and ← skip it (`awl log` marks it `[sub]`); its tokens count as the parent's (status line, `/usage`, `--output-format json`); the
model can send it a follow-up by session (only a subagent of the current conversation, also after `-r` by another path or a rewind, one call at a time);
with `AWL_SANDBOX=off` it runs no commands, and it never gets the network. Agent calls next to each other in one
reply run at once, after the calls before them; each one's `tool` record says who let it (`by`), and
`early` holds how long it ran before its turn ([docs/log.md](docs/log.md)). The tool list sent with every request grows by 543 bytes (542 and a comma).

**Rate limits wait as long as the server asks.** A 429 or 5xx that names its wait (`Retry-After` in
seconds, or `retry-after-ms`) is retried after that wait, not at 1, 2, 4, 8, 16 s: a 45 s window used up
all five retries in 31 s and failed the run; it now takes one retry at 45 s. A wait past 600 s (a daily
quota) fails at once and says how long the server asked for. A wait shorter than the backoff step
(`Retry-After: 0`, `retry-after-ms: 20`) keeps the backoff, so it cannot spend every retry in milliseconds.
A wait named only in the error's text (`Please try again in 1.5s`, in the body or in an error event of the
stream) counts too. An error whose code says the quota or credit is spent (`insufficient_quota`,
`usage_limit_reached`, `credit_balance_exhausted`) fails at once, as a 429 or as an error event.
Every 5xx but 501 and 505 is now retried: a 529 (`overloaded_error`) or a proxy's 520 or 524 failed on the
first request, where only 500, 502, 503 and 504 were.

**Shift-Tab, `/network`, and the `!` hint** ([docs/using.md](docs/using.md)). Shift-Tab cycles the mode
at the prompt or while the model works; in a picker it moves up. `/network on` gives
every command the host network for the session without asking (the sandbox restarts for it), `/network
off` takes it back, `/online` and `/offline` do the same, and the status line shows “network on”;
`AWL_NETWORK=off` refuses it. Each change is a `network` record in the session file. The welcome line and
`/help` showed `!cmd`, which read as a command named cmd; they show `!ls` now.

**Fewer, truer desktop notifications.** A background agent no longer notifies when it is stopped,
ends a run shorter than 15 s, or while an awl TUI has the focus (that TUI shows a note); its
question says what it asks ("awl agent asks: “task” wants to run a command: …"). Only a TUI whose
terminal reported focus in mutes them. The TUI also notifies an approval asked while its terminal is
away, or left 30 s unanswered when the terminal sends no focus reports. `AWL_NOTIFY=off` turns them
all off, `N` sets the length. `notify-send` is looked up in `AWL_TOOL_DIR`, then /usr/local/bin,
/usr/bin and /bin, never on PATH (a sandboxed command can write a project folder on PATH), so the
test suites use a fake one: 98 of the last 100 awl notifications on the development machine came
from test runs.

**Type-ahead shows as you type.** While a turn ran, keys were read only on a 200 ms tick, and while a reply
streamed the draft was not drawn until a pause. A key now wakes the wait at once, and the draft and queue count
stay under the line being written (reply or `full` reasoning), and keys reach the agents view at once too. Echo
p99 (tests/typing_lag.py, 100 keys): streaming 2020 -> 17 ms, reasoning 199 -> 0.5 ms, a running tool
211 -> 12 ms, against 0.4 ms at an idle prompt.

**The sandbox starts however many tmux sockets there are** ([docs/embedding.md](docs/embedding.md#sockets-under-tmp)).
awl hid each socket under `/tmp` and `/run` with a mount of its own and refused to start when they did not
fit (600 in one folder did it), so 685 tmux sockets in `/tmp/tmux-1000` (other sessions') stopped every command. A folder that holds nothing but
sockets is now hidden whole, with one empty folder of the same mode (0700 stays 0700, so `tmux -L NAME` still
starts a server in the sandbox), so its sockets stay unreachable and cost one mount: with 5,000 in one folder
a whole `-p` run takes 17.5 ms, as with none (17.1 ms); with 50,000, 26.5 ms. Sockets that share a folder with
anything else are still hidden one by one, and too many of those is still a refusal.

## v0.2.0 (2026-12-13)

**`fetch`: a web page as text** ([docs/safety.md](docs/safety.md)). A sixth tool, `fetch {url}`, does a GET with
awl's own TLS (up to 5 redirects, 8 MB), turns HTML into plain text, saves it under `/tmp` and shows it the way
`read` shows a file. It needs nothing installed where commands run, and it follows the same network rules as
bash with `network: true`. On Terminal-Bench's sqlite-db-truncate (Inkling 2 Mini, 3 runs each) it passed 3/3
in 324–464 s; without it 2/3 passed, and the passing runs took 377 and 658 s.

**The system prompt says whether the network is on.** Without a sandbox, the prompt now says "network on"
(or that `AWL_NETWORK=off` refuses network commands); the bash `network` flag is described as "the command
uses the internet". A model that thought it had no internet stops guessing.

**Fewer full prompt re-reads.** Old tool output is elided only when that frees at least 10% of the window,
or at any size once the prompt is at 80%. Each elision makes the server re-read the whole prompt. A replay of
the 11 Terminal-Bench trials that elided gave 12 elisions instead of 21 and no context resets.

**A rebase a command leaves can't run programs on your `--continue`** ([docs/safety.md](docs/safety.md), issue #22).
When awl ends, a `.git/rebase-merge` or `.git/sequencer` that a command left or extended is moved to
`<name>.awl-refused` if it would run a program or apply merge options on your own `git rebase --continue` or
`git cherry-pick --continue`. A rebase you started before awl stays.

**Copy on select in full-screen mode** ([docs/using.md](docs/using.md)). In `awl --full` a drag over the
conversation highlights the text and copies it on release, the way `/copy` does (OSC 52), with the same
"copied N lines" note. A click copies nothing; Shift-drag is still the terminal's selection.

**Your home folder is hidden from the model** ([docs/safety.md](docs/safety.md#your-home-folder), issue #7).
Commands and `read` see an empty home with the project, toolchains and caches put back, instead of
everything but a list of secret folders. Other projects and files in the home can no longer be read
unless you allow them: `AWL_SANDBOX_HOME=path:path`, which the error names. Git commits keep your name and
email but are not signed, and `~/.npmrc`, `~/.netrc` and the rest of `~/.gitconfig` are out of reach.
A `~/.cache` that is a link no longer stops the sandbox from starting.

**A question shows the whole command** ([docs/safety.md](docs/safety.md)). `allow? y/n` stood under a
command cut at 160 characters, with no mark on a wide terminal, so its end could be allowed unseen; a
background agent's question was cut the same way. Now the whole command or path stands above the question,
with control characters, direction overrides and long runs of spaces spelled out, and in the agents view `y`
opens a command that does not fit instead of allowing it. Control characters in a command's first word reached
the terminal through the `p = always …` offer; such a prefix is no longer offered. A guarded edit's
question names the file in the agents view (it said "thinking"), and a diff cut at 12 lines says so before the question.

**Background agents and old tool output** (issues #10 and #11, [docs/safety.md](docs/safety.md))
- A second `y` pressed for a background agent's question no longer answers its next one unseen.
- `awl --bg` with neither `HOME` nor `XDG_STATE_HOME` set is refused (exit 2): it read its approvals from
  `.answer` in the project, where the model's own command could write a yes.
- The note after a context reset is a user message. It copied any tool output that began like a checklist
  into itself; now only the todo tool's. A newline in a file name shows there as a space.

**The Local AI key stays on this machine.** With `AWL_KEY` unset, awl sent Omarchy's gateway key to
whatever server `AWL_URL` named. Now it goes only to `localhost` and `127.*`; any other
address, this machine's own network address included, needs `AWL_KEY`, and a 401 without one says so.

**Pasted text is text** ([docs/paste.md](docs/paste.md), issue #3). Several lines that start with `!`
are a message, not a shell command. Before, bytes of a paste were
read as keys: a pasted Ctrl-D quit awl, Ctrl-C/Ctrl-U/backspace ate the text, Ctrl-G opened the
editor; at an `allow? y/n` question a pasted `y`, `a` or newline allowed the command; in the agents
view pasted letters were its keys; a paste without markers (tmux `paste-buffer` without `-p`) was
sent line by line and its `/command` lines ran. Now nothing in a paste is a key, the end marker may
arrive cut anywhere, and a paste still arriving when a turn ends stays one text.
`scripts/paste-diagnose.py` reads an `AWL_DEBUG_KEYS` log. In `--full` a middle click says to hold Shift.
Ctrl-V, which no terminal pastes on, names the keys that do instead of doing nothing; a paste at an
`allow? y/n` question says it is kept for the prompt (it looked lost); bracketed paste is on again at the
next prompt after Ctrl-Z and `fg`.

**`awl log`, and sessions that record what happened** ([docs/log.md](docs/log.md))
- A session file now holds records between its messages: when each prompt, model request and tool
  call happened (UTC, ms), how long each took, how each call ended (`ok`, `failed` with the exit
  code, `timeout`, `refused`, `declined`, …) and who decided, every approval question and its
  answer, mode changes, context resets, the tokens each request used and the model it asked, and
  per process the awl version and commit, the endpoint (never the key), mode, sandbox, and the
  project's git branch and commit.
- `awl log` lists the sessions of every project; `awl log yesterday`, `--since DAY`, `--here`,
  `-g TEXT` narrow it. `awl log SESSION` prints one as a timeline with a summary; `--full` unfolds
  it; `--json` gives one object per event.
- Messages are unchanged and records are never sent to the model. Records are lines with an
  `"awl"` key, which docs/embedding.md has always said to skip: an embedder that does needs no
  change, and an older awl resumes a newer file. Sessions from before still list, show and resume.
  **A program that reads every line after the first as a message must now skip those lines.**
- A `/new` after `/model` names the model in use in the new file's first line (it named the one awl
  started with).

**Breaks the embedding contract** (docs/embedding.md): under `awl -p`, `AWL_MODE=ask` now refuses
commands and file changes (it behaved like `auto`), and `AWL_MODE=plan` runs bash with the project
read-only. Unattended runs that relied on either need `AWL_MODE=auto`.

**No `grep` or `find` tool**: the model searches with grep, rg or find through bash.
A model called the grep tool without its `pattern` and then wrote one tool call without end (arena,
Qwen4-35B-A3B). A call to either name now gets `unknown tool: grep. Search with bash instead: …`;
old sessions that hold such calls resume unchanged.

**Gemini Enterprise, and awl as `agy`** ([docs/gemini.md](docs/gemini.md))
- `AWL_URL=gemini`: Gemini Enterprise Agent Platform in `GOOGLE_CLOUD_PROJECT` (OAuth from Application
  Default Credentials, refreshed before it expires and on a 401), or the Gemini API with `GEMINI_API_KEY`.
  Installed as `agy`, awl uses it by default.
- agy's headless flags: `--print`/`--prompt`, `--continue`, `--conversation`, `--model` (agy's
  slugs with the effort last), `--effort`, `--output-format json`, `--dangerously-skip-permissions`.
- Gemini's thought signatures go back with their tool calls (without them Gemini refuses the next
  request); calls without an `index` are told apart by name.
- `AWL_KEY_CMD`: a command that prints the key, run again when it expires or the server says 401.
  `AWL_AUTH=google` for Agent Platform behind another host name.
- `AWL_URL`'s path: one ending in `/openai` or `/openapi` is used as it is (before, every path got `/v1`).
- `GEMINI.md` is loaded where a folder has no `AGENTS.md`, and guarded like it. The model's
  commands no longer see `~/.config/gcloud` or `~/.gemini`.

**The TUI**
- `/help` is a table: each key and command on its own row with what it does, laid out for the
  terminal's width (commands in two columns from 100 columns; nothing breaks mid-word at 80). Keys
  and commands are in the text color, descriptions muted, headings in the accent color.
- The Tab picker after `/` shows what each command does and filters on names only. A picker with
  more rows than it shows says how many are below.
- A mistyped command names the one meant (`/hlep`: "did you mean /help?").
- The welcome hint line says what each key does, and that `/` then Tab lists the commands.

**Sandbox**
- What git on your side of the sandbox reads (issue #22): every file in the project's `.git` that names a
  config, hooks or another git folder is read-only to commands, other linked
  worktrees' included; a `.git/commondir` a command creates, a repository laid out in the project folder itself, and a guarded symbolic link
  that was replaced, are undone after the call. `/diff` runs git inside a sandbox (so it needs one to start).
  Still open, and now in the README: the config of a repository or submodule inside the project.
- In a project that is a linked worktree, commands can commit: they may write the main repository's
  `.git`, under the same rule. `AGENTS.md` or `.git/hooks` as a symbolic link no longer stops the
  sandbox from starting, and write/edit ask before changing what such a link names.
- Found by an audit, each with a probe in `tests/sandbox.sh`: a command could move `.git` aside and put
  a repository with its own config and hooks in its place, write `.git/commondir`, or rewrite a
  worktree's `.git` file, and git then ran its fsmonitor and hooks outside the sandbox: `.git` is now a
  mount point (it cannot be moved), `.git/commondir` is guarded and a `.git` file is read-only. A
  command with no network could resolve names (and so send data out) through systemd-resolved's socket
  under `/run`, and reach tailscaled, cups and the other services there: every socket under `/run` the
  user could connect to is hidden (`AWL_SANDBOX_SOCKETS` keeps named ones; a host database reached
  through `/run/...` needs that now, and name-service daemons there, such as nscd and systemd's
  userdb, are no longer asked: glibc falls back to the files). `write` made the folders for a new file before it checked the
  path it had opened, so a background job swapping a folder for a link got empty folders made
  outside the project. `/diff` ran git in a way that runs the config of a repository a command made inside the
  project and added as a submodule; it now passes `--ignore-submodules=all`.
  A review of that audit: a project whose `.git` is a symbolic link starts its sandbox again (the link is
  not pinned); a project or home path longer than 1024 bytes no longer loses its read-only and hidden
  paths without a word; under `/run` a link to a socket kept elsewhere hides that socket, and a folder
  the user can enter but not list is hidden whole.
- write/edit refuse `~/.ssh` and the other secret folders, and awl's session files, also when the
  project is the home folder or `AWL_SANDBOX_WRITE` contains them.
- `$HOME` is resolved once: a home that is a symlink or ends in `/` hides its secrets from read,
  and the sandbox starts there.
- A command that creates a missing `AGENTS.md`, `.agents` or `.git/hooks` has it moved to
  `<name>.awl-refused` after the tool call.
- Plan mode: commands run with the project mounted read-only.
- A command with `network: true` and a plan-mode command no longer need bubblewrap 0.8: they work
  on Ubuntu 22.04 (bubblewrap 0.6).
- A socket in a `/tmp` folder with more than 4000 entries was left reachable (the scan stopped
  early). Every entry is read now.
- awl's own temp files: the `AWL_SUMMARY` temp file is no longer written through a planted link;
  the Ctrl-G prompt and `/diff` output moved out of `/tmp`; `write` to a FIFO no longer hangs.
- Debug builds no longer panic when a guarded path was missing at the start (`@memcpy` onto
  itself in `sys.z`; release builds were not affected in practice, but it was undefined behavior).

**Ctrl-C**
- Ctrl-C no longer ends the session's background jobs: the sandbox's holder process sat in
  the terminal's foreground group, so every Ctrl-C took the sandbox, and everything running in
  it, down with it.
- Ctrl-C pressed as a command starts is no longer lost. About 3 times in 100 awl killed the
  command's process group before it existed, then waited for the command to end, frozen.
- The sandbox's start can no longer hang awl: a bubblewrap that dies during setup ends the wait,
  and so does 20 s. awl started with 97 or more descriptors open no longer breaks bubblewrap.

**Tests**
- No check can pass by skipping: missing bubblewrap fails the sandbox suite, and any skip fails
  under `CI=true`. `tests/nosandbox.sh` covers `AWL_SANDBOX=off` and a sandbox that cannot start.
- CI runs Ubuntu 22.04, Fedora, Debian, root, stock Ubuntu 24.04 and unprivileged containers, and
  every suite against the release binary. `tests/claims.txt` ties each sandbox promise to its check.
- `tests/verify.sh` runs the suites a change calls for (`--all`: every one) and lists what was skipped;
  docs/development.md at v0.7.0 says what each suite covers and needs.
- The embedding contract's exit 2 cases are checked (`-h`, an unknown flag, an empty `-p`, `-c`
  with `-r`, a numeric setting that is not a number), and that none of them sends a request.
- The Ctrl-C and background-job checks look for their own process, seen running first. They
  matched any `sleep 100` on the machine, and passed when the command never started.
- lint finds settings read through `num()` too: `AWL_TIMEOUT` and `AWL_CTX` were not in the settings table.
  It checks `awl -h` against the usage text alone (all of `main.zig` also holds the line that reads
  a setting, so that half always passed there), and a row for a setting nothing reads fails.

**Docs**
- README is a short introduction (135 lines, from 367): install, first run, what you do every
  day, what is sandboxed and what is not, what is saved. The reference moved to
  [docs/using.md](docs/using.md), [docs/safety.md](docs/safety.md) and
  [docs/settings.md](docs/settings.md); lint checks the settings table and the safety text there.
- The benchmark tables left the README. How to run the benchmarks is in
  [docs/benchmarks.md](docs/benchmarks.md), and every result stays in `arena/LOG.md`.

## v0.1.0 (2026-11-02)

The first release: everything from the v1 build order (PLAN.md) plus the October arena work.

**The agent**
- One static binary (no libc) for x86_64 and aarch64 Linux; `--version` names the build.
- Seven tools: read, write, edit (one change or an `edits` list, all or nothing), bash (timeouts,
  background jobs; a command still running at its timeout becomes a job instead of being killed),
  grep (ripgrep), find (fd), todo.
- Any OpenAI-compatible server, `http://` or `https://` (TLS and DNS in the binary), with a key.
- Context handling: old tool output elided from 60% of the window; at 80% a fresh context with a
  session view the model can search (`fresh`, the default after the arena A/B) or a model-written
  summary (`AWL_CTX_MODE=compact`).
- Reasoning sent back with its turn; `AWL_KEEP_REASONING=N` keeps a window; `AWL_THINK_MAX`,
  `AWL_THINK_BUDGET`, `AWL_THINKING=off` for engines that think too long.
- Retries with backoff on transient model errors; `max_tokens` sized to the window.

**Safety**
- The model's commands run in one bubblewrap sandbox per session: read-only filesystem except the
  project, `/tmp`, build caches and `AWL_SANDBOX_WRITE`; secrets, `/run/user`, sockets under
  `/tmp`, other processes and most environment variables hidden; no nested user namespaces.
- No network unless a person says yes to one command (`network: true`); `AWL_NETWORK=off` refuses
  without asking; `AWL_SANDBOX_SOCKETS` names sockets commands may keep.
- `.git/config`, `.git/hooks`, `AGENTS.md`, `.agents/` are read-only to commands and guarded for
  edits. `/undo` and `/rewind` put files back.

**The TUI**
- Inline (scrollback kept) or full-screen; streaming markdown-lite with aligned tables, code
  blocks, clickable links; diffs for edits; a live reasoning view and timer; a pinned checklist.
- Queue messages while the model works; `@file`, `!cmd`, prompt commands, `/diff`, `/copy`,
  `/resume`, Ctrl-R history, Ctrl-G editor, pickers, Omarchy theme colors, `NO_COLOR`.
- The agents & sessions view (←): background agents (`awl --bg`, `/bg`), steering, approvals,
  fork, rename, search.

**For programs that run awl** (docs/embedding.md)
- `awl -p` never asks; stable exit statuses; the session file format; stable openings for every
  tool-result refusal.
- `AWL_SUMMARY=FILE`: one JSON object per run (status, exit, steps, tool calls, each command's
  outcome, files written).

**Audit before this release** (each with a test or sandbox probe)
- Closed: write/edit/read through a project symlink plus `..` reached the home directory; `/tmp`
  log files followed links a command could plant; `read` of a FIFO hung; a `/tmp` full of sockets
  silently thinned the sandbox; commands run as uid 0 kept capabilities; model and tool text could
  drive the terminal (OSC 52); a prompt command's file body ran as a `!` shell command.
- Added: `AWL_TIMEOUT` (no data from the model for 600 s ends the request), a 15 s interruptible
  connect, `AWL_CTX`, the context window from the named model, bearer tokens of any length,
  `-h` on stdout, bad numeric settings refused at start (exit 2).

**Dev loop**
- `zig build lint | test | check | e2e | sandbox | release`; reproducible release builds checked
  on two runners; the arena (`arena/`) and Terminal-Bench through Harbor.
