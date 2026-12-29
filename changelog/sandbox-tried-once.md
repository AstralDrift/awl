- `awl -p` sends its first request about 5 ms sooner, which was more than half of its start. It tried on every run whether the sandbox can start;
  now it tries again only after a restart of the machine, or when bubblewrap or the kernel's settings for it have changed. Where the sandbox
  does not start after all, commands are refused as before, and the next run tries it again
  ([docs/safety.md](docs/safety.md#running-awl-in-a-benchmark-or-ci-container)).
