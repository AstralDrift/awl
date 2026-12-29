- When `x` or Ctrl-C stops a command and something it started runs on in a session of its own (`setsid PROG >log`), awl says so to you and to the
  model, with the pid of each (of more than three, the first three and how many more). It said only that the command was stopped. A process whose
  parent has already ended (`(setsid PROG &)`) is named only in the default sandbox, and only when nothing else can have started it; with
  `AWL_SANDBOX=off` awl cannot tell ([docs/using.md](docs/using.md)). For a command with `setsid` in it, the line that says how to stop it names this limit too.
- Where there is no `pkill` (an image without procps), the command awl names to stop a background job now reaches everything in the job's
  session, also what `timeout` runs there, and signals each process once. It was a `kill` that missed them.
- A command that could not start because the sandbox got no process for it (a limit on processes) says so. The result was only `[exit 126]`.
