- A doubt that the model closed with a command that failed or had not ended is told: in a note, in the session's `end` record
  (`evidence`) and in `awl log SESSION --doubts`. It stays closed, as a test of a refusal fails as it should.
  A command with a pipe (`make test | tail`) is `unknown` in the last two, whatever its exit code.
