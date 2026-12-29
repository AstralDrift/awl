- **A file system mounted while awl runs is read-only to commands**, like those that were there before, unless it is in a folder they may write. On hosts
  that share their mounts (systemd's default) commands could write to it, also to a private one ([docs/safety.md](docs/safety.md)).
- Where `/run/user` is there when the sandbox starts (systemd makes it at boot), all of it is hidden from commands, not only `/run/user/UID`. A login
  while awl ran could put a new folder there that commands saw, with its sockets ([docs/safety.md](docs/safety.md)).
