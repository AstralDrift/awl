- **A run waits for a model server that starts again.** Once a run has had a reply, awl keeps asking a server that takes no
  connection or answers HTTP 502, 503 or 504 for as long as `AWL_TIMEOUT` says (10 minutes by default). It gave up after 31 s,
  less than many models take to load. A set `AWL_RETRIES` is still the exact number of retries, and a server that never
  answered is still given up after 31 s ([docs/settings.md](docs/settings.md#all-settings)).
- **`awl -p` to a pipe or a file asks again for a reply that was cut off**, as `--output-format json` did; the run failed. So it
  writes each reply once it is whole, not piece by piece ([docs/embedding.md](docs/embedding.md)). At a terminal nothing changes.
- One damaged HTTP answer in the middle of a run is asked for again; the run ended with `stream failed: Http`.
- `AWL_KEY_CMD` that fails once during a run no longer ends it, and Ctrl-C while the command runs ends the run (exit 130), which
  went on.
- A name server that cannot answer for a moment (SERVFAIL) is asked again after a second; awl did not start.
- Without `AWL_MODEL`, a server that is still loading is told from one that has no model: awl says which HTTP error it answered.
