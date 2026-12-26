- `AWL_DOUBTS=ask` (off by default, an experiment without a result yet): before an `awl -p` run that changed files ends, awl
  asks the model once for the cases it noticed and left and the questions it settled by a guess. The model goes on, and its
  last answer is the run's result ([docs/settings.md](docs/settings.md)).
