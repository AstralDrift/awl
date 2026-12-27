- More files in which other tools name programs to start are guarded: Gemini CLI's `.gemini/settings.json`, Codex's
  `.codex/config.toml` and `.codex/hooks.json`, and Dev Containers' `.devcontainer/devcontainer.json` and
  `.devcontainer.json`. The model's commands cannot create or change them, and `write` or `edit` asks you first, in Full
  access too. The files of pre-commit, lefthook and husky and `.vscode/settings.json` are not guarded; [docs/safety.md](docs/safety.md)
  says what they can do.
- An `AWL_MCP` that names the project's own `.mcp.json` is hidden from the model's commands, as the documentation says of every
  `AWL_MCP` file. They could read it, tokens included.
