- `arena/tb_report.py` accounts for every trial of a Harbor job: below each score it says how all attempts ended, passes over all
  of them, and how many planned trials are missing. Unfinished trials were left out without a word, and a cut-off
  `result.json` stopped the report. The score itself is counted as before
  ([docs/benchmarks.md](docs/benchmarks.md#reading-a-result)).
