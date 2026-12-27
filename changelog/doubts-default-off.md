- `AWL_DOUBTS` is off by default; it was on in v0.9.0. On 21 benchmark tasks, one try each, awl solved as many without it (11)
  as with it (10 and 11), and it took 41 to 60% more tokens. The answer no longer gets a `Not settled:` part by itself:
  `AWL_DOUBTS=on` brings it back, and all that goes with it ([docs/using.md](docs/using.md#doubts)).
