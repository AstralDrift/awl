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
