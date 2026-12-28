- A descriptor that whoever starts awl left open (`awl 9<~`) no longer reaches the model's commands: through a folder's they
  could open files outside the sandbox. Subagents, MCP servers, `AWL_KEY_CMD`, `AWL_ADVISOR_CMD` and the other programs awl
  starts do not get it either: `AWL_CA_FILE=/dev/fd/9` no longer works for a subagent, a path does. awl itself keeps it
  ([docs/embedding.md](docs/embedding.md)).
