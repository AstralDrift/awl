- `arena/run.py`, `arena/tb.sh` and `arena/overnight.sh` do not start when `AWL_CTX_MODE` is set and the awl they would run does not know
  it, and record the context strategy of each run ([docs/benchmarks.md](docs/benchmarks.md)). `arena/ctx_ab.py` names its rows by that record.
