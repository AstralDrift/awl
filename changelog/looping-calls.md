- A `bash` call stuck repeating a short piece (`0000…`, `10,20,…,270,10,20,…`) is stopped after 16 KB of it, not at the
  reply's token limit, which took 60 to 98 KB and over a minute on a local model. Other tools, and equal
  rows, keep their limits. When the token limit cuts a looping call, the model is now told that it repeated itself, not to write less text.
