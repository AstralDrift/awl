- With `/approve safe`, a web or git address asks when programs could read another host in it than awl does: a `?`, `#` or
  second `@` before the first `/`, and in an ssh address also a `[` or `%`. The host awl looked up could be another than the
  one the program connects to. `https://a.com?q=1` asks too now; `https://a.com/?q=1` runs as before.
  A Go path with a `\` or with `..` after its host asks as well, and a package name that no registry has, such as `@a.com/b/c`
  ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
