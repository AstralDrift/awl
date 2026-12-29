- `/approve safe`: where awl would ask (Supervised, Auto-accept edits, and Auto for a command that asks for the network), every git command
  with the network asks (`git fetch`, `pull`, `push`, `clone`, and `git status` too), as does every `gh` command, which can start git, since a
  repository's settings can name programs that git starts. The question says so, and how a git
  command that needs no network runs unasked. `git push` asks without the network as well. With `awl -p` they are refused: fetch before you
  start it. A background agent waits for your answer in the agents view. In Auto with `/network on`, and in Full access, git runs without
  this question, as before ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
- `/approve safe`: every `go` command with the network asks (`go get`, `go vet`, `go mod download` and `go mod tidy` too), since `go.mod`
  can name another version of Go, which `go` then fetches and runs.
- `/approve safe`: with the network a program runs unasked only where awl is sure that `PATH` leads to it: a script, what a version
  manager chooses, and a name that commands could give to another program ask. All programs ask where commands can write the settings
  that they read, or awl is not sure that they cannot, for example when the project is the home folder.
