# The advisor: a small model asks a stronger one

Run awl on a small or local model and give it a stronger model to ask. When the model judges that
a task needs a second opinion, it calls the `advisor` tool with a question and the files that
matter. The stronger model answers, and the small model carries on with the answer.

    export AWL_ADVISOR=gemini-3.5-pro                                        # the advisor's model
    export AWL_ADVISOR_URL=https://generativelanguage.googleapis.com/v1beta/openai   # its server
    export AWL_ADVISOR_KEY_CMD='pass show gemini-api-key'                    # its key
    awl                                            # the local model does the work

## When the model asks

The tool's description tells the model when to ask:

- before it calls a non-trivial change done;
- when the work touches security (auth, crypto, permissions, sandboxing, secrets, parsing
  untrusted input) or code that many callers depend on;
- when two attempts at the same problem have failed;
- before a design choice that is hard to undo.

With an advisor set, the system prompt also gets one line saying a stronger model is on call for
security-sensitive or widely used code. The tool description alone was not enough: in one
unprompted run a local Qwen did not ask. With the line it asked in 5 of 5 runs of the same task.
With no advisor set there is no `advisor` tool and no such line, and the request is byte for byte
what it was before.

## What the advisor sees

None of the conversation. It gets a short brief ("you are advising another coding agent…"), the
question the model wrote, and each file the model named in `files` (up to 8), as `read` would
show it. The same path rules and credential redaction apply.

By default the advisor is a child awl, as the `agent` tool uses: read-only (plan mode), no network
for its commands, a session of its own. It can read more of the project if it needs to. A
follow-up question can continue that session (`session` in the call), as an agent call can.

## Settings

| Variable | Meaning |
|---|---|
| `AWL_ADVISOR` | the advisor's model; setting it offers the tool |
| `AWL_ADVISOR_URL` | the advisor's server, in `AWL_URL`'s form. Default: awl's own server |
| `AWL_ADVISOR_KEY`, `AWL_ADVISOR_KEY_CMD` | the advisor's key, or a command that prints one |
| `AWL_ADVISOR_CMD` | any headless command instead of a child awl: the prompt arrives on its stdin, and its stdout is the answer (its stderr is shown only when the command fails) |
| `AWL_ADVISOR_MAX` | calls per prompt, default 3; after that the tool says no and the model decides alone |

When `AWL_ADVISOR_URL` names another server, awl's own `AWL_KEY`, `AWL_KEY_CMD` and
`AWL_CTX` are not passed to the advisor: a key goes only to the server it was given for.
`--effort` and `/effort` apply to awl's model, not the advisor's.

## A headless command

    export AWL_ADVISOR_CMD='gemini -p'               # or: agy -p --model gemini-3.8-pro-high, claude -p
    export AWL_ADVISOR_CMD='claude -p --model opus'

The command is yours, so it runs as you would run it: through `/bin/sh -c`, outside the sandbox,
with your environment minus awl's `AWL_*` settings. The model's text reaches it only on stdin and
never becomes part of the command line. Only stdout is the answer. Its stderr (a CLI's notices,
such as a login that expires soon) is shown only when the command fails. It is stopped after 30
minutes, on Esc, and when awl exits.

## In the TUI

`/advisor` shows the advisor and the calls left for this prompt. `/advisor MODEL` changes the
model for the session, and `/advisor off` and `/advisor on` refuse or allow calls. The tool is
in the request only if awl started with an advisor set, so turning it on needs a restart.

## Cost

A child-awl advisor's tokens count as this run's: on the status line, in `/usage` and in
`--output-format json`. A command's tokens are not counted, because awl cannot see them.
