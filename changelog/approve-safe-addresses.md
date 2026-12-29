- `/approve safe`: `curl` and `zig fetch` run without a question only when every address of the host's name is known and
  public, IPv4 and IPv6, in `/etc/hosts` and from each of the first three nameservers in `/etc/resolv.conf`. An answer that is cut
  off, damaged, missing or without an IPv4 address asks, and so do `ndots` above the number of dots in the name and `curl -6`.
  Before, the first IPv4 address decided ([docs/safety.md](docs/safety.md#safe-commands-without-a-question)).
