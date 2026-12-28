- `/approve safe`: an install with the network asks (npm, pnpm, yarn, bun, pip, uv, poetry, gem, composer, mise,
  `go install`), since the project's files can say what it runs. So does what else these tools read the project for, such as
  `npm view`, `npm audit`, `uv lock`, `go build` and `go list`, and `cargo search` and `--version` of yarn, pnpm, cargo and
  rustc. With nobody to ask (`awl -p`, a background agent) they are refused. Without the network they run as before, and
  `go mod download` and `go get` still run with it ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
