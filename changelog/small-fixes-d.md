- When the 16 command prefixes a conversation can allow are used up, `p` says that the command is allowed this once; it said that
  the prefix runs without asking from then on, and went on asking (#358).
- `AWL_ELIDE=on` works with a server whose tool call ids hold a double quote (#358).
- `AWL_KEEP_REASONING=N` takes the right amount from the count of the reasoning still held (#358).
- `awl log --here` lists a session whose first line is over 8 KB, as after hundreds of rewinds (#358).
- An `AWL_MCP` that names a missing file is said to be missing, and the error for a bad `AWL_CA_FILE` names the file (#358).
- `awl quota` waits longer than the 30 seconds it gives BigQuery, so a slow query gets the advice to use a shorter `--window` (#358).
