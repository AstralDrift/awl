- **A project's `AGENTS.md` that leads to a file hidden from the model is no longer sent.** The same goes for a skill or prompt file of the
  project. A command could make such a link in a subfolder, and awl sent the file's text at its next start or to a subagent. awl names the file it left
  out. If your project's `AGENTS.md` is a link into your home folder, `AWL_SANDBOX_HOME` with that folder brings it back
  ([docs/safety.md](docs/safety.md)).
- An `AGENTS.md` that is a named pipe no longer holds up the start.
