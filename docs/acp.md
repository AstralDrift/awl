# awl in an editor: the Agent Client Protocol

`awl acp` lets an editor that speaks the [Agent Client Protocol](https://agentclientprotocol.com)
(ACP, version 1) use awl as its agent: you type in the editor's agent panel, and awl's answers,
commands, diffs and questions show there. The editor starts `awl acp` and talks to it over stdin and
stdout; there is nothing to run by hand.

Set awl up in a terminal first (`awl setup`), so that `awl` alone works there.

## Zed

In `settings.json`:

    {
      "agent_servers": {
        "awl": {
          "type": "custom",
          "command": "/home/me/.local/bin/awl",
          "args": ["acp"],
          "env": {}
        }
      }
    }

Then start a new thread with awl in the agent panel. `dev: open acp logs` in the command palette shows
the messages.

On Linux, Zed's key for "Yes" (Alt-Shift-A) toggles a comment while the cursor is in the message box, so
it does not answer. Click the answer, or bind `agent::AllowOnce` to another key.

## JetBrains IDEs

In `~/.jetbrains/acp.json` (AI Chat's menu opens it with "Add Custom Agent"):

    {
      "agent_servers": {
        "awl": {
          "command": "/home/me/.local/bin/awl",
          "args": ["acp"]
        }
      }
    }

## Settings

- An editor started from the desktop may not have your shell's environment. Put `AWL_` settings
  ([settings.md](settings.md)) in the entry's `env`, or in awl's own config.
- Options after `acp` are awl's own and hold for every session:
  `"args": ["acp", "--model", "NAME", "--trust"]`.
- What awl would print to a terminal as a note or warning goes to stderr, which the editor may log.

## What works

- **Sessions.** Each one is an awl process of its own in the folder the editor names, up to 64 at once.
  They are saved like any other: `awl -r` finds them, and the editor can load or resume a session begun
  in a terminal. One session is open in one place at a time.
- **Modes.** Supervised, Auto-accept edits, Auto, Full access and Plan are the editor's session modes.
  A session starts in `AWL_MODE`, and without it in Auto. A mode picked while the model works counts from its next step.
  A session that is loaded or resumed starts there again: awl does not keep the mode you picked.
- **In your home folder a session starts in Supervised**, unless you chose a mode, and its first answer says why
  ([safety.md](safety.md) has which folders count). To start in another mode there, set `AWL_MODE` in the entry's `env`, or pick
  one in the editor: awl then says what that allows. In an editor that cannot ask you, no command and no file change runs there until you do one of these.
  **An editor that is set to approve by itself answers awl's questions without you**, and awl cannot tell: check its tool permissions.
- **Questions.** What awl asks in a terminal, it asks in the editor: a command, a file change with its
  diff, a plan, a question of the model's. Cancel ends the turn. To answer a question in your own
  words, pick "Stop: I will answer in a message" and write it as the next prompt. A question has the whole
  command or the file's real path, with what cannot be seen written out, as in a terminal; the diff is drawn by
  the editor, invisible characters included. A diff over 1 MiB is left out, and the question says so.
- **Prompts** may hold text, files, links and images. A saved prompt or skill runs as `/name`.
- **The editor's MCP servers**, if they run over stdio, are started with those in `mcp.json`, by the same
  rules ([settings.md](settings.md#mcp-servers)): their calls ask, and one whose program the
  model's commands can write does not start. The files its `args` name are not checked, so keep those out of
  the project too. Of two servers with one name the first counts, `mcp.json`'s before the editor's. The editor
  chooses which servers it sends, and awl trusts it in that: check whether it takes any from a project's own
  settings. Commands cannot change Zed's (`.zed/settings.json`), but a repository can bring them. Why a server
  did not start goes to stderr.
- **The checklist, the context in use and thinking** go to the editor as its plan, usage and thoughts.

The sandbox is the same as in a terminal ([safety.md](safety.md)), and so is trust: the editor cannot
answer for a folder's AGENTS.md and skills. awl says so in a session's first answer when it left some
out. Run `awl` there once and answer `a`, or add `--trust` to `args`. With `AWL_SANDBOX=off` the first answer says
that there is no sandbox.

## What does not

- awl reads and writes files itself, not through the editor: text you have not saved is not seen.
  Commands run in awl's sandbox, not in the editor's terminal.
- Background agents, the commands of the terminal interface (`/undo`, `/model`, ...), a list of sessions
  or of slash commands, audio, and MCP servers over HTTP or SSE.
