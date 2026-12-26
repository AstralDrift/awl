- `pkill sleep` or `kill -9 -1` in a command no longer ends the sandbox, with every job and server in it (with `AWL_SANDBOX=docker`
  too; bubblewrap's sandbox needs `/usr/bin/setpriv` for it, which util-linux brings). When something else ends the sandbox, the next command says so.
- When a command puts a link in the place of a guarded file's folder (`ln -s ~/.claude .claude`), awl moves the link aside. It renamed
  the file the link leads to: your own `~/.claude/settings.json`.
- With `AWL_SANDBOX=docker`, a command can no longer keep the container running after awl is killed, by opening the pipe that ends it.
