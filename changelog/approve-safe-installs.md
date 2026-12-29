- `/approve safe`: an install with the network asks (npm, pnpm, yarn, bun, pip, uv, poetry, gem, composer, mise,
  `go install`), since the project's files can say what it runs. So does what else these tools read the project for, such as
  `npm view`, `npm audit`, `uv lock`, `go build` and `go list`, and `cargo search` and `--version` of yarn, pnpm, cargo and
  rustc. With `awl -p` they are refused where awl would ask; a background agent waits for your answer. Without the network they run as
  before ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
