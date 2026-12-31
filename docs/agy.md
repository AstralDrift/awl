# agy: Antigravity as a subagent

The agy tool hands a task to Google's own Antigravity CLI, `agy`, and brings back its answer.
agy runs on your Antigravity sign-in, so the work draws on what that account includes, such as a
Gemini Enterprise seat's weekly credits, instead of being billed by awl's model server.
awl's own model still plans and decides; agy is one more tool it can call, like the agent tool.

awl never reads agy's credentials and never calls Google in agy's name: it runs the real `agy`
binary, unmodified, over the Agent Client Protocol (`agy acp`) or its headless mode. [Antigravity's
terms](https://antigravity.google/terms) allow calling agy as a tool or subagent from another harness
this way. They do not allow other software to use agy's sign-in or entitlement directly, so awl's own
requests cannot run on the seat.

## Set up

1. Install Antigravity CLI and sign in once, in a terminal: run `agy`, and for a Gemini Enterprise
   seat choose Use Business Account. Headless runs reuse that login.
2. Start awl. If it finds agy, the model gets the agy tool. `/agy` shows which agy awl found,
   the model its calls run on, whether it is signed in (`agy login --status`) and its quota (`agy usage`).
   With a Google Cloud account set up, `/quota` shows the project's tokens, limits and throttling beside
   it, and a quota error from agy tells the model how close the project is ([quota.md](quota.md)).

Then ask for it, for example: `› have agy write the migration for the new column, then review it`.
The model calls agy when you ask for agy, Antigravity or Gemini, or for work on your seat.

## Which agy

| Setting | Effect |
|---|---|
| `AWL_AGY` | an absolute path to agy, or `off` for no agy tool. Unset: the first of `~/.local/bin/agy` (where agy's installer puts it), `/usr/local/bin/agy`, `/usr/bin/agy` |
| `AWL_AGY_MODEL` | passed to agy as `--model` (`agy models` lists them). Unset: agy's own default. `/agy model NAME` replaces it until awl exits (background agents too) |
| `AWL_AGY_MODELS` | more models a call may name, separated by commas or spaces: `gemini-4-flash,gemini-4-carbon-high` |

awl never looks for agy on `PATH`: the model's commands can write folders that are often on it
(a project's `.venv/bin`). agy runs as you, outside awl's sandbox, so awl skips an agy that the
model's commands could write or replace (inside the project, under `/tmp`, or in an
`AWL_SANDBOX_WRITE` folder; not checked with `AWL_SANDBOX=off`), and it skips itself (an awl that was once installed as `agy`).
`/agy` says why one was skipped. A subagent (`awl --sub`) gets no agy tool.

## A call

awl runs, in the folder it started in:

    agy acp --sandbox

and talks to it over the [Agent Client Protocol](https://agentclientprotocol.com): the conversation, the model, the
mode, then the prompt. That way agy can ask before it does something ([What agy asks for](#what-agy-asks-for)). An
agy that has no `acp` runs headless instead, and awl says so once:

    agy -p PROMPT --output-format json --sandbox --mode accept-edits [--conversation ID] [--model M]

- **Modes.** In awl's plan mode agy gets its mode `plan` and only reads. In Supervised it gets `default`, and asks
  before each edit and command. In every other mode it may edit files in the project (`accept-edits`). agy's
  `auto` mode is never asked for: it is not offered to business and enterprise accounts. `--sandbox` turns on agy's own terminal sandbox where the machine has one.
- **Model.** A call can name its own agy model (`model`), so the model can hand a review to a stronger
  one and a quick search to a faster one mid-session when you say, for example, "have agy use
  gemini-4-carbon-high for this". Once you set a model (`/agy model`, `AWL_AGY_MODEL`) or a list
  (`AWL_AGY_MODELS`), awl holds calls to it: one naming any other model is refused, in every mode, before
  agy starts. `/agy model NAME` replaces `AWL_AGY_MODEL` in that rule too; the list stays. To let calls
  choose between models, put them in `AWL_AGY_MODELS`. With none of these set, a call may name any model,
  and the model is only told to use a name you gave. Without one the
  call runs on the session's model: `/agy model NAME`, else `AWL_AGY_MODEL`, else agy's default. A name
  must be letters, digits and `- _ . : /`, starting with a letter or digit, so it cannot pass agy a
  flag. The approval and the result name the model when there is one (`[agy on M: …]`).
  `/agy model` shows the session's model and `agy models`; `/agy model none` uses agy's own default, and holds calls to it;
  `/agy model default` goes back to `AWL_AGY_MODEL` (so `none` and `default` are not model names there; a
  call's `model` can still be either). Background agents (`/bg`) get the session's model.
- **Approval.** The call is gated like a command: Supervised and Auto-accept edits ask first, Auto and
  Full access run it. With no terminal (`awl -p`), Supervised and Auto-accept edits refuse it.
- **The result** is agy's answer, then `[agy: N turns, X tokens in, Y out; conversation …: ID]`.
  The model passes that ID as `conversation` to follow up in the same agy conversation.
- **Limits.** The prompt goes as one argument, so over 100 KB is refused (the model can write details
  to a file and name it). A call runs up to 30 minutes; Esc or Ctrl-C stops agy with SIGINT.
- **Errors.** Not signed in: the model is told you need to run `agy` and sign in. A quota error
  (exit 3): it is told to check `agy usage`. Anything else: agy's status, error and what it printed.
  A call in which agy did not get something it needed is a failed one, whatever else agy says: the model is
  told what that was, and not to change agy's settings.

## What agy asks for

agy decides by its own settings (`permissions` in `~/.gemini/antigravity-cli/settings.json`) and its mode what it
does without asking: awl never hears of that, and does not change those settings. What agy would ask you about in
its own window, it asks in awl:

    ? Let agy do this?
      agy asks: it runs as you, outside awl's sandbox (this once).
      write_file: /home/me/agy-hello.txt
      + Hello from agy

| awl's mode | What agy asks for |
|---|---|
| Supervised, Auto-accept edits, Auto | asks you, each time; a background agent's question waits in the agents view |
| Full access | runs, and is listed in the call's result |
| Plan | is refused |
| any but Full access, with no terminal (`awl -p`) | is refused |

- Auto asks too, since agy runs as you outside awl's sandbox. A yes is for that one step: awl never picks an answer
  that agy would keep. To let agy do something every time, add a rule to its settings yourself.
- After a no, agy ends its turn. The model is told what you refused, and can go on in agy's conversation.
- The time you take to answer does not count towards agy's 30 minutes.
- A headless agy (one with no `acp`) cannot ask. It declines the step, and the model is told which kind it was.

## What to know

- agy's file changes are its own: `/undo` and `/rewind` do not put them back, and awl's guarded
  files (`.git`, `AGENTS.md`, `.agents/`) are not guarded from agy. Use git.
- agy's commands run in agy's sandbox (if any), not awl's, with your network and your home folder.
- The model's own commands still cannot read `~/.gemini`, where agy keeps its login.
- A folder with no `AGENTS.md` gives awl its `GEMINI.md` (Gemini CLI's and agy's name) instead, in a
  trusted folder only. agy reads the folder's own `GEMINI.md` and `AGENTS.md` itself, whatever awl
  decided, and its answer comes back to awl's model; so does a CLI in `AWL_ADVISOR_CMD` that reads them.

## Gemini through an API

awl can also talk to Gemini directly as an OpenAI-compatible server, billed per token by Google:
set `AWL_URL` to `https://generativelanguage.googleapis.com/v1beta/openai` with `AWL_KEY` (a Gemini
API key), or to your Google Cloud project's endpoint with `AWL_KEY_CMD='gcloud auth print-access-token'`
(`AWL_URL=gcp` builds that endpoint from the accounts file, [quota.md](quota.md)).
Gemini's thought signatures go back with their tool calls on any `*.googleapis.com` host. That route
does not use a seat; the agy tool does.
