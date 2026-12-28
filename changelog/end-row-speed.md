- The row that ends a turn names the model and the mode and says how fast the model was: `done · 3 calls · qwen3.6 · Auto · 278 tok/s`. The speed counts
  the time the model generated, not the tools or the wait for the first token ([docs/using.md](docs/using.md#the-screen)).
- The speed in the `behind` view no longer runs to absurd numbers when a reply arrives in one burst, and is left out when the token count is an estimate.
