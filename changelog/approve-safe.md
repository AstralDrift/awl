- `AWL_APPROVE=safe`, or `/approve safe` in a session: a command that awl knows to destroy nothing runs without a question, with the
  network too: `git fetch`, `pull` and `clone`, installs, reads with `gh` and `curl`, an ordinary `git push` that needs no login. A forced push, a deletion,
  publishing a package, a request that writes to an API, the project's own code with the network (`make`, `npm test`), what needs your git login and whatever awl does not know still ask, and the question says why. Off by default
  ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
