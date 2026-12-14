# Gemini Enterprise, and awl in place of `agy`

awl talks to Gemini through Google's OpenAI-compatible endpoints:

- **Gemini Enterprise Agent Platform** (formerly Vertex AI) in your Google Cloud project:
  `https://aiplatform.googleapis.com/v1/projects/PROJECT/locations/LOCATION/endpoints/openapi`.
  Google Cloud OAuth only (no API keys), billed to the project.
- **The Gemini API** with an API key: `https://generativelanguage.googleapis.com/v1beta/openai`.

`AWL_URL=gemini` picks one from your environment, and an awl installed under the name `agy` uses
`AWL_URL=gemini` by default. Scripts and habits built on Antigravity CLI's headless mode
(`agy -p … --model … --output-format json`) then run awl instead.

## Quick start

    gcloud auth application-default login         # once: Application Default Credentials
    export GOOGLE_CLOUD_PROJECT=my-project         # or: gcloud config set project my-project
    export AWL_MODEL=google/gemini-3.5-flash       # Agent Platform lists no models: pick one
    AWL_URL=gemini awl                             # TUI
    AWL_URL=gemini awl -p "fix the failing test"   # one run

As `agy`, ahead of the real one on your `PATH`:

    ln -s "$(command -v awl)" ~/.local/bin/agy
    agy -p "fix the failing test" --model gemini-3.5-flash-high --output-format json | jq -r .response

## How the endpoint and the token are found

`AWL_URL=gemini` (or running as `agy` without `AWL_URL`):

1. `GOOGLE_CLOUD_PROJECT` (or `CLOUDSDK_CORE_PROJECT`) set: Agent Platform in that project, at
   `GOOGLE_CLOUD_LOCATION` (default `global`; a region such as `us-central1` uses that region's host,
   and the multi-regions `us` and `eu` theirs: `aiplatform.us.rep.googleapis.com`).
2. No project set but `GEMINI_API_KEY` (or `GOOGLE_API_KEY`): the Gemini API with that key.
3. Otherwise the project comes from the ADC file's `quota_project_id`, then from
   `gcloud config get-value project`. With none, awl stops and says what to set (exit 2).

The endpoint awl found is passed to background agents as `AWL_URL`, so they do not look again.

For Agent Platform (`*aiplatform.googleapis.com`, or any host with `AWL_AUTH=google`) the token comes from:

1. `AWL_KEY`: used as it is (it is never refreshed).
2. `AWL_KEY_CMD`: a shell command that prints a token (works for any server, not only Google's).
3. Application Default Credentials. A user's ADC file (`gcloud auth application-default login`;
   `GOOGLE_APPLICATION_CREDENTIALS` or `~/.config/gcloud/application_default_credentials.json`) is
   refreshed by awl itself over TLS, with no gcloud at run time. Any other kind (a service account
   key, workload identity) goes through `gcloud auth application-default print-access-token`.
4. No ADC file: `gcloud auth print-access-token`. That covers a gcloud login, and a Workbench or
   Compute Engine machine's service account through the metadata server.

Tokens last an hour. awl fetches a new one before each request when less than 5 minutes are left
(a command's token is taken to last 30 minutes), and once more when the server answers 401.

## Models and effort

Agent Platform names Google's models `google/…`. A bare name gets that prefix, so `gemini-3.5-flash`
and `google/gemini-3.5-flash` are the same. The model list your project can use is in the Google
Cloud console (Model Garden). awl does not pick a default: set `--model` or `AWL_MODEL`.

agy's model slugs put the effort last (`gemini-3.8-flash-high`). awl takes that suffix as
`reasoning_effort` (Gemini takes `minimal`, `low`, `medium`, `high`; `xhigh` and `max` become `high`),
unless `--effort` or `AWL_REASONING` says otherwise. agy's own catalog has models such as Gemini 4's
code names that may not exist on Agent Platform under the same name: if Google answers 404, look
the model up in Model Garden.

The window is taken as 1,048,576 tokens (the servers do not report it); `AWL_CTX` sets another.

## agy's flags

| agy | awl |
|---|---|
| `-p`, `--print`, `--prompt PROMPT` | same |
| `-c`, `--continue` | same: the newest session started in this folder |
| `--conversation ID` | resumes a session file: the `conversation_id` that `--output-format json` prints is its path (also `-r`) |
| `--model SLUG` | same (see above) |
| `--effort LEVEL` | same |
| `--output-format text` / `json` | same; `json` prints one line: `conversation_id`, `status` (`SUCCESS`, `ERROR`, `CANCELLED`), `response` (the last reply), `error`, `duration_seconds`, `num_turns`, `usage` (`input_tokens`, `output_tokens`, `total_tokens`) |
| `--dangerously-skip-permissions` | `AWL_MODE=auto` (awl's default). The network still needs a yes: awl's sandbox decides that, not a flag |
| `--sandbox` | accepted; awl always runs the model's commands in its sandbox |

Not there: `--output-format stream-json`, `--input-format`, `--json-schema`, `--print-timeout`,
`--agent`, `--add-dir` (use `AWL_SANDBOX_WRITE`), `-i`, remote control, and the subcommands
(`agy models`, `agy usage`, `agy mcp`, …). An unknown flag is exit 2 with the usage text.

Exit status is awl's (docs/embedding.md): 0 done, 1 failed, 2 bad setting, 130 interrupted.

## What else changes when the server is Gemini

- **Thought signatures.** Gemini 3 and later send an encrypted signature with each step's first tool call
  (`tool_calls[i].extra_content.google.thought_signature`) and refuse the next request (400) if it
  does not come back. awl keeps it with the call, in the session file too, so `-c` and `-r` work.
  A first call that came without one goes back with Google's stand-in
  `skip_thought_signature_validator`, which Google accepts but says costs some quality. Only the
  current turn is checked, so a session started on another model can go on with Gemini.
- **Context files.** A folder with no `AGENTS.md` gives its `GEMINI.md` instead. Both are guarded
  the same way: read-only to the model's commands, write/edit ask you every time.
- **Secrets.** The model's commands cannot see `~/.config/gcloud` or `~/.gemini` (refresh tokens),
  and get none of the `GOOGLE_*` / `GEMINI_*` variables. A `gcloud` command the model runs sees no
  login.

## What awl does not do

- **Sign in with agy's account.** awl uses your Google Cloud project, billed per token there. It
  does not use Antigravity's own sign-in or the quota of an Antigravity or Gemini Code Assist seat:
  that login belongs to Google's client, and Google's terms do not let other tools use it.
- Read agy's `~/.gemini/antigravity-cli/settings.json`, its plugins, hooks or MCP servers.

## Status

Checked against fake servers (tests/e2e.sh: the token refresh, a 401, agy's slugs and JSON result,
signatures sent back, `AWL_KEY_CMD`), not yet against Google's servers in an arena run.
