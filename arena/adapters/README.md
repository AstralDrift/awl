# Adapters

`<harness>.sh WORKDIR PROMPT_FILE BASE_URL MODEL` runs one harness headless in WORKDIR,
pointed at BASE_URL (the arena proxy, no `/v1`), and exits when it is done.
Each one `exec`s the harness so the runner can measure its process tree.

| Harness | Invocation | Notes |
|---|---|---|
| awl | `awl --trust -p` | `AWL_URL`, `AWL_MODEL`, `AWL_KEY`. awl sends its default effort on a local upstream; with a hosted one the proxy strips it (below). `--trust` loads the task's AGENTS.md and skills, which the other harnesses read unasked. |
| awl-plan | `awl -p` with `AWL_PLAN=on` | the plan A/B: bash takes `then` ([using.md](../../docs/using.md#planned-steps-awl_plan)); `arena/run.py t3 --h "awl awl-plan"` |
| pi | `pi --print --no-session --thinking medium` | `PI_CODING_AGENT_DIR` with a generated models.json |
| omp | `omp --print --auto-approve --approval-mode=yolo --no-session --thinking medium` | same models.json as pi |
| opencode | `opencode run --auto --title arena` | opencode 1.x (`opencode-ai`, tried with 1.19.6) or 2.x (`@opencode/cli`, tried with 2.5.1 and 2.6.7). Its config comes from the environment, and its data, state and cache are the run's own. |
| grok | `grok -p --always-approve --disable-web-search --max-turns 200` | `GROK_HOME` with a generated config.toml. Turn cap 200 (was 40, which failed zigport); awl's own default is 10000 (`AWL_MAX_STEPS`). |

Invocations are taken from `~/Work/local-ai-harness-bench/run-round4*.sh`.
Versions are recorded per run by `run.py` into the results file.

## Fairness rules

- Workdirs live in `/tmp/awl-arena/<ts>/`, outside the repo and home, so no harness reads an unrelated
  `AGENTS.md` (before 2026-10-21 awl read the awl repo's own dev rules on every run). Each run's
  `HOME` and harness state sit under that tree, so a concurrent run does not see them.
- With a hosted upstream the proxy strips `reasoning_effort` / `reasoning` / `include_reasoning`, so every
  harness gets the model's default reasoning, and retries 429/502/503 itself, so rate limits never
  count against one harness.
- A task's check runs with the machine as the harness left it, and only then is everything the run started
  killed, in whatever process group or session. Some prompts ask that nothing is left running; before 2026-12-26
  the harness's own process group was killed first, so a server left there passed and one in a session of its
  own did not.

## Hosted model (OpenRouter)

    echo 'sk-or-...' > ~/.local/state/awl-arena/openrouter.key && chmod 600 ~/.local/state/awl-arena/openrouter.key
    arena/run.py t3 --upstream openrouter [--model deepseek/deepseek-v4.1-flash] [--provider NAME] [--budget 1.50]

The proxy records OpenRouter's per-request cost; the runner stops starting runs once `--budget` USD is
spent. Baselines are kept per model (`baseline-<tier>-<model>.json`). `arena/test_proxy.py` tests all of
this offline.
