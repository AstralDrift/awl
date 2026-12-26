- With `AWL_MODEL` (or `--model`) set, the prompt opens at once: awl asks the server for its model list meanwhile, where the prompt waited for
  the answer (three round trips to a server far away, 15 s for one out of reach, up to `AWL_TIMEOUT` for one that never answers). The first
  message still goes with the model's context length and on the same connection; it waits at most 3 s for a list that has not come. The
  session's `start` record then has `window` 0.
