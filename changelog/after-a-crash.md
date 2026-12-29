- **After a failure of its own (`awl: panic: …`, exit 134) awl cleans up.** It stops the command that runs, also one of yours
  (`!`), and the background jobs, and writes the part of the conversation that a full disk had held back, if there is room
  again. The terminal is put back also when awl fails a second time on the way. The cause stands on a row of its own, and only
  plain lines follow it. With `AWL_SANDBOX=off` some of what ran can go on, for example when the host process of `awl acp` fails
  ([docs/embedding.md](docs/embedding.md)).
