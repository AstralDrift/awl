- `fetch` resolves `.` and `..` in a redirect's address, and a redirect that is only `#part` stays on the page (#358).
- A subagent or advisor whose prompt could not be written whole is not started; it got the first part as if it were all. An advisor
  that cannot start for a model name or an environment that is too large uses up none of the prompt's calls (#358).
- MCP servers and the model's commands get every variable meant for them, also where there are over 1,000 (#358).
