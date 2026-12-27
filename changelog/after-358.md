- `fetch` resolves `.` and `..` in a redirect's address, and a redirect that is only `#part` stays on the page (#358).
- A subagent or advisor whose prompt could not be written whole is not started; it got the first part as if it were all. An advisor
  whose model name is too long is not started and uses up none of the prompt's calls (#358).
- Tab after `@` completes to what every matching name in a folder starts with. In a folder with many names it looked at the first few
  only, and could type a letter that led away from the others (#358).
- MCP servers and the model's commands get every variable meant for them, also where there are over 1,000 (#358).
