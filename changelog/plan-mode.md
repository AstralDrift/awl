- **Plan mode looks around without asking.** A command, and a subagent, run without a question in Plan mode while the
  sandbox lets them change nothing of yours and gives them no network. With `AWL_SANDBOX=off`, `AWL_SANDBOX_NET=on` or
  an `AWL_SANDBOX_WRITE` folder they ask as before; `network: true`, `fetch`, MCP calls and agy always ask.
