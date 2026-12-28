- The binary is built with runtime checks: when a number overflows or an index is wrong, awl stops with `awl: panic: …` and exit code
  134 instead of going on with bad memory. It is larger for that, 3.6 MB on x86_64, and takes about 1 MB more memory
  ([docs/releasing.md](docs/releasing.md#runtime-checks)).
