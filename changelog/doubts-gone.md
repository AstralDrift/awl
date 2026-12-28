- The doubts are gone: `AWL_DOUBTS` (`on` and `ask`), the status `doubt` of `todo`, the `Not settled:` part of an answer and
  `awl log SESSION --doubts`. They were off by default and led to no more solved tasks: of 21 benchmark tasks 11 were solved without
  them, and 11 with them, for 41% more tokens ([docs/benchmarks.md](docs/benchmarks.md#gaps-passed-over-in-silence-arenagaps)). A set
  `AWL_DOUBTS` is ignored, and a session file that has records of doubts opens as before.
