- A run no longer ends on a question the model saw and did not settle. awl reads the model's reasoning for guesses ("I'll
  assume", "unlikely") and open questions, gives them back when the model says it is done, and takes "done" only with a command that
  ran, a file that was opened or words of the task that answer it. A guess about what tests check closes nothing. What stays
  a guess is added to the answer under `Not settled:`, and `awl -p` prints the answer that stands, not one that was given back. The doubts outlive a context reset, a summary and a killed run
  ([docs/using.md](docs/using.md#doubts)). It is on, and not measured on a live model yet: `AWL_DOUBTS=off` turns it off.
- `AWL_DOUBTS=ask`, an experiment without a result yet, does something else in its place: before an `awl -p` run that changed
  files ends, awl asks the model once for the cases it noticed and left and the questions it settled by a guess
  ([docs/settings.md](docs/settings.md)).
- `todo` has a status `doubt`, shown with a `?`, for a question that decides whether the work is right.
- `awl log SESSION --doubts` lists the questions the model wrote down in a saved session, and whether its answer names them.
