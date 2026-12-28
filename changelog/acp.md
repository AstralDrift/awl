- **awl works inside Zed, JetBrains IDEs and other editors that speak the Agent Client Protocol.** The editor starts `awl acp`, and
  awl's answers, commands, diffs, plans and questions show in its agent panel; modes, cancel, images, saved sessions and the
  editor's own stdio MCP servers work too ([docs/acp.md](docs/acp.md)).
- **Commands cannot change a project's `.zed/settings.json` and `.zed/tasks.json`**, which name programs Zed starts, and `write` and
  `edit` ask first, as with the same files of other editors.
